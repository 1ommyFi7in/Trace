import CryptoKit
import Foundation

struct AppleCalendarLink: Codable, Equatable, Sendable {
    let meetingID: UUID
    let createdByTrace: Bool
}

// Local to this Mac, database and calendar. Never persist calendar names, titles or attendees.
struct AppleCalendarLinks {
    private let storageKey: String
    private(set) var items: [String: AppleCalendarLink]

    init(scope: SharedSearchScope, calendarID: String) {
        let key = [scope.workspace.uuidString, scope.database ?? "", calendarID].joined(separator: "\u{0}")
        storageKey = "trace.apple.calendar." + Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
        let data = UserDefaults.standard.data(forKey: storageKey)
        items = data.flatMap { try? JSONDecoder().decode([String: AppleCalendarLink].self, from: $0) } ?? [:]
    }

    mutating func record(_ event: AppleAppointment, meeting: UUID, created: Bool) throws {
        items = items.filter { $0.value.meetingID != meeting }
        items[event.id] = AppleCalendarLink(meetingID: meeting, createdByTrace: created)
        UserDefaults.standard.set(try JSONEncoder().encode(items), forKey: storageKey)
    }
}

struct AppleTransfer: Identifiable, Equatable, Sendable {
    enum Direction { case incoming, outgoing }

    let direction: Direction
    let meetingID: UUID
    let event: AppleAppointment?
    let content: AppleCalendarContent
    let previous: AppleCalendarContent?
    let participants: [UUID]
    let detail: String
    let actionTitle: String?

    var id: String {
        if direction == .incoming, let event { return "in-" + event.id }
        return "out-" + meetingID.uuidString.lowercased()
    }
    var title: String { content.title }
    var start: Date { content.start }
    var minutes: Int { content.minutes }
}

// Calendar summaries contain only the first line. Read the full shared record separately before any write.
extension AppleCalendarContent {
    init?(_ meeting: CalendarMeeting) {
        guard meeting.scheduled, let date = focusDate(meeting.at) else { return nil }
        self.init(title: meeting.title.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespacesAndNewlines),
                  start: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)),
                  minutes: meeting.durationMinutes ?? 30)
    }

    var matchKey: String { "\(Int(start.timeIntervalSince1970)):" + Self.normalized(title) }

    static func normalized(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}

struct AppleTransferPlan {
    let incoming: [AppleTransfer]
    let outgoing: [AppleTransfer]

    // A stable request ID also makes a repeated import safe if Trace exited between the write and the link.
    static func meetingID(_ eventID: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(("Trace.EventKit.v1:" + eventID).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    init(source: AppleCalendarSource, month: MeetingMonth, events: [AppleAppointment],
         meetings: [CalendarMeeting], people: [TracePerson], links: [String: AppleCalendarLink]) {
        let active = Dictionary(grouping: people.filter { $0.archivedAt == nil }) {
            AppleCalendarContent.normalized($0.name)
        }
        let byMeeting = Dictionary(grouping: links, by: { $0.value.meetingID })
        let byID = Dictionary(grouping: meetings, by: \.id)
        let appointments = Dictionary(grouping: events, by: \.id)
        let scheduled = meetings.compactMap { meeting in
            AppleCalendarContent(meeting).map { (meeting, $0) }
        }
        let localKeys = Dictionary(grouping: scheduled, by: { $0.1.matchKey })
        let externalKeys = Dictionary(grouping: events, by: { $0.content.matchKey })
        let range = month.interval.start..<month.interval.end
        var seen = Set<String>()
        incoming = events.filter { range.contains($0.start) && seen.insert($0.id).inserted }.map { event in
            let link = links[event.id]
            let id = link?.meetingID ?? Self.meetingID(event.id)
            let current = byID[id]?.first
            let old = current.flatMap(AppleCalendarContent.init)
            let matched = Set(event.attendees.map(AppleCalendarContent.normalized)).compactMap { key -> TracePerson? in
                guard !key.isEmpty, let found = active[key], found.count == 1 else { return nil }
                return found[0]
            }.sorted { $0.id.uuidString < $1.id.uuidString }
            let detail: String
            var action: String?
            if appointments[event.id]?.count != 1 || event.title.isEmpty || !MeetingTiming.durationRange.contains(event.minutes) {
                detail = "Событие неоднозначно или его длительность не поддерживается."
            } else if localKeys[event.content.matchKey]?.contains(where: { $0.0.id != id }) == true {
                detail = "В Orbit уже есть встреча с этим названием и временем."
            } else if let current, let old, !current.completed {
                if old == event.content {
                    detail = "Уже в Orbit"
                } else {
                    detail = "Обновятся название и время. Текст под заголовком и участники сохранятся."
                    action = "Обновить в Orbit"
                }
            } else if link != nil || current != nil {
                detail = "Связанная встреча завершена или недоступна."
            } else {
                action = "Добавить в Orbit"
                detail = matched.isEmpty ? "Общая встреча без участников." :
                    "Участники в Orbit — " + matched.map(\.name).joined(separator: ", ")
            }
            return AppleTransfer(direction: .incoming, meetingID: id, event: event, content: event.content,
                                 previous: old, participants: current == nil ? matched.map(\.id) : [],
                                 detail: detail, actionTitle: action)
        }.sorted(by: Self.earlier)

        outgoing = scheduled.filter { range.contains($0.1.start) && !$0.0.completed }.map { meeting, content in
            let link = byMeeting[meeting.id]?.first
            let existing = link.flatMap { appointments[$0.key]?.first }
            var detail: String
            var action: String?
            if !source.writable {
                detail = "Календарь только для чтения."
            } else if content.title.isEmpty {
                detail = "Укажите заголовок в первой строке встречи."
            } else if externalKeys[content.matchKey]?.contains(where: { $0.id != existing?.id }) == true {
                detail = "Такое событие уже есть в календаре."
            } else if let existing, existing.content == content {
                detail = "Уже в календаре"
            } else if let link {
                if link.value.createdByTrace, existing?.editable == true, appointments[link.key]?.count == 1 {
                    detail = "Изменятся название и время события, созданного Orbit."
                    action = "Обновить в календаре"
                } else {
                    detail = "Связанное событие недоступно для изменения из Orbit."
                }
            } else {
                action = "Добавить в календарь"
                detail = "Только заголовок и время, без приглашений и заметок."
            }
            if action != nil, meeting.durationMinutes == nil { detail += " Без указанной длительности — 30 минут." }
            return AppleTransfer(direction: .outgoing, meetingID: meeting.id, event: existing, content: content,
                                 previous: existing?.content, participants: [], detail: detail, actionTitle: action)
        }.sorted(by: Self.earlier)
    }

    private static func earlier(_ a: AppleTransfer, _ b: AppleTransfer) -> Bool {
        a.start == b.start ? a.id < b.id : a.start < b.start
    }
}
