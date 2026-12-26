import Foundation
import XCTest
@testable import TraceKit

final class SmartInputTests: XCTestCase {
    private let scope = SharedSearchScope(workspace: UUID(), database: "test")
    private let text = "**Задача** #Маяк @Ира 2028-06-10 в 10:30\n\n    ## код  "

    @MainActor
    func testSuggestionsRequireExplicitChoiceAndKeepMarkdown() async throws {
        let api = SmartInputFixture()
        let model = makeModel(api)
        await model.parser?.parse()
        let suggestion = try XCTUnwrap(model.suggestion)
        XCTAssertEqual(suggestion.feature, "Поиск")
        XCTAssertEqual(suggestion.epic, "Релиз")
        XCTAssertEqual(suggestion.dateTime, "2028-06-10 10:30")
        XCTAssertEqual(model.draft.creation(id: UUID()).kind, "inbox")
        XCTAssertNil(model.draft.selection)
        model.applySuggestion()
        let request = model.draft.creation(id: UUID())
        XCTAssertEqual(request.kind, "action")
        XCTAssertEqual(request.projectId, suggestion.project?.id)
        XCTAssertEqual(request.ownerId, suggestion.owner?.id)
        XCTAssertEqual(request.participants, suggestion.people.map(\.id))
        XCTAssertEqual(request.dueAt, "2028-06-10T10:30:00+03:00")
        XCTAssertEqual(request.body, text.trimmingCharacters(in: .whitespacesAndNewlines))
        var selected = try XCTUnwrap(model.appliedSuggestion)
        selected.project = nil
        model.applySuggestion(selected)
        XCTAssertNil(model.draft.creation(id: UUID()).projectId)
        model.clearSuggestion()
        let saved = await model.save()
        XCTAssertNotNil(saved)
        let writes = await api.writes
        XCTAssertEqual(writes.first?.kind, "inbox")
        XCTAssertNil(writes.first?.dueAt)
        XCTAssertEqual(writes.first?.participants, [])
    }

    @MainActor
    func testChangesInvalidateAppliedSelectionAndLateReplies() async throws {
        let api = SmartInputFixture()
        let model = makeModel(api)
        await model.parser?.parse()
        model.applySuggestion()
        model.draft.isPrivate = true
        XCTAssertNil(model.appliedSuggestion)
        XCTAssertNil(model.suggestion)
        await model.parser?.parse()
        model.applySuggestion()
        model.setContext(scope: scope, timeZone: "UTC")
        XCTAssertNil(model.appliedSuggestion)
        await model.parser?.parse()
        model.applySuggestion()
        model.setContext(scope: .init(workspace: scope.workspace, database: "other"), timeZone: "UTC")
        XCTAssertNil(model.appliedSuggestion)
        model.draft.body = "Старый текст"
        let old = Task { await model.parser?.parse() }
        await api.waitForOldRequest()
        model.draft.body = "Новый текст"
        await model.parser?.parse()
        await api.finishOldRequest()
        _ = await old.value
        XCTAssertEqual(model.suggestion?.title, "Новый текст")
        model.applySuggestion()
        model.draft.body = text
        XCTAssertNil(model.appliedSuggestion)
        XCTAssertNil(model.suggestion)
    }

    @MainActor
    func testLostReplyChecksInstantAndEntireSelection() async throws {
        for conflict in [false, true] {
            let api = SmartInputFixture(lostResponse: true, conflict: conflict)
            let model = makeModel(api)
            model.draft.isPrivate = true
            await model.parser?.parse()
            model.applySuggestion()
            let first = await model.save()
            XCTAssertNil(first)
            XCTAssertTrue(model.awaitingConfirmation)
            model.clearSuggestion()
            model.setContext(scope: scope, timeZone: "UTC")
            let result = await model.save()
            XCTAssertEqual(result?.isPrivate, conflict ? nil : true)
            XCTAssertEqual(model.hasDraft, conflict)
            let writes = await api.writes
            XCTAssertEqual(writes.count, 1)
        }
    }

    @MainActor
    func testMeetingWithoutParticipantsStaysInbox() async throws {
        let result = try JSONDecoder().decode(EntrySuggestion.self, from: Data(
            #"{"kind":"meeting","title":"Встреча","people":[],"warnings":[]}"#.utf8
        ))
        XCTAssertEqual(result.selection(isPrivate: false).kind, "inbox")
        XCTAssertTrue(result.selection(isPrivate: true).isEmpty)
    }

    @MainActor
    func testMeetingReplacementKeepsManualEditsAndRemovesPriorParticipants() async throws {
        let api = SmartInputFixture()
        let first = try await api.parse(.init(body: "Первая встреча", timeZone: "UTC"))
        let next = try await api.parse(.init(body: "Вторая встреча", timeZone: "UTC"))
        let manual = UUID()
        let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
        var draft = MeetingDraft(dueAt: initialDate, otherPeople: [manual])
        var invited: TracePerson?
        var automatic = MeetingSuggestion()
        func people(_ suggestion: EntrySuggestion) -> [TracePerson] {
            suggestion.people.map { TracePerson(id: $0.id, name: $0.name, role: "", archivedAt: nil) }
        }
        automatic.apply(first, people: people(first), draft: &draft, invited: &invited)
        XCTAssertEqual(draft.projectId, first.project?.id)
        XCTAssertEqual(draft.otherPeople, Set(first.people.map(\.id) + [manual]))
        XCTAssertEqual(draft.dueAt, focusDate(first.dueAt))
        automatic.clear(draft: &draft, invited: &invited)
        XCTAssertEqual(draft.otherPeople, [manual])
        XCTAssertEqual(draft.dueAt, initialDate)
        XCTAssertNil(draft.projectId)
        XCTAssertFalse(draft.isProjectMeeting)

        automatic.apply(first, people: people(first), draft: &draft, invited: &invited)
        let edited = try XCTUnwrap(first.people.first?.id)
        automatic.editedPeople.insert(edited)
        automatic.editedDate = true
        draft.dueAt = initialDate.addingTimeInterval(3600)
        automatic.apply(next, people: people(next), draft: &draft, invited: &invited)
        XCTAssertEqual(draft.projectId, next.project?.id)
        XCTAssertEqual(draft.otherPeople, Set(next.people.map(\.id) + [manual, edited]))
        XCTAssertEqual(draft.dueAt, initialDate.addingTimeInterval(3600))
    }

    @MainActor
    func testFocusOnlyFillsUntouchedFieldsAndKeepsEditedDate() async throws {
        let api = SmartInputFixture()
        let result = try await api.parse(.init(body: text, timeZone: "Europe/Moscow"))
        let project = UUID()
        var draft = FocusCreationDraft(kind: .waiting, body: text, projectId: project)
        draft.apply(draft.proposedFields(result))
        XCTAssertEqual(draft.projectId, project)
        XCTAssertEqual(draft.ownerId, result.owner?.id)
        XCTAssertTrue(draft.valid)
        XCTAssertTrue(draft.hasDue)
        draft.editedDue = true
        draft.due = Date(timeIntervalSince1970: 1_800_000_000)
        draft.clearAutomatic()
        XCTAssertNil(draft.ownerId)
        XCTAssertFalse(draft.valid)
        XCTAssertEqual(draft.projectId, project)
        XCTAssertTrue(draft.hasDue)
        XCTAssertEqual(draft.due, Date(timeIntervalSince1970: 1_800_000_000))
        draft.editedOwner = true
        draft.apply(draft.proposedFields(result))
        XCTAssertNil(draft.ownerId)
    }

    @MainActor
    func testParseFailureAndInvalidInputKeepNormalSavingAvailable() async {
        let api = SmartInputFixture()
        let model = makeModel(api)
        model.draft.body = "Ошибка"
        await model.parser?.parse()
        XCTAssertTrue(model.canSave)
        XCTAssertTrue(model.parser?.failed == true)
        XCTAssertNil(model.suggestion)
        model.draft.body = String(repeating: "ё", count: 8193)
        await model.parser?.parse()
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.parser?.failed == true)
        model.draft.body = "Обычный текст"
        model.setContext(scope: nil, timeZone: "UTC")
        await model.parser?.parse()
        XCTAssertNil(model.suggestion)
        let requests = await api.requests
        XCTAssertEqual(requests.count, 1)
    }

    @MainActor
    private func makeModel(_ api: SmartInputFixture) -> QuickEntryModel {
        let parser = EntryParser(debounce: .zero) { try await api.parse($0) }
        let model = QuickEntryModel(api: api, parser: parser)
        model.setContext(scope: scope, timeZone: "Europe/Moscow")
        model.draft.body = text
        return model
    }
}

private actor SmartInputFixture: CaptureAPI {
    private let lostResponse: Bool
    private let conflict: Bool
    private(set) var writes = [LinkedEntryCreation]()
    private(set) var requests = [EntryParseParams]()
    private var pending: CheckedContinuation<Void, Never>?
    private var ready: CheckedContinuation<Void, Never>?

    init(lostResponse: Bool = false, conflict: Bool = false) {
        self.lostResponse = lostResponse
        self.conflict = conflict
    }

    func waitForOldRequest() async {
        if pending == nil { await withCheckedContinuation { ready = $0 } }
    }

    func finishOldRequest() {
        pending?.resume()
        pending = nil
    }

    func parse(_ params: EntryParseParams) async throws -> EntrySuggestion {
        requests.append(params)
        if params.body == "Ошибка" { throw CoreClientError.timeout }
        if params.body == "Старый текст" {
            await withCheckedContinuation { continuation in
                pending = continuation
                ready?.resume()
                ready = nil
            }
        }
        let person = EntrySuggestion.Match(id: UUID(), name: "Ира")
        return EntrySuggestion(title: params.body, kind: "action", feature: "Поиск", epic: "Релиз",
                               project: .init(id: UUID(), name: "Маяк"), people: [person, .init(id: UUID(), name: "Саша")],
                               owner: person, date: "2028-06-10", time: "10:30", dueAt: "2028-06-10T10:30:00+03:00",
                               warnings: [])
    }

    func createInbox(id: UUID, draft: CaptureDraft) async throws -> EntryVersion {
        writes.append(draft.creation(id: id))
        if lostResponse { throw CoreClientError.processEnded }
        return EntryVersion(id: id, revision: 1)
    }

    func readEntry(id: UUID, isPrivate: Bool) async throws -> TraceEntry {
        let payload = try XCTUnwrap(writes.first)
        return TraceEntry(id: id, kind: payload.kind, body: payload.body, projectId: payload.projectId,
                          ownerId: conflict ? nil : payload.ownerId, parentId: nil, participants: payload.participants.reversed(),
                          dueAt: "2028-06-10T07:30:00Z", followUpAt: nil, doneAt: nil, createdAt: "", updatedAt: "",
                          revision: 1, isPrivate: isPrivate, goalResult: nil)
    }
}
