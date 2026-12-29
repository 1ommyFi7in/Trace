import Foundation
import XCTest
@testable import TraceKit

final class MeetingCalendarAvailabilityTests: XCTestCase {
    private func date(_ text: String) throws -> Date {
        try XCTUnwrap(focusDate(text))
    }

    private func meeting(_ at: String, scheduled: Bool = true, completed: Bool = false,
                         durationMinutes: Int? = nil) -> CalendarMeeting {
        CalendarMeeting(id: UUID(), title: "Проверка", projectTitle: nil, at: at,
                        scheduled: scheduled, completed: completed, durationMinutes: durationMinutes)
    }

    private func plan(_ day: String, _ meetings: [CalendarMeeting] = [],
                      zone: String = "UTC", settings: MeetingCalendarAvailability.Settings = .init()) throws
        -> MeetingCalendarAvailability {
        let day = try date(day)
        let month = MeetingMonth(containing: day, zone: try XCTUnwrap(TimeZone(identifier: zone)))
        return try XCTUnwrap(MeetingCalendarAvailability(day: day, calendar: month.calendar,
                                                        meetings: meetings, settings: settings))
    }

    func testScheduledMeetingsAndOverlaps() throws {
        let first = meeting("2026-12-26T09:00:00Z")
        let second = meeting("2026-12-26T09:15:00Z", completed: true)
        let third = meeting("2026-12-26T10:15:00Z")
        let result = try plan("2026-12-26T00:00:00Z", [
            second, meeting("2026-12-26T09:45:00Z", scheduled: false), third, first
        ])
        XCTAssertEqual(result.conflicts, [first.id, second.id])
        XCTAssertEqual(result.busy.map(\.id), [first.id, second.id, third.id])
        XCTAssertEqual(result.slots.first?.start, try date("2026-12-26T09:45:00Z"))
        XCTAssertEqual(result.slots.first?.end, try date("2026-12-26T10:15:00Z"))
        XCTAssertEqual(result.slots.last?.end, try date("2026-12-26T18:00:00Z"))
    }

    func testSettingsAndFullyBookedDay() throws {
        let day = "2026-12-26T00:00:00Z"
        let meeting = meeting("2026-12-26T09:00:00Z")
        var settings = MeetingCalendarAvailability.Settings()
        settings.endHour = 10
        settings.duration = 45
        XCTAssertTrue(try plan(day, [meeting], settings: settings).slots.isEmpty)
        settings.assumption = 15
        XCTAssertEqual(try plan(day, [meeting], settings: settings).slots.map(\.start),
                       [try date("2026-12-26T09:15:00Z")])
        XCTAssertEqual(try plan(day, settings: settings).slots.count, 2)
        settings.startHour = 10
        XCTAssertNil(MeetingCalendarAvailability(day: try date(day), calendar: .current,
                                                 meetings: [], settings: settings))
    }

    func testNestedIntervalsAndFallbackDuration() throws {
        let long = meeting("2026-12-26T09:00:00Z", durationMinutes: 120)
        let short = meeting("2026-12-26T09:15:00Z", durationMinutes: 10)
        let later = meeting("2026-12-26T10:15:00Z")
        let next = meeting("2026-12-26T11:00:00Z", durationMinutes: 10)
        let result = try plan("2026-12-26T00:00:00Z", [later, short, long, next])
        XCTAssertEqual(result.conflicts, [long.id, short.id, later.id])
        XCTAssertEqual(result.overlaps.map(\.duration), [600, 1800])
        XCTAssertEqual(result.slots.first?.start, try date("2026-12-26T11:15:00Z"))
        XCTAssertEqual(result.busy.map(\.interval.duration), [7200, 600, 1800, 600])
    }

    func testMeetingCanSpanMultipleDays() throws {
        let long = meeting("2026-02-26T09:00:00Z", durationMinutes: 10080)
        let result = try plan("2026-03-01T00:00:00Z", [long])
        XCTAssertTrue(result.slots.isEmpty)
        XCTAssertEqual(result.busy.first?.interval.end, try date("2026-03-05T09:00:00Z"))
    }

    func testMidnightAndAdjacentMonthsInLocalTime() throws {
        var settings = MeetingCalendarAvailability.Settings()
        settings.startHour = 0
        settings.endHour = 24
        let first = meeting("2026-02-28T22:45:00Z")
        let second = meeting("2026-02-28T23:00:00Z")
        let result = try plan("2026-03-01T06:00:00Z", [
            first, second, meeting("2026-03-01T23:00:00Z")
        ], zone: "Europe/Berlin", settings: settings)
        XCTAssertEqual(result.conflicts, [first.id, second.id])
        XCTAssertEqual(result.slots.first?.start, try date("2026-02-28T23:30:00Z"))
        XCTAssertEqual(result.slots.last?.end, try date("2026-03-01T23:00:00Z"))
    }

    func testDaylightSavingUsesElapsedMinutes() throws {
        var settings = MeetingCalendarAvailability.Settings()
        settings.startHour = 1
        settings.endHour = 4
        let spring = try plan("2026-03-29T10:00:00Z", zone: "Europe/Berlin", settings: settings)
        XCTAssertEqual(spring.slots.count, 7)
        XCTAssertEqual(spring.slots[2].end, try date("2026-03-29T01:00:00Z"))
        let autumn = try plan("2026-10-25T10:00:00Z", zone: "Europe/Berlin", settings: settings)
        XCTAssertEqual(autumn.slots.count, 15)
        XCTAssertEqual(autumn.slots[4].start, try date("2026-10-25T00:00:00Z"))
        XCTAssertEqual(autumn.slots[8].start, try date("2026-10-25T01:00:00Z"))
        settings.startHour = 2
        settings.endHour = 3
        let repeated = try plan("2026-10-25T10:00:00Z", [meeting("2026-10-25T00:00:00Z")],
                                zone: "Europe/Berlin", settings: settings)
        XCTAssertEqual(repeated.slots.first?.start, try date("2026-10-25T00:30:00Z"))
        XCTAssertEqual(repeated.slots[2].start, try date("2026-10-25T01:00:00Z"))
    }

    func testMonthBoundaryRequiresBothPagesAndRejectsIncompleteResults() async throws {
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        while IFS= read -r line; do
            id=$(field id) || exit 1
            [ "$(field method)" = meeting.calendar ] || exit 2
            [ "$(field params.timeZone)" = Europe/Berlin ] || exit 3
            case "$(field params.month)" in
                3) data='{"items":[]}' ;;
                2) data='{"items":[{"id":"00000000-0000-4000-8000-000000000002","title":"Late","at":"2026-02-28T22:45:00Z","scheduled":true,"completed":false}]}' ;;
                1) data='{"items":[{"id":"00000000-0000-4000-8000-000000000003","title":"Invalid","at":"invalid","scheduled":true,"completed":false}]}' ;;
                *) exit 4 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let day = try date("2026-03-01T10:00:00Z")
        let rows = try await client.meetingsForAvailability(on: day, zone: zone)
        XCTAssertEqual(rows.map(\.title), ["Late"])
        do {
            _ = try await client.meetingsForAvailability(on: date("2026-02-01T10:00:00Z"), zone: zone)
            XCTFail("Сбой чтения предыдущего месяца не должен оставлять частичную выборку")
        } catch CoreClientError.protocolViolation {
            // Invalid date on the previous page.
        }
        await client.close()
    }

    @MainActor
    func testBusyReadRestartsAndRejectsStaleScope() async {
        let snapshot = MeetingCalendarAvailabilityRead()
        let origin = SharedSearchScope(workspace: UUID(), database: "one")
        var scope = origin
        var busy = false
        let current = { !busy && scope == origin }
        let earlier = meeting("2026-12-26T12:00:00Z")
        let fresh = meeting("2026-12-26T13:00:00Z")

        await snapshot.load(isCurrent: current) {
            busy = true
            return [earlier]
        }
        guard case .loading = snapshot.result else { return XCTFail("Показан ответ во время копирования") }
        await snapshot.load(isCurrent: current) {
            XCTFail("Запрос при занятом хранилище")
            return []
        }
        busy = false
        await snapshot.load(isCurrent: current) { [fresh] }
        guard case .available(let rows) = snapshot.result else { return XCTFail("Нет результата после копирования") }
        XCTAssertEqual(rows.map(\.id), [fresh.id])

        await snapshot.load(isCurrent: current) {
            scope = SharedSearchScope(workspace: origin.workspace, database: "two")
            return [earlier]
        }
        guard case .loading = snapshot.result else { return XCTFail("Показан ответ из другой базы") }
    }
}
