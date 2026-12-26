import Foundation

enum AgendaGroup: String, CaseIterable, Identifiable, Sendable {
    case mine, theirs, past, goals
    var id: Self { self }
    var title: String {
        switch self {
        case .mine: "Мои открытые обещания"
        case .theirs: "Открытые обещания собеседника"
        case .past: "Прошлые пункты"
        case .goals: "Цели"
        }
    }
}

struct AgendaPage: Decodable, Sendable {
    let mine: [TraceEntry]
    let theirs: [TraceEntry]
    let past: [TraceEntry]
    let goals: [TraceEntry]
    let nextCursor: String?

    subscript(group: AgendaGroup) -> [TraceEntry] {
        switch group {
        case .mine: mine
        case .theirs: theirs
        case .past: past
        case .goals: goals
        }
    }
}

private struct AgendaParams: Encodable, Sendable {
    let personId: UUID
    let isPrivate: Bool
    let cursor: String?

    enum CodingKeys: String, CodingKey {
        case personId, cursor
        case isPrivate = "private"
    }
}

struct MeetingActionDraft: Identifiable, Sendable {
    let id = UUID()
    var body = ""
    var ownerId: UUID?

    var canonicalBody: String { TraceMarkdown.canonicalSource(body) }
}

struct MeetingDraft: Sendable {
    let id = UUID()
    var body = ""
    var dueAt: Date?
    var isProjectMeeting = false
    var projectId: UUID?
    var otherPeople: Set<UUID> = []
    var actions: [MeetingActionDraft] = []

    var canSave: Bool {
        !TraceMarkdown.canonicalSource(body).isEmpty &&
            (!isProjectMeeting || (projectId != nil && !otherPeople.isEmpty)) &&
            actions.allSatisfy { !$0.canonicalBody.isEmpty }
    }
}

private struct MeetingHeader: Encodable, Sendable {
    let id: UUID
    let body: String
    let participants: [UUID]
    let isPrivate: Bool
    let projectId: UUID?
    let dueAt: String?

    enum CodingKeys: String, CodingKey {
        case id, body, participants, projectId, dueAt
        case isPrivate = "private"
    }
}

private struct MeetingActionInput: Encodable, Sendable {
    let id: UUID
    let body: String
    let ownerId: UUID?
}

private struct MeetingParams: Encodable, Sendable {
    let meeting: MeetingHeader
    let actions: [MeetingActionInput]
}

struct StoredMeeting: Decodable, Sendable {
    let meetingId: UUID
    let actionIds: [UUID]
}

extension CoreClient {
    func agenda(person: UUID, isPrivate: Bool, cursor: String? = nil) async throws -> AgendaPage {
        try await request("meeting.agenda", params: AgendaParams(personId: person, isPrivate: isPrivate, cursor: cursor))
    }

    func createMeeting(person: UUID?, draft: MeetingDraft, isPrivate: Bool) async throws -> StoredMeeting {
        var participants = draft.otherPeople
        if let person { participants.insert(person) }
        let ordered = participants.sorted { $0.uuidString < $1.uuidString }
        return try await request(
            "meeting.createWithActions",
            params: MeetingParams(
                meeting: MeetingHeader(id: draft.id, body: draft.body, participants: ordered, isPrivate: isPrivate,
                                       projectId: draft.projectId, dueAt: LinkedEntryCreation.dateString(draft.dueAt)),
                actions: draft.actions.map { MeetingActionInput(id: $0.id, body: $0.canonicalBody, ownerId: $0.ownerId) }
            )
        )
    }
}
