import Foundation

enum PersonalNoteKind: String, Sendable {
    case feedback, goal
    var title: String { self == .goal ? "Цель" : "Обратная связь" }
}

struct PersonalDraft {
    let id: UUID
    var body: String
    var goalResult: String

    init(entry: TraceEntry? = nil) {
        id = entry?.id ?? UUID()
        body = entry?.body ?? ""
        goalResult = entry?.goalResult ?? ""
    }
}

private struct PersonalCreate: Encodable, Sendable {
    let id: UUID
    let kind: String
    let body: String
    let participants: [UUID]
    let isPrivate = true

    enum CodingKeys: String, CodingKey {
        case id, kind, body, participants
        case isPrivate = "private"
    }
}

private struct PersonalUpdate: Encodable, Sendable {
    struct Patch: Encodable, Sendable {
        let body: String
        let updateResult: Bool
        let goalResult: String?

        enum CodingKeys: String, CodingKey { case body, goalResult }

        func encode(to encoder: Encoder) throws {
            var object = encoder.container(keyedBy: CodingKeys.self)
            try object.encode(body, forKey: .body)
            if updateResult { try object.encode(goalResult, forKey: .goalResult) }
        }
    }

    let id: UUID
    let expectedRevision: Int64
    let patch: Patch
    let isPrivate = true

    enum CodingKeys: String, CodingKey {
        case id, expectedRevision, patch
        case isPrivate = "private"
    }
}

extension CoreClient {
    func createPersonal(_ draft: PersonalDraft, kind: PersonalNoteKind, person: UUID) async throws -> UUID {
        let result: EntryVersion = try await request("entries.create", params: PersonalCreate(
            id: draft.id, kind: kind.rawValue, body: draft.body, participants: [person]
        ))
        return result.id
    }

    func updatePersonal(_ entry: TraceEntry, draft: PersonalDraft) async throws -> TraceEntry {
        let result = TraceMarkdown.canonicalSource(draft.goalResult)
        return try await request("entries.update", params: PersonalUpdate(
            id: entry.id, expectedRevision: entry.revision,
            patch: .init(body: draft.body, updateResult: entry.kind == "goal",
                         goalResult: result.isEmpty ? nil : result)
        ))
    }
}
