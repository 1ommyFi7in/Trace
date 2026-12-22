import Foundation

struct TraceAttachment: Decodable, Sendable, Identifiable {
    let id: UUID
    let entryId: UUID
    let filename: String
    let contentType: String
    let size: Int
}

private struct AttachmentParams: Encodable, Sendable {
    let entryId: UUID
    let isPrivate: Bool
    var id: UUID? = nil
    var path: String? = nil
    var directory: String? = nil
    var filename: String? = nil
    var cursor: UUID? = nil

    enum CodingKeys: String, CodingKey {
        case entryId, id, path, directory, filename, cursor
        case isPrivate = "private"
    }
}

private struct SavedAttachment: Decodable, Sendable { let path: String }
private struct RemovedAttachment: Decodable, Sendable { let removed: Bool }

extension CoreClient {
    func entryAttachments(_ entry: TraceEntry, cursor: UUID? = nil) async throws -> DirectoryPage<TraceAttachment> {
        try await request("attachments.list", params: AttachmentParams(
            entryId: entry.id, isPrivate: entry.isPrivate, cursor: cursor
        ))
    }

    func addAttachment(_ entry: TraceEntry, url: URL, id: UUID) async throws -> TraceAttachment {
        try await request("attachments.add", params: AttachmentParams(
            entryId: entry.id, isPrivate: entry.isPrivate, id: id, path: url.path
        ))
    }

    func saveAttachment(_ entry: TraceEntry, item: TraceAttachment, url: URL) async throws -> URL {
        let result: SavedAttachment = try await request("attachments.save", params: AttachmentParams(
            entryId: entry.id, isPrivate: entry.isPrivate, id: item.id,
            directory: url.deletingLastPathComponent().path, filename: url.lastPathComponent
        ))
        return URL(fileURLWithPath: result.path)
    }

    func removeAttachment(_ entry: TraceEntry, item: TraceAttachment) async throws {
        let result: RemovedAttachment = try await request("attachments.remove", params: AttachmentParams(
            entryId: entry.id, isPrivate: entry.isPrivate, id: item.id
        ))
        guard result.removed else { throw CoreClientError.protocolViolation }
    }
}
