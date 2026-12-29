import Foundation
import XCTest
@testable import TraceKit

final class QuickEntryTests: XCTestCase {
    func testEstimateRequiresAppliedTaskAndClearsWithKind() throws {
        var draft = CaptureDraft(body: "Проверить")
        XCTAssertFalse(draft.supportsEstimate)
        draft.selection = EntrySelection(kind: "action", project: nil, people: [], owner: nil, dueAt: nil)
        XCTAssertTrue(draft.supportsEstimate)
        draft.estimateText = "10081"
        XCTAssertFalse(draft.isValid)
        draft.estimateText = "35"
        XCTAssertTrue(draft.isValid)
        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft.creation(id: UUID())))
        XCTAssertEqual((payload as? [String: Any])?["durationMinutes"] as? Int, 35)
        draft.selection?.kind = "inbox"
        XCTAssertTrue(draft.estimateText.isEmpty)
        XCTAssertNil(draft.creation(id: UUID()).durationMinutes)
        draft.selection?.kind = "waiting"
        XCTAssertTrue(draft.supportsEstimate)
        draft.estimateText = "45"
        draft.selection = nil
        XCTAssertTrue(draft.estimateText.isEmpty)
        XCTAssertNil(draft.creation(id: UUID()).durationMinutes)
    }

    @MainActor
    func testUnconfirmedWriteWithDifferentEstimateKeepsDraft() async {
        let api = CaptureFixture(.differentEstimate)
        let model = QuickEntryModel(api: api)
        model.draft.body = "Проверить"
        model.draft.selection = EntrySelection(kind: "action", project: nil, people: [], owner: nil, dueAt: nil)
        model.draft.estimateText = "30"
        _ = await model.save()
        XCTAssertTrue(model.awaitingConfirmation)
        let result = await model.save()
        XCTAssertNil(result)
        XCTAssertEqual(model.draft.estimateText, "30")
        XCTAssertNotNil(model.error)
        let writes = await api.writes
        XCTAssertEqual(writes.count, 1)
    }

    @MainActor
    func testTemplateScopeSurvivesBackupAndReconnectUntilDatabaseChanges() async {
        let script = #"""
        database=first
        while IFS= read -r line; do
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 1
            method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 1
            case "$method" in
                hello) data='{"protocol":1,"profile":"dev","build":"test"}' ;;
                health)
                    data='{"connected":true,"schema":3,"workspace":"00000000-0000-4000-8000-000000000001","profile":"dev","database":"'"$database"'"}'
                    database=second
                    ;;
                backup.auto) data='{"created":false,"count":0,"lastSuccess":null}' ;;
                entries.list) data='{"items":[]}' ;;
                *) exit 2 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        let view = QuickEntryView(workspace: model)
        await model.refresh()
        let original = model.lastKnownScope
        XCTAssertEqual(original?.database, "first")
        XCTAssertEqual(view.templateScope, original)
        let backup = Task { await model.transfer.runAutomaticBackup() }
        let backupDeadline = ContinuousClock.now + .seconds(2)
        while !model.transfer.busy && ContinuousClock.now < backupDeadline { await Task.yield() }
        XCTAssertTrue(model.transfer.busy)
        XCTAssertNil(view.templateScope)
        XCTAssertEqual(model.lastKnownScope, original)
        let completed = await backup.value
        XCTAssertTrue(completed)
        model.focus.zone = "Europe/Berlin"
        XCTAssertEqual(view.templateScope, original)
        XCTAssertEqual(model.lastKnownScope, original)
        let refresh = Task { await model.refresh() }
        let refreshDeadline = ContinuousClock.now + .seconds(2)
        while !model.isChecking && ContinuousClock.now < refreshDeadline { await Task.yield() }
        XCTAssertNil(view.templateScope)
        XCTAssertEqual(model.lastKnownScope, original)
        await refresh.value
        XCTAssertEqual(model.lastKnownScope?.database, "second")
        XCTAssertNotEqual(view.templateScope, original)
        await model.close()
    }

    @MainActor
    func testQuickSaveKeepsOpenProjectSheetAndUpdatesEntries() async {
        let script = #"""
        while IFS= read -r line; do
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 1
            method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 1
            case "$method" in
                entries.create)
                    uuid=$(printf '%s' "$line" | /usr/bin/plutil -extract params.id raw -o - -) || exit 1
                    data='{"id":"'"$uuid"'","revision":1}'
                    ;;
                entries.list) data='{"items":[]}' ;;
                *) exit 2 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        model.section = .projects
        model.trackWorkspaceSheet(true)
        model.capture.draft.body = "Запись из быстрого ввода"
        let saved = await model.saveQuickEntry()
        XCTAssertTrue(saved)
        XCTAssertFalse(model.capture.hasDraft)
        XCTAssertEqual(model.entryChange, 1)
        XCTAssertEqual(model.section, .projects)
        model.trackWorkspaceSheet(false)
        model.capture.draft.body = "Запись без открытой формы"
        let next = await model.saveQuickEntry()
        XCTAssertTrue(next)
        XCTAssertEqual(model.entryChange, 2)
        XCTAssertEqual(model.section, .inbox)
        await model.close()
    }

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
    enum Outcome { case success, committed, notCommitted, different, differentEstimate }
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
        var row: [String: Any] = [
            "id": id.uuidString, "body": body, "kind": firstDraft?.selection?.kind ?? "inbox", "private": isPrivate,
            "participants": [], "createdAt": "2027-01-02T03:04:05Z", "updatedAt": "2027-01-02T03:04:05Z",
            "revision": 1,
        ]
        if outcome == .differentEstimate { row["durationMinutes"] = 45 }
        let data = try JSONSerialization.data(withJSONObject: row)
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
