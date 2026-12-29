import Foundation

public struct BackupManifest: Decodable, Sendable {
    public let product: String
    public let format: Int
    public let pg: Int
    public let schema: Int
    public let workspace: UUID
    public let created: String
    public let sha256: String

    var formatName: String {
        switch format {
        case 1: "Trace Backup v1 · ZIP"
        case 2: "Trace Backup v2 · бинарный"
        default: "Trace Backup v\(format)"
        }
    }

    public var date: Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: created) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: created)
    }
}

public struct BackupInspection: Decodable, Sendable {
    public let manifest: BackupManifest
    public let fingerprint: String
}

public struct BackupExport: Decodable, Sendable {
    public let path: String
    public let manifest: BackupManifest
}

public struct BackupSwitch: Decodable, Sendable {
    public let workspace: UUID
    public let database: String
}

public struct TransferProgress: Decodable, Sendable {
    public let stage: String
}

struct CancelRequest: Encodable {
    let v = 1
    let id: String
    let event = "cancel"
}

struct ExportParams: Encodable, Sendable { let directory: String }
struct InspectParams: Encodable, Sendable { let path: String }
struct RestoreParams: Encodable, Sendable {
    let path: String
    let fingerprint: String
    let confirmed = true
}
struct RollbackParams: Encodable, Sendable {
    let database: String
    let confirmed = true
}
