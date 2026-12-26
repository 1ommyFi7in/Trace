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

struct MeetingSuggestion {
    private var originalDate: Date?
    private var appliedDate: Date?
    private var projectId: UUID?
    private var personId: UUID?
    private var added = Set<UUID>()
    var editedDate = false
    var editedFormat = false
    var editedPeople = Set<UUID>()

    mutating func apply(_ suggestion: EntrySuggestion, people: [TracePerson], draft: inout MeetingDraft,
                        invited: inout TracePerson?) {
        clear(draft: &draft, invited: &invited)
        if !editedDate, let date = focusDate(suggestion.dueAt) {
            originalDate = draft.dueAt
            appliedDate = date
            draft.dueAt = date
        }
        if !editedFormat, invited == nil, draft.projectId == nil, let project = suggestion.project {
            draft.isProjectMeeting = true
            projectId = project.id
            draft.projectId = project.id
        }
        let candidates = people.filter { !editedPeople.contains($0.id) && !draft.otherPeople.contains($0.id) }
        if !editedFormat && !draft.isProjectMeeting && invited == nil {
            invited = candidates.first
            personId = invited?.id
        }
        added = Set(candidates.map(\.id))
        if let invited { added.remove(invited.id) }
        draft.otherPeople.formUnion(added)
    }

    mutating func clear(draft: inout MeetingDraft, invited: inout TracePerson?) {
        if !editedDate && draft.dueAt == appliedDate { draft.dueAt = originalDate }
        if !editedFormat, let projectId, draft.projectId == projectId {
            draft.projectId = nil
            draft.isProjectMeeting = false
        }
        if !editedFormat && invited?.id == personId { invited = nil }
        draft.otherPeople.subtract(added.subtracting(editedPeople))
        originalDate = nil
        appliedDate = nil
        personId = nil
        projectId = nil
        added = []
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
