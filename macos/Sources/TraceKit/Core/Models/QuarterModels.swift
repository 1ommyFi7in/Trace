import Foundation

struct QuarterPeriod: Hashable, Sendable {
    enum Unit: String, CaseIterable, Identifiable, Sendable {
        case week = "Неделя", month = "Месяц", quarter = "Квартал"
        var id: Self { self }
    }

    var year: Int
    var quarter: Int
    var timeZone: String
    var unit: Unit = .quarter
    var month = 1
    var week: Date = .distantPast
    var personId: UUID?
    var projectId: UUID?

    var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.locale = Locale(identifier: "ru_RU")
        value.firstWeekday = 2
        value.timeZone = TimeZone(identifier: timeZone) ?? .gmt
        return value
    }

    var monday: Date {
        calendar.dateInterval(of: .weekOfYear, for: week)?.start ?? week
    }

    var weekStart: String {
        let parts = calendar.dateComponents([.year, .month, .day], from: monday)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    var weekLabel: String {
        let start = monday
        let last = calendar.date(byAdding: .day, value: 6, to: start) ?? start
        let style = Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone)
        let sameMonth = calendar.isDate(start, equalTo: last, toGranularity: .month)
        let first = start.formatted(sameMonth ? style.day() : style.day().month(.abbreviated))
        return first + "–" + last.formatted(style.day().month(.abbreviated).year())
    }

    var fileTag: String {
        switch unit {
        case .week: weekStart
        case .month: String(format: "%04d-%02d", year, month)
        case .quarter: "\(year)-Q\(quarter)"
        }
    }

    static func current(now: Date = Date()) -> Self {
        let zone = TimeZone.autoupdatingCurrent
        let supported = TimeZone.knownTimeZoneIdentifiers.contains(zone.identifier) || zone.identifier == "UTC"
        let identifier = supported ? zone.identifier : "UTC"
        var calendar = Calendar(identifier: .gregorian)
        if let timeZone = TimeZone(identifier: identifier) { calendar.timeZone = timeZone }
        let components = calendar.dateComponents([.year, .month], from: now)
        return Self(year: components.year ?? Calendar.current.component(.year, from: now),
                    quarter: ((components.month ?? 1) - 1) / 3 + 1, timeZone: identifier,
                    month: components.month ?? 1, week: now)
    }
}

struct QuarterPreview: Decodable, Sendable {
    let markdown: String
    let fingerprint: String
}

struct QuarterExportDestination: Sendable {
    let directory: String
    let filename: String
    let fingerprint: String
    let confirmedPrivate: Bool
}

private struct QuarterExport: Decodable, Sendable { let path: String }

struct QuarterParams: Encodable, Sendable {
    let period: QuarterPeriod
    let isPrivate: Bool
    var cursor: String?
    var selection: [UUID]?
    var destination: QuarterExportDestination?

    enum CodingKeys: String, CodingKey {
        case year, quarter, month, week, personId, projectId, timeZone, cursor, ids
        case directory, filename, fingerprint, confirmedPrivate
        case isPrivate = "private"
    }

    func encode(to encoder: Encoder) throws {
        var object = encoder.container(keyedBy: CodingKeys.self)
        switch period.unit {
        case .week:
            try object.encode(period.weekStart, forKey: .week)
        case .month:
            try object.encode(period.year, forKey: .year)
            try object.encode(period.month, forKey: .month)
        case .quarter:
            try object.encode(period.year, forKey: .year)
            try object.encode(period.quarter, forKey: .quarter)
        }
        try object.encodeIfPresent(period.personId, forKey: .personId)
        try object.encodeIfPresent(period.projectId, forKey: .projectId)
        try object.encode(period.timeZone, forKey: .timeZone)
        try object.encode(isPrivate, forKey: .isPrivate)
        try object.encodeIfPresent(cursor, forKey: .cursor)
        try object.encodeIfPresent(selection, forKey: .ids)
        if let destination {
            try object.encode(destination.directory, forKey: .directory)
            try object.encode(destination.filename, forKey: .filename)
            try object.encode(destination.fingerprint, forKey: .fingerprint)
            try object.encode(destination.confirmedPrivate, forKey: .confirmedPrivate)
        }
    }
}

extension CoreClient {
    private func quarterRead<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String, params: Params
    ) async throws -> Result {
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            do { return try await backgroundRequest(method, params: params) }
            catch CoreClientError.busy where ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(90))
            }
        }
    }

    func quarterDirectory<Item: Identifiable & Decodable & Sendable>(
        _ method: String
    ) async throws -> [Item] where Item.ID == UUID {
        var cursor: UUID?
        var seen = Set<UUID>()
        var items: [Item] = []
        repeat {
            try Task.checkCancellation()
            let page: DirectoryPage<Item> = try await quarterRead(
                method, params: DirectoryListParams(includeArchived: true, cursor: cursor, limit: 100)
            )
            items.append(contentsOf: page.items)
            cursor = page.nextCursor
            if let cursor, page.items.isEmpty || !seen.insert(cursor).inserted {
                throw CoreClientError.protocolViolation
            }
        } while cursor != nil
        guard Set(items.map(\.id)).count == items.count else { throw CoreClientError.protocolViolation }
        return items
    }

    func quarter(_ period: QuarterPeriod, isPrivate: Bool, cursor: String? = nil) async throws -> InboxPage {
        try await quarterRead("quarter.list", params: QuarterParams(period: period, isPrivate: isPrivate, cursor: cursor))
    }

    func quarterPreview(_ period: QuarterPeriod, isPrivate: Bool, ids: [UUID]) async throws -> QuarterPreview {
        try await request("quarter.preview", params: QuarterParams(period: period, isPrivate: isPrivate, selection: ids))
    }

    func exportQuarter(_ period: QuarterPeriod, isPrivate: Bool, ids: [UUID],
                       destination: QuarterExportDestination) async throws -> URL {
        let result: QuarterExport = try await request("quarter.export", params: QuarterParams(
            period: period, isPrivate: isPrivate, selection: ids, destination: destination
        ))
        return URL(fileURLWithPath: result.path)
    }
}
