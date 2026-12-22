import Foundation
import XCTest
@testable import TraceKit

final class QuickEntryTests: XCTestCase {
    @MainActor
    func testDoubleSaveOnlySendsOneRequest() async {
        let api = CaptureFixture(.success)
        let model = QuickEntryModel(api: api)
        model.draft.body = "Синтетический черновик 🧪"
        let first = Task { await model.save() }
        while !model.saving { await Task.yield() }
        let repeated = await model.save()
        XCTAssertNil(repeated)
        let saved = await first.value
        XCTAssertNotNil(saved)
        let writes = await api.writes
        XCTAssertEqual(writes.count, 1)
        XCTAssertFalse(model.hasDraft)
    }

    @MainActor
    func testLostResponseKeepsDraftAndFindsCommittedWrite() async {
        let api = CaptureFixture(.committed)
        let model = QuickEntryModel(api: api)
        model.draft = .init(body: "  Проверка ответа  ", isPrivate: true)
        let unavailable = await model.save()
        XCTAssertNil(unavailable)
        XCTAssertEqual(model.draft.body, "  Проверка ответа  ")
        XCTAssertTrue(model.awaitingConfirmation)
        let resolved = await model.save()
        let writes = await api.writes
        let reads = await api.reads
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(reads, writes)
        XCTAssertEqual(resolved?.id, writes.first)
        XCTAssertTrue(resolved?.isPrivate == true)
        XCTAssertFalse(model.hasDraft)
    }

    @MainActor
    func testRetryReusesIDWhenFirstWriteDidNotCommit() async {
        let api = CaptureFixture(.notCommitted)
        let model = QuickEntryModel(api: api)
        model.draft.body = "Сохранить после подключения"
        let unavailable = await model.save()
        XCTAssertNil(unavailable)
        let saved = await model.save()
        let writes = await api.writes
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(writes.first, writes.last)
        XCTAssertEqual(saved?.id, writes.first)
    }

    @MainActor
    func testUncertainIDWithDifferentPayloadDoesNotClearDraftOrWriteAgain() async {
        let api = CaptureFixture(.different)
        let model = QuickEntryModel(api: api)
        model.draft.body = "Свой черновик"
        _ = await model.save()
        let resolved = await model.save()
        XCTAssertNil(resolved)
        XCTAssertEqual(model.draft.body, "Свой черновик")
        XCTAssertNotNil(model.error)
        let writes = await api.writes
        XCTAssertEqual(writes.count, 1)
    }

    @MainActor
    func testShortcutConflictKeepsPriorRegistrationAndOneAction() {
        let registrar = ShortcutFixture()
        let settings = QuickEntryHotKey(preferences: nil, registrar: registrar, enabled: true)
        var opens = 0
        settings.start { opens += 1 }
        settings.apply()
        let old = settings.active
        XCTAssertNotNil(old)
        settings.proposed.key = .j
        registrar.conflict = true
        settings.apply()
        XCTAssertEqual(settings.active, old)
        XCTAssertNotNil(settings.error)
        registrar.action?()
        XCTAssertEqual(opens, 1)
        settings.disable()
        XCTAssertNil(settings.active)
        XCTAssertNil(registrar.action)
    }
}

private actor CaptureFixture: CaptureAPI {
    enum Outcome { case success, committed, notCommitted, different }
    let outcome: Outcome
    private(set) var writes = [UUID]()
    private(set) var reads = [UUID]()
    private var firstDraft: CaptureDraft?

    init(_ outcome: Outcome) { self.outcome = outcome }

    func createInbox(id: UUID, draft: CaptureDraft) async throws -> EntryVersion {
        writes.append(id)
        if writes.count == 1 {
            firstDraft = draft
            try await Task.sleep(for: .milliseconds(30))
            if outcome != .success { throw CoreClientError.processEnded }
        }
        return EntryVersion(id: id, revision: 1)
    }

    func readEntry(id: UUID, isPrivate: Bool) async throws -> TraceEntry {
        reads.append(id)
        if outcome == .notCommitted {
            throw try JSONDecoder().decode(CoreProblem.self, from: Data(
                #"{"code":"NOT_FOUND","message":"Запись не найдена","retryable":false}"#.utf8
            ))
        }
        let body = outcome == .different ? "Другая запись" : (firstDraft?.canonicalBody ?? "")
        let data = try JSONSerialization.data(withJSONObject: [
            "id": id.uuidString, "body": body, "kind": "inbox", "private": isPrivate,
            "participants": [], "createdAt": "2027-01-02T03:04:05Z", "updatedAt": "2027-01-02T03:04:05Z",
            "revision": 1,
        ])
        return try JSONDecoder().decode(TraceEntry.self, from: data)
    }
}

@MainActor private final class ShortcutFixture: HotKeyRegistration {
    var conflict = false
    var action: (@MainActor () -> Void)?

    func replace(with shortcut: CaptureShortcut, action: @escaping @MainActor () -> Void) throws {
        if conflict { throw ShortcutError.conflict }
        self.action = action
    }

    func unregister() { action = nil }
}
