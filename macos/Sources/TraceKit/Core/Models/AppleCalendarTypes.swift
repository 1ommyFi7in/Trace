import Foundation

struct AppleCalendarSource: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let writable: Bool
}

struct AppleAppointment: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let start: Date
    let minutes: Int
    let attendees: [String]
    let editable: Bool

    var content: AppleCalendarContent { .init(title: title, start: start, minutes: minutes) }
}

struct AppleCalendarContent: Equatable, Sendable {
    let title: String
    let start: Date
    let minutes: Int
}

enum AppleCalendarError: Error, Equatable {
    case denied, restricted, unavailable, changed, duplicate, readOnly, invalid
}

protocol AppleCalendarStore: Sendable {
    func connect() async throws -> [AppleCalendarSource]
    func events(calendarID: String, during interval: DateInterval) async throws -> [AppleAppointment]
    func save(_ content: AppleCalendarContent, calendarID: String, replacing expected: AppleAppointment?) async throws -> AppleAppointment
}
