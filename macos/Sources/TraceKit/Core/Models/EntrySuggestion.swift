import Foundation

struct EntrySuggestion: Decodable, Equatable, Sendable {
    struct Match: Decodable, Equatable, Sendable, Identifiable {
        let id: UUID
        let name: String
    }

    let title: String
    let kind: String
    let feature: String?
    let epic: String?
    let project: Match?
    let people: [Match]
    let owner: Match?
    let date: String?
    let time: String?
    let dueAt: String?
    let warnings: [String]

    var hasDetails: Bool {
        kind != "inbox" || feature != nil || epic != nil || project != nil || !people.isEmpty ||
            owner != nil || date != nil || time != nil || !warnings.isEmpty
    }

    var dateTime: String { [date, time].compactMap { $0 }.joined(separator: " ") }

    func selection(isPrivate: Bool) -> EntrySelection {
        var selected = EntrySelection(kind: kind, project: project, people: people, owner: owner, dueAt: dueAt)
        if !selected.isValid(isPrivate: isPrivate) { selected.kind = "inbox" }
        return selected
    }
}

struct EntrySelection: Equatable, Sendable {
    var kind: String
    var project: EntrySuggestion.Match?
    var people: [EntrySuggestion.Match]
    var owner: EntrySuggestion.Match?
    var dueAt: String?

    var isEmpty: Bool {
        kind == "inbox" && project == nil && people.isEmpty && owner == nil && dueAt == nil
    }

    func isValid(isPrivate: Bool) -> Bool {
        switch kind {
        case "goal": return isPrivate
        case "waiting": return owner != nil
        case "meeting": return !people.isEmpty
        case "inbox", "action", "decision", "risk": return true
        default: return false
        }
    }
}

struct EntryParseParams: Encodable, Sendable {
    let body: String
    let timeZone: String
}

extension CoreClient {
    func parseEntry(_ params: EntryParseParams) async throws -> EntrySuggestion {
        try await backgroundRequest("entries.parse", params: params)
    }

    func matchedPerson(_ match: EntrySuggestion.Match) async throws -> TracePerson {
        guard case .person(let person) = try await directoryItem(.people, id: match.id),
              person.name == match.name, person.archivedAt == nil else {
            throw CoreClientError.protocolViolation
        }
        return person
    }

    func matchedProject(_ match: EntrySuggestion.Match) async throws -> TraceProject {
        guard case .project(let project) = try await directoryItem(.projects, id: match.id),
              project.title == match.name, project.archivedAt == nil else {
            throw CoreClientError.protocolViolation
        }
        return project
    }
}
