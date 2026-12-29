import Foundation

struct CalendarMeeting: Decodable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let projectTitle: String?
    let at: String
    let scheduled: Bool
    let completed: Bool
    let durationMinutes: Int?
    let meetingType: String?

    init(id: UUID, title: String, projectTitle: String?, at: String, scheduled: Bool,
         completed: Bool, durationMinutes: Int? = nil, meetingType: String? = nil) {
        self.id = id
        self.title = title
        self.projectTitle = projectTitle
        self.at = at
        self.scheduled = scheduled
        self.completed = completed
        self.durationMinutes = durationMinutes
        self.meetingType = meetingType
    }

    var typeTitle: String? { meetingType.flatMap(MeetingType.init(rawValue:))?.title }

    func timeLabel(zone: TimeZone) -> String {
        guard let start = focusDate(at) else { return "" }
        return MeetingTiming.label(start: start, minutes: scheduled ? durationMinutes : nil, zone: zone)
    }
}

private struct CalendarPage: Decodable, Sendable {
    let items: [CalendarMeeting]
    let nextCursor: String?
}

private struct CalendarParams: Encodable, Sendable {
    let year: Int
    let month: Int
    let timeZone: String
    let cursor: String?
}

struct MeetingMonth: Equatable, Sendable {
    let calendar: Calendar
    let interval: DateInterval

    init(containing date: Date, zone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.locale = Locale(identifier: "ru_RU")
        calendar.firstWeekday = 2
        self.calendar = calendar
        interval = calendar.dateInterval(of: .month, for: date) ?? DateInterval(start: date, duration: 0)
    }

    var days: [Date?] {
        let first = interval.start
        let padding = (calendar.component(.weekday, from: first) + 5) % 7
        var dates = Array<Date?>(repeating: nil, count: padding)
        var date = first
        while date < interval.end {
            dates.append(date)
            guard let next = calendar.date(byAdding: .day, value: 1, to: date), next > date else { break }
            date = calendar.startOfDay(for: next)
        }
        return dates
    }
}

extension CoreClient {
    func calendarMeetings(in month: MeetingMonth, on day: Date? = nil,
                          background: Bool = false) async throws -> [Date: [CalendarMeeting]] {
        let calendar = month.calendar
        let start = month.interval.start
        let selected = day.map { calendar.startOfDay(for: $0) }
        if let selected, selected < start || selected >= month.interval.end {
            throw CoreClientError.protocolViolation
        }
        var rows: [Date: [CalendarMeeting]] = [:]
        var cursor: String?
        var cursors = Set<String>()
        var ids = Set<UUID>()
        repeat {
            try Task.checkCancellation()
            let params = CalendarParams(year: calendar.component(.year, from: start),
                                        month: calendar.component(.month, from: start),
                                        timeZone: calendar.timeZone.identifier, cursor: cursor)
            let page: CalendarPage
            if background {
                page = try await backgroundRequest("meeting.calendar", params: params)
            } else {
                page = try await request("meeting.calendar", params: params)
            }
            try Task.checkCancellation()
            for item in page.items {
                guard let date = focusDate(item.at), date >= start, date < month.interval.end,
                      item.durationMinutes.map(MeetingTiming.durationRange.contains) ?? true,
                      item.meetingType.map({ MeetingType(rawValue: $0) != nil }) ?? true else {
                    throw CoreClientError.protocolViolation
                }
                let localDay = calendar.startOfDay(for: date)
                if let selected {
                    // The calendar cursor follows ascending time and UUID across pages.
                    if localDay > selected { return rows }
                    if localDay < selected { continue }
                }
                if ids.insert(item.id).inserted {
                    rows[localDay, default: []].append(item)
                }
            }
            cursor = page.nextCursor
            if let cursor, page.items.isEmpty || !cursors.insert(cursor).inserted {
                throw CoreClientError.protocolViolation
            }
        } while cursor != nil
        return rows
    }
}
