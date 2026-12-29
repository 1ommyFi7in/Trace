import AppKit
import XCTest
@testable import TraceKit

final class WorkspaceHistoryTests: XCTestCase {
    func testCalendarPlannerRoundTripAndBranch() {
        var history = WorkspaceHistory()
        history.visit(.calendar)
        history.visit(.planner)
        history.visit(.planner)
        XCTAssertEqual(history.back, .calendar)
        XCTAssertNil(history.forward)

        history.goBack()
        XCTAssertEqual(history.current, .calendar)
        XCTAssertEqual(history.back, .overview)
        XCTAssertEqual(history.forward, .planner)
        history.visit(.calendar)
        history.goForward()
        XCTAssertEqual(history.current, .planner)
        XCTAssertEqual(history.back, .calendar)
        XCTAssertNil(history.forward)

        history.goBack()
        history.visit(.focus)
        XCTAssertNil(history.forward)
        history.goBack()
        history.goBack()
        history.goBack()
        XCTAssertEqual(history.current, .overview)
        XCTAssertNil(history.back)
    }

    func testHistoryLimitsDepthAndSkipsTheOverviewFallback() {
        var history = WorkspaceHistory()
        history.visit(nil)
        history.visit(.overview)
        XCTAssertNil(history.back)
        for index in 0..<62 {
            history.visit(index.isMultiple(of: 2) ? .calendar : .planner)
        }
        for _ in 0..<50 {
            XCTAssertNotNil(history.back)
            XCTAssertNotEqual(history.back, history.current)
            history.goBack()
        }
        XCTAssertNil(history.back)
        for _ in 0..<50 {
            XCTAssertNotNil(history.forward)
            XCTAssertNotEqual(history.forward, history.current)
            history.goForward()
        }
        XCTAssertNil(history.forward)
        XCTAssertEqual(history.current, .planner)
    }

    @MainActor
    func testPersonalClearsHistoryAndBlockedNavigationKeepsBothDirections() async {
        let client = CoreClient(executable: URL(fileURLWithPath: "/usr/bin/false"))
        let model = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        model.section = .calendar
        model.section = .planner
        model.goBack()
        model.trackWorkspaceSheet(true)
        model.goBack()
        model.goForward()
        model.trackWorkspaceSheet(false)
        model.importBusy = true
        model.goBack()
        model.goForward()
        model.importBusy = false
        XCTAssertEqual(model.section, .calendar)
        XCTAssertEqual(model.backSection, .overview)
        XCTAssertEqual(model.forwardSection, .planner)

        model.revealPersonal()
        XCTAssertEqual(model.section, .personal)
        XCTAssertNil(model.backSection)
        XCTAssertNil(model.forwardSection)
        model.goBack()
        model.goForward()
        XCTAssertEqual(model.section, .personal)
        model.section = .people
        XCTAssertFalse(model.personalOpen)
        XCTAssertNil(model.backSection)
        XCTAssertNil(model.forwardSection)
        model.section = .personal
        XCTAssertEqual(model.section, .people)
        await model.close()
    }

    @MainActor
    func testDraftSurvivesNavigationAndHistoryResetsOnDatabaseChange() async throws {
        let script = #"""
        database=first
        entry='{"id":"00000000-0000-4000-8000-000000000001","kind":"inbox","body":"Запись","private":false,"participants":[],"createdAt":"2027-01-01T00:00:00Z","updatedAt":"2027-01-01T00:00:00Z","revision":1}'
        while IFS= read -r line; do
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 1
            method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 1
            case "$method" in
                hello) data='{"protocol":1,"profile":"dev","build":"test"}' ;;
                health)
                    data='{"connected":true,"schema":3,"workspace":"00000000-0000-4000-8000-000000000002","profile":"dev","database":"'"$database"'"}'
                    database=second ;;
                entries.list) data='{"items":['"$entry"']}' ;;
                *) exit 2 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        await model.refresh()
        XCTAssertEqual(model.lastKnownScope?.database, "first")
        model.section = .focus
        await model.inbox.refresh()
        let entry = try XCTUnwrap(model.inbox.items.first)
        await model.openLinkedEntry(EntryDestination(entry))
        XCTAssertEqual(model.entryOrigin?.section, .focus)
        XCTAssertEqual(model.entryOrigin?.entryID, entry.id)
        model.inbox.editor.body = "Черновик"
        XCTAssertTrue(model.inbox.hasChanges)
        model.goBack()
        XCTAssertEqual(model.section, .focus)
        XCTAssertNil(model.entryOrigin)
        XCTAssertEqual(model.inbox.editor.body, "Черновик")
        model.goForward()
        XCTAssertEqual(model.section, .inbox)
        XCTAssertNil(model.entryOrigin)
        XCTAssertTrue(model.inbox.hasChanges)
        XCTAssertEqual(model.inbox.selection, entry.id)
        model.goBack()
        await model.refresh()
        XCTAssertEqual(model.lastKnownScope?.database, "second")
        XCTAssertEqual(model.section, .overview)
        XCTAssertNil(model.backSection)
        XCTAssertNil(model.forwardSection)
        await model.close()
    }

    @MainActor
    func testLinkedEntryOriginTracksTheVisibleRecordAndRejectsLateNavigation() async throws {
        let script = #"""
        entry='{"id":"00000000-0000-4000-8000-000000000001","kind":"meeting","body":"Встреча","private":false,"participants":[],"createdAt":"2027-01-01T00:00:00Z","updatedAt":"2027-01-01T00:00:00Z","revision":1}'
        while IFS= read -r line; do
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 1
            method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 1
            [ "$method" = entries.list ] || exit 2
            /bin/sleep 0.1
            printf '{"v":1,"id":"%s","ok":true,"result":{"items":[%s]}}\n' "$id" "$entry"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        let id = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let destination = EntryDestination(sharedID: id, completed: false)
        model.section = .calendar
        await model.openLinkedEntry(destination)
        let origin = try XCTUnwrap(model.entryOrigin)
        XCTAssertEqual(origin.section, .calendar)
        XCTAssertEqual(origin.entryID, id)
        XCTAssertEqual(model.section, .inbox)
        model.inbox.editor.body = "Черновик"
        model.returnFromEntry(origin)
        XCTAssertEqual(model.section, .calendar)
        XCTAssertNil(model.entryOrigin)
        await model.openLinkedEntry(destination)
        XCTAssertEqual(model.entryOrigin, origin)
        XCTAssertEqual(model.inbox.editor.body, "Черновик")
        model.inbox.selection = nil
        model.entrySelectionChanged()
        model.inbox.selection = id
        XCTAssertNil(model.entryOrigin)
        model.returnFromEntry(origin)
        XCTAssertEqual(model.section, .inbox)
        model.inbox.reset()
        model.section = .projects
        let previousReveal = model.detailReveal
        let pending = Task { await model.openLinkedEntry(destination) }
        while !model.inbox.busy { await Task.yield() }
        model.section = .settings
        await pending.value
        XCTAssertEqual(model.section, .settings)
        XCTAssertNil(model.entryOrigin)
        XCTAssertEqual(model.detailReveal, previousReveal)
        await model.close()
    }

    @MainActor
    func testPhysicalBracketKeysOnRussianAndLatinLayouts() throws {
        let cases: [(String, UInt16, NSEvent.ModifierFlags, SharedSearchShortcut.HistoryDirection?)] = [
            ("х", 33, .command, .back),
            ("ъ", 30, .command, .forward),
            ("х", 33, [.command, .shift], nil),
            ("ъ", 30, [.command, .option], nil),
            ("х", 33, [], nil),
            ("[", 33, .command, .back),
            ("]", 30, .command, .forward),
            ("[", 33, [.command, .shift], nil),
            ("]", 30, [.command, .control], nil),
            ("а", 3, .command, nil),
        ]
        for (key, code, modifiers, expected) in cases {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            XCTAssertEqual(SharedSearchShortcut.historyDirection(event), expected)
        }
    }
}
