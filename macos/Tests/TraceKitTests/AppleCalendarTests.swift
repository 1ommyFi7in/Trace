import Foundation
import XCTest
@testable import TraceKit

final class AppleCalendarTests: XCTestCase {
    func testIncomingUpdateOnlyReplacesHeadingAndPreservesBody() {
        let detail = "\n\n- [ ] Уточнить сроки\n\nТекст встречи"
        let title = String(repeating: "Я", count: 170)
        XCTAssertEqual(AppleMeetingChange.body("Переговоры" + detail, title: title), title + detail)
        XCTAssertEqual(AppleMeetingChange.body("  План  " + detail, title: "План"), "  План  " + detail)
    }

    private let start = "2027-02-28T21:00:00Z"
    private let end = "2027-03-31T21:00:00Z"
    private let moved = "2027-03-02T09:00:00Z"
    private let meetingID = UUID()

    private func event(_ id: String = "fixture", _ title: String = "Сверка макета", at: String? = nil,
                       minutes: Int = 30, names: [String] = [], editable: Bool = true) -> AppleAppointment {
        AppleAppointment(id: id, title: title, start: focusDate(at ?? start)!, minutes: minutes,
                         attendees: names, editable: editable)
    }

    private func meeting(_ title: String = "Сверка макета", id: UUID? = nil, at: String? = nil,
                         scheduled: Bool = true, completed: Bool = false, minutes: Int? = nil) -> CalendarMeeting {
        CalendarMeeting(id: id ?? meetingID, title: title, projectTitle: nil, at: at ?? start,
                        scheduled: scheduled, completed: completed, durationMinutes: minutes)
    }

    private func plan(events: [AppleAppointment] = [], meetings: [CalendarMeeting] = [],
                      people: [TracePerson] = [], writable: Bool = true, linkedByTrace: Bool? = nil) -> AppleTransferPlan {
        let month = MeetingMonth(containing: focusDate(moved)!, zone: TimeZone(identifier: "Europe/Moscow")!)
        let source = AppleCalendarSource(id: "synthetic", title: "Тестовый календарь", writable: writable)
        var links: [String: AppleCalendarLink] = [:]
        if let linkedByTrace { links["fixture"] = .init(meetingID: meetingID, createdByTrace: linkedByTrace) }
        return AppleTransferPlan(source: source, month: month, events: events,
                                 meetings: meetings, people: people, links: links)
    }

    func testLocalMonthIsHalfOpenAndOnlyScheduledOpenMeetingsCanLeaveTrace() {
        let before = "2027-02-28T20:59:59Z"
        let last = "2027-03-31T20:59:59Z"
        let rows = plan(events: [event("end", at: end), event("last", at: last),
                                 event("start"), event("before", at: before)],
                        meetings: [meeting("Позже", id: UUID(), at: end), meeting("  Начало  \nЗаметки для Trace"),
                                   meeting("Ранее", id: UUID(), at: before), meeting("Финиш", id: UUID(), at: last),
                                   meeting(id: UUID(), scheduled: false), meeting(id: UUID(), completed: true)])
        XCTAssertEqual(rows.incoming.compactMap { $0.event?.id }, ["start", "last"])
        XCTAssertEqual(rows.outgoing.map(\.title), ["Начало", "Финиш"])
        XCTAssertEqual(rows.outgoing.first?.minutes, 30)
        XCTAssertTrue(rows.outgoing.allSatisfy { $0.direction == .outgoing && $0.actionTitle == "Добавить в календарь" })
    }

    func testReadOnlyCalendarImportsOnlyUniqueActiveNamesAndNeverWrites() {
        func person(_ name: String, archived: Bool = false) -> TracePerson {
            TracePerson(id: UUID(), name: name, role: "", archivedAt: archived ? start : nil)
        }
        let one = person("Координатор стенда")
        let people = [one, person("Редактор"), person("редактор"), person("Архив", archived: true)]
        let item = event(names: [" координатор  СТЕНДА ", "Координатор стенда", "Редактор", "Архив", "Другой"])
        let rows = plan(events: [item], meetings: [meeting("Вторая встреча")], people: people, writable: false)
        XCTAssertEqual(rows.incoming.first?.participants, [one.id])
        XCTAssertEqual(rows.incoming.first?.actionTitle, "Добавить в Orbit")
        XCTAssertNil(rows.outgoing.first?.actionTitle)
        XCTAssertEqual(rows.incoming.first?.meetingID, AppleTransferPlan.meetingID(item.id))
        XCTAssertNotEqual(AppleTransferPlan.meetingID(item.id), AppleTransferPlan.meetingID("another-slot"))
    }

    func testDuplicateIdentityOrSameTitleAndStartCannotCreateAnotherMeeting() {
        let item = event(minutes: 45)
        let repeated = plan(events: [item, item])
        XCTAssertEqual(repeated.incoming.count, 1)
        XCTAssertNil(repeated.incoming.first?.actionTitle)
        let collision = plan(events: [item], meetings: [meeting(" СВЕРКА   Макета ", minutes: 25)])
        XCTAssertNil(collision.incoming.first?.actionTitle)
        XCTAssertNil(collision.outgoing.first?.actionTitle)
        let retry = plan(events: [item], meetings: [meeting(id: AppleTransferPlan.meetingID(item.id), minutes: 45)])
        XCTAssertNil(retry.incoming.first?.actionTitle)
        XCTAssertNil(retry.outgoing.first?.actionTitle)
        let next = plan(events: [item, event("separate")], meetings: [meeting(minutes: 45)], linkedByTrace: false)
        XCTAssertEqual(next.incoming.count, 2)
        XCTAssertTrue(next.incoming.allSatisfy { $0.actionTitle == nil })
        XCTAssertNil(plan(events: [event(minutes: 0)]).incoming.first?.actionTitle)
    }

    func testOnlyLinkedEditableTraceEventOffersBothUpdateDirections() throws {
        let original = meeting()
        let changed = event("fixture", "Другой заголовок", at: moved)
        let rows = plan(events: [changed], meetings: [original], linkedByTrace: true)
        let incoming = try XCTUnwrap(rows.incoming.first)
        let outgoing = try XCTUnwrap(rows.outgoing.first)
        XCTAssertTrue(incoming.direction == .incoming)
        XCTAssertEqual(incoming.actionTitle, "Обновить в Orbit")
        XCTAssertEqual(incoming.meetingID, meetingID)
        XCTAssertTrue(incoming.participants.isEmpty)
        XCTAssertEqual(incoming.content, changed.content)
        XCTAssertEqual(incoming.previous, outgoing.content)
        XCTAssertEqual(outgoing.actionTitle, "Обновить в календаре")
        XCTAssertEqual(outgoing.previous, changed.content)
        XCTAssertNil(plan(events: [changed], meetings: [original], linkedByTrace: false).outgoing.first?.actionTitle)
        let series = event(at: moved, names: ["Координатор"], editable: false)
        let person = TracePerson(id: UUID(), name: "Координатор", role: "", archivedAt: nil)
        let restricted = plan(events: [series], meetings: [original], people: [person], linkedByTrace: true)
        XCTAssertNil(restricted.outgoing.first?.actionTitle)
        XCTAssertEqual(restricted.incoming.first?.participants, [])
    }

    func testUnavailableCompletedOrUnchangedLinksDoNotFallBackToCreation() {
        XCTAssertNil(plan(meetings: [meeting()], linkedByTrace: true).outgoing.first?.actionTitle)
        XCTAssertNil(plan(events: [event()], linkedByTrace: false).incoming.first?.actionTitle)
        let closed = plan(events: [event(at: moved)], meetings: [meeting(completed: true)], linkedByTrace: false)
        XCTAssertNil(closed.incoming.first?.actionTitle)
        XCTAssertTrue(closed.outgoing.isEmpty)
        let same = plan(events: [event()], meetings: [meeting()], linkedByTrace: true)
        XCTAssertNil(same.incoming.first?.actionTitle)
        XCTAssertNil(same.outgoing.first?.actionTitle)
    }
}
