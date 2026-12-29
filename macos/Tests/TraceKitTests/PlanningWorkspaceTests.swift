import Foundation
import XCTest
@testable import TraceKit

final class PlanningWorkspaceTests: XCTestCase {
    @MainActor
    func testModeSwitchKeepsFiltersAndWeekButClearsSelectionAndLane() {
        let model = PlannerModel(client: CoreClient(executable: URL(fileURLWithPath: "/usr/bin/false")))
        let filters = PlannerFilters(kind: .waiting, owner: UUID(), project: UUID(), query: "План")
        model.filters = filters
        model.queue = .overdue
        model.filtersExpanded = true
        model.selection.insert(UUID())
        XCTAssertEqual(model.mode, .week)
        model.selectMode(.workload)
        XCTAssertEqual(model.mode, .workload)
        XCTAssertTrue(model.selection.isEmpty)
        model.selectMode(.workload)
        XCTAssertEqual(model.mode, .week)
        model.selectMode(.board)
        XCTAssertEqual(model.mode, .board)
        model.lane = .today
        model.selectMode(.workload)
        XCTAssertEqual(model.mode, .workload)
        XCTAssertNil(model.lane)
        model.selectMode(.week)
        XCTAssertEqual(model.mode, .week)
        XCTAssertEqual(model.queue, .overdue)
        XCTAssertEqual(model.filters, filters)
        XCTAssertTrue(model.filtersExpanded)
        model.reset()
        XCTAssertFalse(model.filtersExpanded)
        XCTAssertTrue(model.filters.isEmpty)
    }

    func testFilterCounterExcludesVisibleSearchAndReflectsAllThreePickers() {
        var filters = PlannerFilters(query: "Атлас")
        XCTAssertEqual(filters.activeCount, 0)
        XCTAssertFalse(filters.isEmpty)
        filters.kind = .action
        XCTAssertEqual(filters.activeCount, 1)
        filters.owner = UUID()
        XCTAssertEqual(filters.activeCount, 2)
        filters.project = UUID()
        XCTAssertEqual(filters.activeCount, 3)
        filters.query = ""
        XCTAssertEqual(filters.activeCount, 3)
        XCTAssertFalse(filters.isEmpty)
        XCTAssertEqual(PlannerFilters().activeCount, 0)
    }

    func testCalendarAnnouncesZeroOnlyAfterSuccessfulRead() {
        let day = Date(timeIntervalSince1970: 0)
        for state in [CalendarMonthState.loading, .unavailable, .failed("Сбой")] {
            XCTAssertNil(state.count(on: day))
            let value = state.accessibilityValue(on: day, today: true)
            XCTAssertFalse(value.contains("0"))
            XCTAssertTrue(value.contains("сегодня"))
        }
        let meeting = CalendarMeeting(id: UUID(), title: "План", projectTitle: nil,
                                      at: "1970-01-01T10:00:00Z", scheduled: true, completed: false)
        let ready = CalendarMonthState.ready([day: [meeting]])
        XCTAssertEqual(ready.count(on: day), 1)
        XCTAssertEqual(ready.accessibilityValue(on: day, today: false), "Встреч — 1")
        let next = day.addingTimeInterval(86400)
        XCTAssertEqual(ready.count(on: next), 0)
        XCTAssertEqual(ready.accessibilityValue(on: next, today: false), "Встреч — 0")
    }

    func testCalendarUsesJanuarySnapshotAtDecemberBoundary() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Moscow"))
        let day = try XCTUnwrap(focusDate("2026-12-31T21:00:00Z"))
        let december = MeetingMonth(containing: day.addingTimeInterval(-1), zone: zone)
        let january = MeetingMonth(containing: day, zone: zone)
        XCTAssertEqual(december.interval.end, day)
        XCTAssertEqual(january.interval.start, day)
        let meeting = CalendarMeeting(id: UUID(), title: "План", projectTitle: nil,
                                      at: "2027-01-01T10:00:00Z", scheduled: true, completed: false)
        let current = CalendarMonthState.ready([day: [meeting]])
        for previous in [CalendarMonthState.ready([:]), .failed("Сбой")] {
            let months = [(month: december, state: previous), (month: january, state: current)]
            let state = try XCTUnwrap(CalendarMonthState.state(on: day, in: months))
            XCTAssertEqual(state.count(on: day), 1)
            XCTAssertEqual(state.accessibilityValue(on: day, today: false), "Встреч — 1")
            XCTAssertNil(CalendarMonthState.state(on: january.interval.end, in: months))
        }
    }
}
