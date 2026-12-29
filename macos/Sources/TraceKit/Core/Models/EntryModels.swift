import Foundation

public struct TraceEntry: Decodable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let kind: String
    public let body: String
    public let projectId: UUID?
    public let ownerId: UUID?
    public let parentId: UUID?
    public let participants: [UUID]
    public let dueAt: String?
    public let followUpAt: String?
    public let doneAt: String?
    public let createdAt: String
    public let updatedAt: String
    public let revision: Int64
    public let isPrivate: Bool
    public let goalResult: String?
    public var durationMinutes: Int? = nil
    public var meetingType: String? = nil
    public var attachmentCount: Int? = nil

    enum CodingKeys: String, CodingKey {
        case id, kind, body, projectId, ownerId, parentId, participants, durationMinutes, meetingType, attachmentCount
        case dueAt, followUpAt, doneAt, createdAt, updatedAt, revision, goalResult
        case isPrivate = "private"
    }

    public var creationDate: Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: createdAt) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: createdAt)
    }
}

struct EntryVersion: Decodable, Sendable {
    let id: UUID
    let revision: Int64
}

struct InboxPage: Decodable, Sendable {
    let items: [TraceEntry]
    let nextCursor: String?
}

enum InboxStatus: String, CaseIterable, Identifiable, Codable, Sendable {
    case open, completed
    var id: Self { self }
    var title: String { self == .open ? "Открытые" : "Завершённые" }
}

struct CaptureDraft: Equatable, Sendable {
    var body = ""
    var isPrivate = false
    var selection: EntrySelection? {
        didSet {
            if oldValue?.kind != selection?.kind { estimateText = "" }
        }
    }
    var estimateText = ""

    var supportsEstimate: Bool { selection?.kind == "action" || selection?.kind == "waiting" }

    func creation(id: UUID) -> LinkedEntryCreation {
        LinkedEntryCreation(id: id, kind: selection?.kind ?? "inbox", body: canonicalBody,
                            projectId: selection?.project?.id, ownerId: selection?.owner?.id,
                            participants: selection?.people.map(\.id) ?? [], dueAt: selection?.dueAt,
                            durationMinutes: supportsEstimate ? Int(estimateText) : nil, isPrivate: isPrivate)
    }

    var canonicalBody: String { TraceMarkdown.canonicalSource(body) }
    var isValid: Bool {
        !canonicalBody.isEmpty && canonicalBody.utf8.count <= 16 * 1024 &&
        !canonicalBody.utf8.contains(0) &&
        (estimateText.isEmpty || (supportsEstimate && MeetingTiming.validInput(estimateText)))
    }
}

protocol CaptureAPI: Sendable {
    func createInbox(id: UUID, draft: CaptureDraft) async throws -> EntryVersion
    func readEntry(id: UUID, isPrivate: Bool) async throws -> TraceEntry
}

struct EntryLinksDraft: Sendable, Equatable {
    var kind: String
    var projectID: UUID?
    var ownerID: UUID?
    var participantIDs: Set<UUID>
    var parentID: UUID?
    var durationMinutes: Int?
    var meetingType: String?
    var supportsDuration: Bool { ["action", "waiting", "meeting"].contains(kind) }

    mutating func changeKind(_ newKind: String) {
        if (kind == "meeting") != (newKind == "meeting") { durationMinutes = nil }
        kind = newKind
        if !supportsDuration { durationMinutes = nil }
        if kind != "meeting" { meetingType = nil }
    }

    init(_ entry: TraceEntry) {
        kind = entry.kind
        projectID = entry.projectId
        ownerID = entry.ownerId
        participantIDs = Set(entry.participants)
        parentID = entry.parentId
        durationMinutes = entry.durationMinutes
        meetingType = entry.meetingType
    }
}

enum InboxGroup: String, Encodable, Sendable {
    case unassigned, attachments
}

struct EntryFilters: Encodable, Sendable {
    var kind: String? = nil
    var status: InboxStatus? = nil
    var isPrivate = false
    var projectId: UUID? = nil
    var personId: UUID? = nil
    var ownerId: UUID? = nil
    var meetingItems: String? = nil
    var inboxGroup: InboxGroup? = nil

    enum CodingKeys: String, CodingKey {
        case kind, status, projectId, personId, ownerId, meetingItems, inboxGroup
        case isPrivate = "private"
    }
}

private struct EntriesListParams: Encodable, Sendable {
    let filters: EntryFilters
    let cursor: String?
    let limit: Int?
}

private struct EntryReadParams: Encodable, Sendable {
    let id: UUID
    let isPrivate: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case isPrivate = "private"
    }
}

private struct EntryMutationParams: Encodable, Sendable {
    struct Patch: Encodable, Sendable {
        let body: String
        let isPrivate: Bool
        let links: EntryLinksDraft?
        let previousParent: UUID?

        enum CodingKeys: String, CodingKey {
            case body, kind, projectId, ownerId, participants, parentId, durationMinutes, meetingType
            case isPrivate = "private"
        }

        func encode(to encoder: Encoder) throws {
            var object = encoder.container(keyedBy: CodingKeys.self)
            try object.encode(body, forKey: .body)
            try object.encode(isPrivate, forKey: .isPrivate)
            if let links {
                try object.encode(links.kind, forKey: .kind)
                if links.supportsDuration { try object.encode(links.durationMinutes, forKey: .durationMinutes) }
                if links.kind == "meeting" { try object.encode(links.meetingType, forKey: .meetingType) }
                try object.encode(links.projectID, forKey: .projectId)
                try object.encode(links.ownerID, forKey: .ownerId)
                try object.encode(links.participantIDs.sorted { $0.uuidString < $1.uuidString }, forKey: .participants)
                // A redacted private parent appears nil. Leave the edge alone unless edited.
                if links.parentID != previousParent {
                    try object.encode(links.parentID, forKey: .parentId)
                }
            }
        }
    }

    let id: UUID
    let expectedRevision: Int64
    let isPrivate: Bool
    var patch: Patch? = nil

    enum CodingKeys: String, CodingKey {
        case id, expectedRevision, patch
        case isPrivate = "private"
    }
}

extension CoreClient: CaptureAPI {
    func createInbox(id: UUID, draft: CaptureDraft) async throws -> EntryVersion {
        try await createLinkedEntry(draft.creation(id: id))
    }

    func readEntry(id: UUID, isPrivate: Bool) async throws -> TraceEntry {
        try await request("entries.get", params: EntryReadParams(id: id, isPrivate: isPrivate))
    }

    func overviewRecent() async throws -> InboxPage {
        try await overviewRequest("entries.list", params: EntriesListParams(filters: .init(), cursor: nil, limit: 5))
    }

    func reminderEntries(cursor: String?) async throws -> InboxPage {
        try await overviewRequest("entries.list",
                                  params: EntriesListParams(filters: .init(status: .open), cursor: cursor, limit: 100))
    }

    func inboxPage(status: InboxStatus, isPrivate: Bool, group: InboxGroup? = nil, cursor: String?) async throws -> InboxPage {
        try await relatedEntries(.init(kind: "inbox", status: status, isPrivate: isPrivate, inboxGroup: group), cursor: cursor)
    }

    func relatedEntries(_ filters: EntryFilters = .init(), cursor: String? = nil, limit: Int? = nil) async throws -> InboxPage {
        try await request("entries.list", params: EntriesListParams(filters: filters, cursor: cursor, limit: limit))
    }

    // The person picker and history are loaded together. Leave interactive
    // calls first in line and retry only a busy read, never a mutation.
    func meetingHistoryPage(_ filters: EntryFilters, cursor: String?) async throws -> InboxPage {
        let params = EntriesListParams(filters: filters, cursor: cursor, limit: 100)
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            do { return try await backgroundRequest("entries.list", params: params) }
            catch CoreClientError.busy where ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(90))
            }
        }
    }

    func editEntry(_ entry: TraceEntry, draft: CaptureDraft, links: EntryLinksDraft? = nil) async throws -> TraceEntry {
        try await request("entries.update", params: EntryMutationParams(
            id: entry.id, expectedRevision: entry.revision, isPrivate: entry.isPrivate,
            patch: .init(body: draft.canonicalBody, isPrivate: draft.isPrivate, links: links, previousParent: entry.parentId)
        ))
    }

    func markEntry(_ entry: TraceEntry, completed: Bool) async throws -> TraceEntry {
        try await request(completed ? "entries.complete" : "entries.reopen", params: EntryMutationParams(
            id: entry.id, expectedRevision: entry.revision, isPrivate: entry.isPrivate
        ))
    }
}

struct LinkedEntryCreation: Encodable, Sendable, Equatable {
    let id: UUID
    let kind: String
    let body: String
    var projectId: UUID?
    var ownerId: UUID?
    var participants: [UUID] = []
    var dueAt: String?
    var followUpAt: String?
    var durationMinutes: Int?
    var isPrivate = false

    enum CodingKeys: String, CodingKey {
        case id, kind, body, projectId, ownerId, participants, dueAt, followUpAt, durationMinutes
        case isPrivate = "private"
    }

    static func dateString(_ date: Date?) -> String? {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return date.map { format.string(from: $0) }
    }
}

extension CoreClient {
    func createLinkedEntry(_ entry: LinkedEntryCreation) async throws -> EntryVersion {
        try await request("entries.create", params: entry)
    }
}
