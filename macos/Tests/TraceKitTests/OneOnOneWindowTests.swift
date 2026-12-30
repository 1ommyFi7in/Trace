import Foundation
import XCTest
@testable import TraceKit

final class OneOnOneWindowTests: XCTestCase {
    func testPromptWindowIncludesExactlyFifteenMinutesAndSkipsOtherMeetings() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func meeting(_ interval: TimeInterval, _ kind: String = "oneOnOne", done: Bool = false,
                     scheduled: Bool = true) -> OverviewMeeting {
            let value = CalendarMeeting(id: UUID(), title: "Встреча", projectTitle: nil, at: "",
                                        scheduled: scheduled, completed: done, meetingType: kind)
            return OverviewMeeting(meeting: value, date: now.addingTimeInterval(interval))
        }
        let excluded = [meeting(-1), meeting(901), meeting(20, "retro"), meeting(45, done: true),
                        meeting(50, scheduled: false)]
        XCTAssertNil(OverviewMeeting.upcomingBrief(in: excluded, at: now))
        let first = meeting(0)
        let next = meeting(900)
        XCTAssertEqual(OverviewMeeting.upcomingBrief(in: excluded + [next], at: now)?.id, next.id)
        XCTAssertEqual(OverviewMeeting.upcomingBrief(in: [next, first], at: now)?.id, first.id)
    }
}
