import Foundation
import XCTest
@testable import TraceKit

final class MeetingCalendarExportTests: XCTestCase {
    func testExplicitDurationExportsEndInUTC() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let date = try XCTUnwrap(focusDate("2026-03-29T00:45:00Z"))
        let month = MeetingMonth(containing: date, zone: zone)
        let event = CalendarMeeting(id: UUID(), title: "Перенос", projectTitle: nil, at: "2026-03-29T00:45:00Z",
                                    scheduled: true, completed: false, durationMinutes: 30, meetingType: "planning")
        let export = MeetingCalendarExport(rows: [date: [event]], month: month)
        let text = String(decoding: export.data(at: date), as: UTF8.self)
        XCTAssertTrue(text.contains("DTSTART:20260329T004500Z\r\nDTEND:20260329T011500Z\r\n"))
        XCTAssertFalse(text.contains("DURATION:"))
    }

    private func meeting(_ at: String, title: String = "План", scheduled: Bool = true) -> CalendarMeeting {
        CalendarMeeting(id: UUID(), title: title, projectTitle: "Не экспортировать", at: at,
                        scheduled: scheduled, completed: false)
    }

    func testLocalDayAndMonthBoundariesExcludeUndatedAndDuplicates() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let date = try XCTUnwrap(focusDate("2026-03-29T12:00:00Z"))
        let month = MeetingMonth(containing: date, zone: zone)
        let start = meeting("2026-03-28T23:00:00Z")
        let end = meeting("2026-03-29T21:59:59Z")
        let rows = [date: [meeting("2026-02-28T22:59:59Z"), meeting("2026-02-28T23:00:00Z"),
                           start, start, end, meeting("2026-03-29T22:00:00Z"),
                           meeting("2026-03-31T22:00:00Z"), meeting("2026-03-29T02:00:00Z",
                                                                  title: "Без даты", scheduled: false)]]
        let day = MeetingCalendarExport(rows: rows, month: month, day: date)
        XCTAssertEqual(day.count, 2)
        let export = MeetingCalendarExport(rows: rows, month: month)
        XCTAssertEqual(export.count, 4)
        let text = String(decoding: export.data(at: date), as: UTF8.self)
        XCTAssertFalse(text.contains("Без даты"))
        XCTAssertFalse(text.contains("Не экспортировать"))
        XCTAssertEqual(text.components(separatedBy: "UID:").count, 5)
        XCTAssertEqual(text.components(separatedBy: "UID:" + start.id.uuidString.lowercased()).count, 2)
        let repeatExport = String(decoding: day.data(at: date.addingTimeInterval(5)), as: UTF8.self)
        XCTAssertTrue(repeatExport.contains("UID:" + start.id.uuidString.lowercased()))
    }

    func testUTF8FoldingEscapingAndNoInventedDuration() throws {
        let date = try XCTUnwrap(focusDate("2026-12-26T07:30:00Z"))
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Moscow"))
        let month = MeetingMonth(containing: date, zone: zone)
        let long = String(repeating: "важно👩🏽‍💻", count: 12)
        let event = meeting("2026-12-26T10:30:00+03:00",
                            title: "# **Обзор**, А; Б\\В\nBEGIN:VEVENT\n" + long)
        let export = MeetingCalendarExport(rows: [date: [event]], month: month)
        let text = String(decoding: export.data(at: date), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("BEGIN:VCALENDAR\r\nVERSION:2.0\r\n"))
        XCTAssertTrue(text.hasSuffix("END:VEVENT\r\nEND:VCALENDAR\r\n"))
        XCTAssertFalse(text.contains("DTEND"))
        XCTAssertFalse(text.contains("DURATION"))
        XCTAssertFalse(text.contains("DESCRIPTION"))
        XCTAssertTrue(text.contains("DTSTAMP:20261226T073000Z\r\nDTSTART:20261226T073000Z\r\n"))
        XCTAssertEqual(text.components(separatedBy: "\r\nBEGIN:VEVENT\r\n").count, 2)
        XCTAssertTrue(text.contains("\r\n "))
        for line in text.components(separatedBy: "\r\n") {
            XCTAssertLessThanOrEqual(line.utf8.count, 75)
            XCTAssertFalse(line.contains("\n") || line.contains("\r"))
        }
        let unfolded = text.replacingOccurrences(of: "\r\n ", with: "")
        XCTAssertTrue(unfolded.contains("SUMMARY:Обзор\\, А\\; Б\\\\В\\nBEGIN:VEVENT\\n" + long + "\r\n"), unfolded)
    }
}
