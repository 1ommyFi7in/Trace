import Foundation

struct CalendarMeeting: Decodable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let projectTitle: String?
    let at: String
    let scheduled: Bool
    let completed: Bool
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
    func calendarMeetings(in month: MeetingMonth) async throws -> [Date: [CalendarMeeting]] {
        let calendar = month.calendar
        let start = month.interval.start
        var rows: [Date: [CalendarMeeting]] = [:]
        var cursor: String?
        var cursors = Set<String>()
        var ids = Set<UUID>()
        repeat {
            try Task.checkCancellation()
            let params = CalendarParams(year: calendar.component(.year, from: start),
                                        month: calendar.component(.month, from: start),
                                        timeZone: calendar.timeZone.identifier, cursor: cursor)
            let page: CalendarPage = try await request("meeting.calendar", params: params)
            try Task.checkCancellation()
            for item in page.items {
                guard let date = focusDate(item.at), date >= start, date < month.interval.end else {
                    throw CoreClientError.protocolViolation
                }
                if ids.insert(item.id).inserted {
                    rows[calendar.startOfDay(for: date), default: []].append(item)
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
