import Foundation

struct TracePerson: Decodable, Sendable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let role: String
    let archivedAt: String?
    let team: String

    init(id: UUID, name: String, role: String, archivedAt: String?, team: String = "") {
        self.id = id
        self.name = name
        self.role = role
        self.archivedAt = archivedAt
        self.team = team
    }

    private enum CodingKeys: CodingKey { case id, name, role, archivedAt, team }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        role = try fields.decode(String.self, forKey: .role)
        archivedAt = try fields.decodeIfPresent(String.self, forKey: .archivedAt)
        team = try fields.decodeIfPresent(String.self, forKey: .team) ?? ""
    }

    var subtitle: String {
        [role, team].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func pickerLabel(in people: [TracePerson]) -> String {
        var label = subtitle.isEmpty ? name : "\(name) · \(subtitle)"
        if people.contains(where: {
            $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
                && $0.role.localizedCaseInsensitiveCompare(role) == .orderedSame
                && $0.team.localizedCaseInsensitiveCompare(team) == .orderedSame
        }) {
            label += " · " + id.uuidString.suffix(8).lowercased()
        }
        if archivedAt != nil { label += " · архив" }
        return label
    }
}

struct TraceProject: Decodable, Sendable, Identifiable, Equatable {
    let id: UUID
    let title: String
    let leadId: UUID?
    let jiraKey: String?
    let state: String
    let targetDate: String?
    let archivedAt: String?

    func pickerLabel(in projects: [TraceProject]) -> String {
        let label = jiraKey.map { "\(title) · \($0)" } ?? title
        if projects.contains(where: {
            $0.id != id && $0.jiraKey == jiraKey &&
                $0.title.localizedCaseInsensitiveCompare(title) == .orderedSame
        }) {
            return label + " · " + id.uuidString.suffix(8).lowercased()
        }
        return label
    }
}

struct DirectoryPage<Item: Decodable & Sendable>: Decodable, Sendable {
    let items: [Item]
    let nextCursor: UUID?
}

enum DirectoryKind: String, Sendable {
    case people, projects
}

enum DirectoryItem: Identifiable, Equatable, Sendable {
    case person(TracePerson), project(TraceProject)

    var id: UUID {
        switch self {
        case .person(let value): value.id
        case .project(let value): value.id
        }
    }
    var title: String {
        switch self {
        case .person(let value): value.name
        case .project(let value): value.title
        }
    }
    var archived: Bool {
        switch self {
        case .person(let value): value.archivedAt != nil
        case .project(let value): value.archivedAt != nil
        }
    }
}

struct DirectoryDraft: Equatable {
    var id: UUID?
    var title = ""
    var role = ""
    var team = ""
    var lead: UUID?
    var jira = ""
    var state = ProjectState.active
    var targetDate = ""

    init() {}

    init(_ item: DirectoryItem) {
        id = item.id
        title = item.title
        switch item {
        case .person(let person):
            role = person.role
            team = person.team
        case .project(let project):
            lead = project.leadId
            jira = project.jiraKey ?? ""
            state = ProjectState(rawValue: project.state) ?? .active
            targetDate = project.targetDate ?? ""
        }
    }

    func matchesCreated(_ item: DirectoryItem) -> Bool {
        func canonical(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !item.archived, item.title == canonical(title) else { return false }
        switch item {
        case .person(let person):
            return person.role == canonical(role) && person.team == canonical(team)
        case .project(let project):
            return project.leadId == lead && project.state == state.rawValue &&
                (project.jiraKey ?? "") == canonical(jira) && (project.targetDate ?? "") == canonical(targetDate)
        }
    }

}

enum ProjectState: String, CaseIterable, Identifiable, Codable, Sendable {
    case planned, active, paused, done
    var id: Self { self }
    var title: String {
        switch self {
        case .planned: "Запланирован"
        case .active: "В работе"
        case .paused: "На паузе"
        case .done: "Завершён"
        }
    }
}

struct DirectoryListParams: Encodable, Sendable {
    var includeArchived = false
    var cursor: UUID?
    var limit: Int? = nil
    var projectId: UUID? = nil
}

struct DirectoryID: Encodable, Sendable {
    let id: UUID
}

private struct PersonFields: Encodable, Sendable {
    var id: UUID?
    let name: String
    let role: String
    let team: String
}

private struct ProjectFields: Encodable, Sendable {
    var id: UUID?
    let title: String
    let leadId: UUID?
    let jiraKey: String?
    let state: ProjectState
    let targetDate: String?

    enum CodingKeys: CodingKey { case id, title, leadId, jiraKey, state, targetDate }
    func encode(to encoder: Encoder) throws {
        var object = encoder.container(keyedBy: CodingKeys.self)
        try object.encodeIfPresent(id, forKey: .id)
        try object.encode(title, forKey: .title)
        try object.encode(leadId, forKey: .leadId)
        try object.encode(jiraKey, forKey: .jiraKey)
        try object.encode(state, forKey: .state)
        try object.encode(targetDate, forKey: .targetDate)
    }
}

private struct DirectoryPatch<Patch: Encodable & Sendable>: Encodable, Sendable {
    let id: UUID
    let patch: Patch
}

extension CoreClient {
    func people(_ params: DirectoryListParams) async throws -> DirectoryPage<TracePerson> {
        try await request("people.list", params: params)
    }

    func projects(_ params: DirectoryListParams) async throws -> DirectoryPage<TraceProject> {
        try await request("projects.list", params: params)
    }

    func directoryItem(_ kind: DirectoryKind, id: UUID, archive: Bool = false) async throws -> DirectoryItem {
        let method = kind.rawValue + (archive ? ".archive" : ".get")
        switch kind {
        case .people:
            return .person(try await request(method, params: DirectoryID(id: id)))
        case .projects:
            return .project(try await request(method, params: DirectoryID(id: id)))
        }
    }

    func saveDirectoryItem(_ kind: DirectoryKind, draft: DirectoryDraft, newID: UUID) async throws -> DirectoryItem {
        switch kind {
        case .people:
            let fields = PersonFields(id: draft.id == nil ? newID : nil, name: draft.title, role: draft.role,
                                      team: draft.team)
            if let id = draft.id {
                return .person(try await request("people.update", params: DirectoryPatch(id: id, patch: fields)))
            }
            return .person(try await request("people.create", params: fields))
        case .projects:
            let fields = ProjectFields(id: draft.id == nil ? newID : nil, title: draft.title,
                                       leadId: draft.lead, jiraKey: draft.jira.isEmpty ? nil : draft.jira,
                                       state: draft.state, targetDate: draft.targetDate.isEmpty ? nil : draft.targetDate)
            if let id = draft.id {
                return .project(try await request("projects.update", params: DirectoryPatch(id: id, patch: fields)))
            }
            return .project(try await request("projects.create", params: fields))
        }
    }
}
