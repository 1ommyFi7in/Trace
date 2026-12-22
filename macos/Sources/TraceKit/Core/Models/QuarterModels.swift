import Foundation

struct QuarterPeriod: Hashable, Sendable {
    var year: Int
    var quarter: Int
    var timeZone: String

    static func current(now: Date = Date()) -> Self {
        let zone = TimeZone.autoupdatingCurrent
        let supported = TimeZone.knownTimeZoneIdentifiers.contains(zone.identifier) || zone.identifier == "UTC"
        let identifier = supported ? zone.identifier : "UTC"
        var calendar = Calendar(identifier: .gregorian)
        if let timeZone = TimeZone(identifier: identifier) { calendar.timeZone = timeZone }
        let components = calendar.dateComponents([.year, .month], from: now)
        return Self(year: components.year ?? Calendar.current.component(.year, from: now),
                    quarter: ((components.month ?? 1) - 1) / 3 + 1, timeZone: identifier)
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

private struct QuarterParams: Encodable, Sendable {
    let period: QuarterPeriod
    let isPrivate: Bool
    var cursor: String?
    var selection: [UUID]?
    var destination: QuarterExportDestination?

    enum CodingKeys: String, CodingKey {
        case year, quarter, timeZone, cursor, ids, directory, filename, fingerprint, confirmedPrivate
        case isPrivate = "private"
    }

    func encode(to encoder: Encoder) throws {
        var object = encoder.container(keyedBy: CodingKeys.self)
        try object.encode(period.year, forKey: .year)
        try object.encode(period.quarter, forKey: .quarter)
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
    func quarter(_ period: QuarterPeriod, isPrivate: Bool, cursor: String? = nil) async throws -> InboxPage {
        try await request("quarter.list", params: QuarterParams(period: period, isPrivate: isPrivate, cursor: cursor))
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
