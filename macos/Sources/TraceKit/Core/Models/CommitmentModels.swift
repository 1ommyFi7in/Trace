import Foundation

struct CommitmentEvent: Decodable, Identifiable, Sendable {
    let revision: Int64
    let at: String
    let event: String
    let fromDueAt: String?
    let dueAt: String?
    let fromFollowUpAt: String?
    let followUpAt: String?
    let fromOwnerId: UUID?
    let ownerId: UUID?
    let result: String?
    var id: Int64 { revision }
}

struct CommitmentHistoryPage: Decodable, Sendable {
    let items: [CommitmentEvent]
    let nextCursor: String?
}

private struct CommitmentHistoryParams: Encodable, Sendable {
    let id: UUID
    let cursor: String?
}

struct CommitmentCompletion: Encodable, Sendable {
    static let limit = 2_000
    let id: UUID
    let expectedRevision: Int64
    let result: String?

    init(entry: TraceEntry, result: String) throws {
        let text = TraceMarkdown.canonicalSource(result)
        guard !entry.isPrivate, entry.doneAt == nil, FocusCompletedKind(rawValue: entry.kind) != nil,
              text.unicodeScalars.count <= Self.limit, !text.utf8.contains(0)
        else { throw CoreClientError.protocolViolation }
        id = entry.id
        expectedRevision = entry.revision
        self.result = text.isEmpty ? nil : text
    }
}

extension CoreClient {
    func commitmentHistory(id: UUID, cursor: String? = nil) async throws -> CommitmentHistoryPage {
        let page: CommitmentHistoryPage = try await request(
            "entries.history", params: CommitmentHistoryParams(id: id, cursor: cursor)
        )
        guard page.nextCursor == nil || (!page.items.isEmpty && page.nextCursor != cursor),
              zip(page.items, page.items.dropFirst()).allSatisfy({ $0.revision > $1.revision })
        else { throw CoreClientError.protocolViolation }
        return page
    }

    func completeCommitment(_ entry: TraceEntry, result: String) async throws -> TraceEntry {
        try await request("entries.complete", params: CommitmentCompletion(entry: entry, result: result))
    }

    func commitmentSnapshot(personID: UUID?) async throws -> CommitmentSnapshot {
        var entries: [UUID: TraceEntry] = [:]
        for kind in FocusCompletedKind.allCases {
            var cursor: String?
            var seen = Set<String>()
            repeat {
                try Task.checkCancellation()
                // entries.list also matches participants of the parent meeting.
                let page = try await meetingHistoryPage(.init(kind: kind.rawValue, personId: personID), cursor: cursor)
                for entry in page.items {
                    guard entry.kind == kind.rawValue else { throw CoreClientError.protocolViolation }
                    if entries[entry.id].map({ $0.revision >= entry.revision }) != true { entries[entry.id] = entry }
                }
                cursor = page.nextCursor
                if let cursor, page.items.isEmpty || !seen.insert(cursor).inserted {
                    throw CoreClientError.protocolViolation
                }
            } while cursor != nil
        }
        let people: [TracePerson] = try await quarterDirectory("people.list")
        let projects: [TraceProject] = try await quarterDirectory("projects.list")
        try Task.checkCancellation()
        return try CommitmentSnapshot(entries: Array(entries.values), people: people, projects: projects, personID: personID)
    }
}
