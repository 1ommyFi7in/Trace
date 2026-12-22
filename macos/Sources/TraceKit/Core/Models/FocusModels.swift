import Foundation

enum FocusGroup: String, CaseIterable, Identifiable, Sendable {
    case overdue, today, followUp, undated
    var id: Self { self }
    var title: String {
        switch self {
        case .overdue: "Просрочено"
        case .today: "Сегодня"
        case .followUp: "Напомнить"
        case .undated: "Без срока"
        }
    }
    var symbol: String {
        switch self {
        case .overdue: "exclamationmark.circle"
        case .today: "calendar"
        case .followUp: "bell"
        case .undated: "tray"
        }
    }
}

struct FocusPage: Decodable, Sendable {
    let overdue: [TraceEntry]
    let today: [TraceEntry]
    let followUp: [TraceEntry]
    let undated: [TraceEntry]
    let nextCursor: String?

    subscript(group: FocusGroup) -> [TraceEntry] {
        switch group {
        case .overdue: overdue
        case .today: today
        case .followUp: followUp
        case .undated: undated
        }
    }
}

struct FocusFilters: Codable, Sendable, Equatable {
    var projectId: UUID?
    var ownerId: UUID?
}

private struct FocusParams: Encodable, Sendable {
    let timeZone: String
    let filters: FocusFilters
    let cursor: String?
}

enum FocusDateChange: Sendable {
    case unchanged, clear, date(Date)
}

struct FocusDatesDraft {
    var hasDue: Bool
    var due: Date
    var hasFollowUp: Bool
    var followUp: Date
    private let originalDue: Date?
    private let originalFollowUp: Date?

    init(_ entry: TraceEntry, now: Date = Date()) {
        originalDue = focusDate(entry.dueAt)
        originalFollowUp = focusDate(entry.followUpAt)
        hasDue = originalDue != nil
        due = originalDue ?? now
        hasFollowUp = originalFollowUp != nil
        followUp = originalFollowUp ?? now
    }

    private func change(_ enabled: Bool, _ date: Date, _ original: Date?) -> FocusDateChange {
        guard enabled else { return original == nil ? .unchanged : .clear }
        return date == original ? .unchanged : .date(date)
    }

    var patch: FocusDatesPatch {
        FocusDatesPatch(due: change(hasDue, due, originalDue),
                        followUp: change(hasFollowUp, followUp, originalFollowUp))
    }
}

struct FocusDatesPatch: Encodable, Sendable {
    let due: FocusDateChange
    let followUp: FocusDateChange

    var isEmpty: Bool {
        if case .unchanged = due, case .unchanged = followUp { return true }
        return false
    }

    enum CodingKeys: String, CodingKey { case dueAt, followUpAt }

    func encode(to encoder: Encoder) throws {
        var output = encoder.container(keyedBy: CodingKeys.self)
        for (key, value) in [(CodingKeys.dueAt, due), (.followUpAt, followUp)] {
            switch value {
            case .unchanged: break
            case .clear: try output.encodeNil(forKey: key)
            case .date(let date):
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                try output.encode(formatter.string(from: date), forKey: key)
            }
        }
    }
}

private struct FocusEntryUpdate: Encodable, Sendable {
    let id: UUID
    let expectedRevision: Int64
    let patch: FocusDatesPatch
}

func focusDate(_ raw: String?) -> Date? {
    guard let raw else { return nil }
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = parser.date(from: raw) { return date }
    parser.formatOptions = [.withInternetDateTime]
    return parser.date(from: raw)
}

func focusUpcomingDate(_ entry: TraceEntry, now: Date, dayEnd: Date) -> Date? {
    guard !entry.isPrivate, entry.doneAt == nil else { return nil }
    let due = focusDate(entry.dueAt)
    let followUp = focusDate(entry.followUpAt)
    // Keep the future list separate from the buckets already shown in the active list.
    if let due, due < dayEnd { return nil }
    if let followUp, followUp <= now { return nil }
    return [due, followUp].compactMap { $0 }.min()
}

func focusRescheduledDate(original: Date?, daysFromToday: Int, now: Date, zone: TimeZone) -> Date? {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    guard let day = calendar.date(byAdding: .day, value: daysFromToday, to: calendar.startOfDay(for: now)) else {
        return nil
    }
    let clock = original.map { calendar.dateComponents([.hour, .minute], from: $0) }
        ?? DateComponents(hour: 18, minute: 0)
    guard let date = calendar.date(bySettingHour: clock.hour ?? 18, minute: clock.minute ?? 0, second: 0,
                                   of: day, matchingPolicy: .nextTimePreservingSmallerComponents) else { return nil }
    guard daysFromToday == 0, date <= now, let end = calendar.dateInterval(of: .day, for: day)?.end else {
        return date
    }
    return end.addingTimeInterval(-1)
}

extension CoreClient {
    func overviewPriorities(timeZone: String) async throws -> FocusPage {
        try await overviewRequest("focus.list", params: FocusParams(timeZone: timeZone, filters: .init(), cursor: nil))
    }

    func focusPage(timeZone: String, filters: FocusFilters, cursor: String? = nil) async throws -> FocusPage {
        try await request("focus.list", params: FocusParams(timeZone: timeZone, filters: filters, cursor: cursor))
    }

    func updateFocusDates(_ entry: TraceEntry, patch: FocusDatesPatch) async throws -> TraceEntry {
        try await request("entries.update", params: FocusEntryUpdate(
            id: entry.id, expectedRevision: entry.revision, patch: patch
        ))
    }
}
