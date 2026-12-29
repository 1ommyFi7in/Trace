import Foundation
import XCTest
@testable import TraceKit

final class OverviewScheduleTests: XCTestCase {
    private let scope = SharedSearchScope(workspace: UUID(), database: "first")

    private func day(_ date: String, zone: String = "Europe/Moscow") throws -> OverviewDay {
        let timeZone = try XCTUnwrap(TimeZone(identifier: zone))
        return OverviewDay(scope: scope, now: try XCTUnwrap(focusDate(date)),
                           zone: timeZone, focusZone: timeZone, entryChange: 0)
    }

    func testCalendarDayCanDifferFromFocusDay() throws {
        let now = try XCTUnwrap(focusDate("2031-12-31T22:30:00Z"))
        let focus = try XCTUnwrap(TimeZone(identifier: "Europe/Moscow"))
        let calendar = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let result = OverviewDay(scope: scope, now: now, zone: calendar, focusZone: focus, entryChange: 0)
        XCTAssertEqual(result.start, focusDate("2031-12-31T00:00:00Z"))
        XCTAssertEqual(result.focusZone, focus)
        XCTAssertNotEqual(result, OverviewDay(scope: scope, now: now, zone: calendar,
                                               focusZone: calendar, entryChange: 0))
    }

    func testOrderAndLocalMidnightExcludeUnscheduledMeetings() throws {
        let today = try day("2032-01-01T12:00:00Z")
        let yesterday = try day("2031-12-31T20:59:59Z")
        let tomorrow = try day("2032-01-01T21:00:00Z")
        XCTAssertEqual(today.start, focusDate("2031-12-31T21:00:00Z"))
        XCTAssertNotEqual(today, tomorrow)
        XCTAssertEqual(today, try day("2032-01-01T12:01:00Z"))
        XCTAssertNotEqual(today, try day("2032-01-01T12:00:00Z", zone: "UTC"))

        func meeting(_ id: Int, _ date: String, scheduled: Bool = true) throws -> CalendarMeeting {
            CalendarMeeting(id: try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-00000000000\(id)")),
                            title: "Тема", projectTitle: "Маяк", at: date,
                            scheduled: scheduled, completed: id == 1)
        }
        let first = try meeting(1, "2031-12-31T21:00:00Z")
        let next = try meeting(2, first.at)
        let last = try meeting(3, "2032-01-01T20:59:59Z")
        let rows = [
            yesterday.start: [try meeting(4, "2031-12-31T20:59:59Z")],
            today.start: [last, next, try meeting(5, "2032-01-01T08:00:00Z", scheduled: false), first],
            tomorrow.start: [try meeting(6, "2032-01-01T21:00:00Z")]
        ]
        let schedule = try today.scheduled(in: rows)
        XCTAssertEqual(schedule.map(\.id), [first.id, next.id, last.id])
        XCTAssertEqual(schedule.first?.meeting.projectTitle, "Маяк")
        XCTAssertTrue(schedule.first?.meeting.completed == true)
        XCTAssertEqual(OverviewMeeting.next(in: schedule, at: today.start)?.id, next.id)
        XCTAssertEqual(OverviewMeeting.next(in: schedule, at: today.start.addingTimeInterval(1))?.id, last.id)
        XCTAssertNil(OverviewMeeting.next(in: schedule, at: tomorrow.start))
        XCTAssertEqual(OverviewMeeting.spotlight(in: schedule, at: today.start)?.id, next.id)
        XCTAssertEqual(OverviewMeeting.spotlight(in: schedule, at: tomorrow.start)?.id, last.id)
        XCTAssertNil(OverviewMeeting.spotlight(in: [], at: today.start))
        XCTAssertTrue(try today.scheduled(in: [:]).isEmpty)
    }

    @MainActor
    func testOldReplyIsDiscardedAndMinuteRefreshReusesSchedule() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        while IFS= read -r line; do
            id=$(field id) || exit 1
            method=$(field method) || exit 2
            printf '%s\n' "$method" >> "$1/calls"
            case "$method" in
                focus.list) data='{"overdue":[],"today":[],"followUp":[],"undated":[]}' ;;
                entries.list)
                    if [ -f "$1/reading" ]; then body="Новая запись"; else body="Старая запись"; fi
                    data='{"items":[{"id":"00000000-0000-4000-8000-000000000005","kind":"inbox","body":"'"$body"'","participants":[],"createdAt":"2032-01-01T09:00:00Z","updatedAt":"2032-01-01T09:00:00Z","revision":1,"private":false}]}'
                    ;;
                overview.context) data='{"inboxCount":123,"projects":{},"owners":{}}' ;;
                meeting.calendar)
                    if [ ! -f "$1/reading" ]; then
                        /usr/bin/touch "$1/reading"
                        while [ ! -f "$1/go" ]; do /bin/sleep 0.01; done
                        data='{"items":[{"id":"00000000-0000-4000-8000-000000000001","title":"Старая встреча","at":"2032-01-01T09:00:00Z","scheduled":true,"completed":false}]}'
                    elif cursor=$(field params.cursor); then
                        [ "$cursor" = second ] || exit 3
                        data='{"items":[{"id":"00000000-0000-4000-8000-000000000003","title":"Вторая","at":"2032-01-02T09:15:00Z","scheduled":true,"completed":false},{"id":"00000000-0000-4000-8000-000000000004","title":"Завтра","at":"2032-01-03T08:00:00Z","scheduled":true,"completed":false}],"nextCursor":"unused"}'
                    else
                        data='{"items":[{"id":"00000000-0000-4000-8000-000000000002","title":"Первая","at":"2032-01-02T09:00:00Z","scheduled":true,"completed":false}],"nextCursor":"second"}'
                    fi
                    ;;
                *) exit 4 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"),
                                arguments: ["-c", script, "fixture", folder.path])
        let model = OverviewModel(client: client)
        let gate = folder.appendingPathComponent("go")
        do {
            model.show(try day("2032-01-01T12:00:00Z"))
            try await wait { FileManager.default.fileExists(atPath: folder.appendingPathComponent("reading").path) }
            guard case .loading = model.recent else {
                XCTFail("Последние записи стали доступны до получения расписания")
                throw CoreClientError.protocolViolation
            }
            let other = SharedSearchScope(workspace: scope.workspace, database: "second")
            let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Moscow"))
            let next = OverviewDay(scope: other, now: try XCTUnwrap(focusDate("2032-01-02T12:00:00Z")),
                                   zone: zone, focusZone: zone, entryChange: 0)
            model.show(next)
            guard case .loading = model.meetings else { throw CoreClientError.protocolViolation }
            try Data().write(to: gate)
            try await wait { !model.refreshing }
            guard case .ready(let items) = model.meetings else { throw CoreClientError.protocolViolation }
            XCTAssertEqual(items.map { $0.meeting.title }, ["Первая", "Вторая"])
            guard case .ready(let recent) = model.recent else { throw CoreClientError.protocolViolation }
            XCTAssertEqual(recent.map(\.body), ["Новая запись"])
            model.show(next)
            try await wait { !model.refreshing }
            let calls = try String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8)
            XCTAssertEqual(calls.components(separatedBy: .newlines).filter { !$0.isEmpty }, [
                "focus.list", "entries.list", "meeting.calendar",
                "focus.list", "entries.list", "meeting.calendar", "meeting.calendar", "overview.context",
                "focus.list", "entries.list"
            ])
            XCTAssertEqual(model.inboxCount, 123)
            model.hide()
            guard case .loading = model.meetings else { throw CoreClientError.protocolViolation }
            await client.close()
        } catch {
            try? Data().write(to: gate)
            await client.close()
            throw error
        }
    }

    @MainActor
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CoreClientError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
