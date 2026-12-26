import Foundation
import XCTest
@testable import TraceKit

final class MeetingCalendarTests: XCTestCase {
    func testMonthGridAndDaylightSaving() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let march = try XCTUnwrap(focusDate("2026-03-15T12:00:00Z"))
        let month = MeetingMonth(containing: march, zone: zone)
        XCTAssertEqual(month.days.prefix(6).compactMap { $0 }.count, 0)
        let days = month.days.compactMap { $0 }
        XCTAssertEqual(days.count, 31)
        XCTAssertEqual(days[29].timeIntervalSince(days[28]), 23 * 3600)
        XCTAssertEqual(month.interval.start, focusDate("2026-02-28T23:00:00Z"))
        XCTAssertEqual(month.interval.end, focusDate("2026-03-31T22:00:00Z"))
    }

    func testMeetingCalendarPagesAndScheduledHeader() async throws {
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        person=00000000-0000-4000-8000-000000000001
        while IFS= read -r line; do
            id=$(field id) || exit 1
            case "$(field method)" in
                meeting.createWithActions)
                    [ "$(field params.meeting.participants.0)" = "$person" ] || exit 2
                    [ "$(field params.meeting.dueAt)" = "2026-03-01T08:15:00.000Z" ] || exit 3
                    data='{"meetingId":"'"$(field params.meeting.id)"'","actionIds":[]}'
                    ;;
                meeting.calendar)
                    [ "$(field params.year)" = 2026 ] && [ "$(field params.month)" = 3 ] || exit 4
                    [ "$(field params.timeZone)" = Europe/Berlin ] || exit 5
                    if cursor=$(field params.cursor); then
                        [ "$cursor" = second ] || exit 6
                        data='{"items":[{"id":"00000000-0000-4000-8000-000000000003","title":"Second","at":"2026-03-01T08:15:00Z","scheduled":true,"completed":false}]}'
                    else
                        data='{"items":[{"id":"00000000-0000-4000-8000-000000000002","title":"First","at":"2026-02-28T23:00:00Z","scheduled":false,"completed":false}],"nextCursor":"second"}'
                    fi
                    ;;
                *) exit 7 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let person = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let date = try XCTUnwrap(focusDate("2026-03-01T08:15:00Z"))
        let draft = MeetingDraft(body: "Review", dueAt: date)
        let saved = try await client.createMeeting(person: person, draft: draft, isPrivate: false)
        XCTAssertEqual(saved.meetingId, draft.id)
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let month = MeetingMonth(containing: date, zone: zone)
        let rows = try await client.calendarMeetings(in: month)
        XCTAssertEqual(rows[month.interval.start]?.map(\.title), ["First", "Second"])
        XCTAssertEqual(rows[month.interval.start]?.map(\.scheduled), [false, true])
        await client.close()
    }
}
