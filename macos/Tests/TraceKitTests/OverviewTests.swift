import Foundation
import XCTest
@testable import TraceKit

final class OverviewTests: XCTestCase {
    @MainActor
    func testPublicPriorityOrderingAndLocalFilter() throws {
        let entries = try decodeEntries()
        let page = FocusPage(overdue: [entries[1], entries[0]], today: [entries[0], entries[2]],
                             followUp: [entries[2]], undated: [entries[1]], nextCursor: nil)
        let priorities = OverviewModel.priorities(in: page)
        XCTAssertEqual(priorities.map(\.id), [entries[0].id, entries[2].id])
        XCTAssertEqual(priorities.map(\.group), [.overdue, .today])
        XCTAssertEqual(OverviewModel.publicEntries(entries).map(\.id), [entries[0].id, entries[2].id])
        XCTAssertTrue(LocalListFilter.includes("  ВСТРЕЧА  ", values: ["Синтетическая встреча"]))
        XCTAssertFalse(LocalListFilter.includes("Ожидание", values: ["Решение"]))
        XCTAssertFalse(LocalListFilter.active(" "))
    }

    @MainActor
    func testRussianCalendarDayUsesFocusZone() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2032-01-01T01:00:00Z"))
        XCTAssertTrue(OverviewView.calendarDate(date, zone: try XCTUnwrap(TimeZone(identifier: "UTC"))).contains("1 января"))
        XCTAssertTrue(OverviewView.calendarDate(date, zone: try XCTUnwrap(TimeZone(identifier: "America/New_York"))).contains("31 декабря"))
    }

    func testFocusFiltersSeparateWaitingAndToday() throws {
        let entries = try decodeEntries()
        let waiting = try JSONDecoder().decode(TraceEntry.self, from: Data(
            rawEntry(index: 4, private: false).replacingOccurrences(of: "inbox", with: "waiting").utf8
        ))
        let groups: [FocusGroup: [TraceEntry]] = [
            .overdue: [entries[0]], .today: [entries[2], waiting]
        ]
        XCTAssertEqual(FocusFilterChoice.waiting.sections(groups).flatMap(\.entries), [waiting])
        XCTAssertEqual(FocusFilterChoice.today.sections(groups).flatMap(\.entries), [entries[2], waiting])
        XCTAssertEqual(FocusFilterChoice.all.sections(groups).flatMap(\.entries), [entries[0], entries[2], waiting])
        XCTAssertTrue(FocusFilterChoice.undated.sections(groups).isEmpty)
    }

    @MainActor
    func testOverviewCompletionRequiresCurrentScopeAndMatchingEntryWithoutDraft() throws {
        let scope = SharedSearchScope(workspace: UUID(), database: "first")
        let day = OverviewDay(scope: scope, now: Date(), zone: .current, focusZone: .current, entryChange: 0)
        let source = rawEntry(index: 1, private: false).replacingOccurrences(of: "inbox", with: "action")
        let entry = try JSONDecoder().decode(TraceEntry.self, from: Data(source.utf8))
        let priorities = [OverviewPriority(entry: entry, group: .overdue)]
        XCTAssertTrue(OverviewModel.canComplete(entry, in: priorities, day: day, scope: scope, hasDraft: false))
        XCTAssertFalse(OverviewModel.canComplete(entry, in: priorities, day: day, scope: nil, hasDraft: false))
        XCTAssertFalse(OverviewModel.canComplete(entry, in: priorities, day: day, scope: scope, hasDraft: true))
        XCTAssertFalse(OverviewModel.canComplete(entry, in: [], day: day, scope: scope, hasDraft: false))
        let stale = try JSONDecoder().decode(TraceEntry.self, from: Data(
            source.replacingOccurrences(of: "\"revision\":1", with: "\"revision\":2").utf8
        ))
        XCTAssertFalse(OverviewModel.canComplete(stale, in: priorities, day: day, scope: scope, hasDraft: false))
    }

    @MainActor
    func testBackgroundReadAllowsOneActionAndDoesNotQueueAcrossRestore() async throws {
        try await withFixture { directory in
            let code = #"""
            while IFS= read -r line; do
                id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
                method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 16
                printf '%s\n' "$method" >> "$1/calls"
                case "$method" in
                    entries.list)
                        /usr/bin/touch "$1/reading"
                        while [ ! -f "$1/go" ]; do /bin/sleep 0.01; done
                        data='{"items":[]}'
                        ;;
                    backup.restore) data='{"workspace":"00000000-0000-4000-8000-000000000001","database":"trace_abcdef1234567890"}' ;;
                    entries.create) data='{"id":"00000000-0000-4000-8000-000000000001","revision":1}' ;;
                    health) data='{"profile":"dev","connected":true,"schema":3,"workspace":"00000000-0000-4000-8000-000000000001","database":"trace_abcdef1234567890"}' ;;
                    *) exit 17 ;;
                esac
                printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
            done
            """#
            let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", code, "fixture", directory.path])
            let gate = directory.appendingPathComponent("go")
            do {
                let read = Task { try await client.overviewRecent() }
                try await wait { FileManager.default.fileExists(atPath: directory.appendingPathComponent("reading").path) }
                let restore = Task {
                    let _: BackupSwitch = try await client.request("backup.restore", params: EmptyParams())
                }
                try await wait { await client.backgroundReadHasWaitingAction }
                do {
                    let _: EntryVersion = try await client.request("entries.create", params: EmptyParams())
                    XCTFail("A second request must not queue behind a restore")
                } catch { XCTAssertEqual(error as? CoreClientError, .busy) }

                try Data().write(to: gate)
                _ = try await read.value
                try await restore.value
                do {
                    let _: EntryVersion = try await client.request("entries.create", params: EmptyParams())
                    XCTFail("Writes must wait for the workspace health refresh")
                } catch { XCTAssertEqual(error as? CoreClientError, .busy) }
                let health = try await client.health()
                XCTAssertEqual(health.database, "trace_abcdef1234567890")
                await client.finishWorkspaceRefresh()
                let _: EntryVersion = try await client.request("entries.create", params: EmptyParams())
                XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8),
                               "entries.list\nbackup.restore\nhealth\nentries.create\n")
                // A background refresh between import preview and confirmation
                // must finish before the import takes ownership of the profile.
                try FileManager.default.removeItem(at: gate)
                let reading = directory.appendingPathComponent("reading")
                try FileManager.default.removeItem(at: reading)
                let refresh = Task { try await client.overviewRecent() }
                try await wait { FileManager.default.fileExists(atPath: reading.path) }
                let pendingImport = Task { try await client.runImport(Data(), profile: "test") }
                try await wait { await client.backgroundReadHasWaitingAction }
                try Data().write(to: gate)
                _ = try await refresh.value
                do {
                    _ = try await pendingImport.value
                    XCTFail("Only the bundled helper can own the profile")
                } catch {
                    XCTAssertEqual(error as? CoreClientError, .helperUnavailable)
                }
                await client.close()
            } catch {
                try? Data().write(to: gate)
                await client.close()
                throw error
            }
        }
    }

    @MainActor
    func testUnreadSelectionDoesNotReopenInboxAndDraftBlocksRollback() async throws {
        try await withFixture { directory in
            let entry = try decodeEntries()[0]
            let script = #"""
            while IFS= read -r line; do
                id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
                method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 16
                printf '%s\n' "$method" >> "$1/calls"
                [ "$method" = entries.list ] || exit 18
                /usr/bin/touch "$1/reading"
                while [ ! -f "$1/go" ]; do /bin/sleep 0.01; done
                printf '{"v":1,"id":"%s","ok":true,"result":{"items":[%s]}}\n' "$id" "$2"
            done
            """#
            let item = rawEntry(index: 1, private: false).filter { !$0.isNewline }
            let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"),
                                    arguments: ["-c", script, "fixture", directory.path, item])
            let model = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
            model.section = .projects
            let gate = directory.appendingPathComponent("go")
            do {
                let open = Task { await model.openLinkedEntry(EntryDestination(entry)) }
                try await wait { FileManager.default.fileExists(atPath: directory.appendingPathComponent("reading").path) }
                model.section = .settings
                try Data().write(to: gate)
                await open.value
                XCTAssertEqual(model.section, .settings)
                XCTAssertEqual(model.inbox.selected?.id, entry.id)
                model.inbox.editor.body = "Unsaved synthetic change"
                await model.rollbackBackup(to: "trace_abcdef1234567890")
                XCTAssertFalse(model.canSwitchDatabase)
                XCTAssertEqual(model.inbox.editor.body, "Unsaved synthetic change")
                XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8),
                               "entries.list\n")
                await model.close()
            } catch {
                try? Data().write(to: gate)
                await model.close()
                throw error
            }
        }
    }

    private func rawEntry(index: Int, private isPrivate: Bool) -> String {
        """
        {"id":"00000000-0000-4000-8000-00000000000\(index)","body":"Synthetic \(index)","kind":"inbox",
        "participants":[],"private":\(isPrivate),"revision":1,"createdAt":"2032-01-01T00:00:00Z","updatedAt":"2032-01-01T00:00:00Z"}
        """
    }

    private func decodeEntries() throws -> [TraceEntry] {
        try (1...3).map { try JSONDecoder().decode(TraceEntry.self, from: Data(rawEntry(index: $0, private: $0 == 2).utf8)) }
    }

    @MainActor
    private func withFixture(_ execute: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("trace-overview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try await execute(root)
    }

    @MainActor
    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw CoreClientError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
