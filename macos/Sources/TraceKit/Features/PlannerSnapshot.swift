import Foundation

struct PlannerTask: Identifiable, Sendable {
    let entry: TraceEntry
    let due: Date?
    var id: UUID { entry.id }

    init(_ entry: TraceEntry) throws {
        guard !entry.isPrivate, entry.doneAt == nil,
              FocusCompletedKind(rawValue: entry.kind) != nil,
              entry.durationMinutes.map(MeetingTiming.durationRange.contains) ?? true
        else { throw CoreClientError.protocolViolation }
        self.entry = entry
        due = focusDate(entry.dueAt)
        guard entry.dueAt == nil || due != nil else { throw CoreClientError.protocolViolation }
    }
}

struct PlannerSnapshot: Sendable {
    let tasks: [PlannerTask]
    let owners: [UUID: String]
    let projects: [UUID: String]
    let projectRecords: [TraceProject]

    init(entries: [TraceEntry], people: [TracePerson], projects: [TraceProject]) throws {
        tasks = try entries.map(PlannerTask.init).sorted { left, right in
            let a = left.due ?? .distantFuture
            let b = right.due ?? .distantFuture
            return a == b ? left.id.uuidString < right.id.uuidString : a < b
        }
        owners = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.pickerLabel(in: people)) })
        self.projects = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.pickerLabel(in: projects)) })
        projectRecords = projects
    }

    func owner(_ id: UUID?) -> String {
        guard let id else { return "Без ответственного" }
        return owners[id] ?? "Ответственный · " + id.uuidString.suffix(8)
    }

    func project(_ id: UUID?) -> String {
        guard let id else { return "Без проекта" }
        return projects[id] ?? "Проект · " + id.uuidString.suffix(8)
    }
}

extension CoreClient {
    func plannerSnapshot() async throws -> PlannerSnapshot {
        var entries: [TraceEntry] = []
        var ids = Set<UUID>()
        for kind in FocusCompletedKind.allCases {
            var cursor: String?
            var cursors = Set<String>()
            repeat {
                try Task.checkCancellation()
                let page = try await relatedEntries(.init(kind: kind.rawValue, status: .open), cursor: cursor, limit: 100)
                for entry in page.items {
                    guard entry.kind == kind.rawValue else { throw CoreClientError.protocolViolation }
                    if ids.insert(entry.id).inserted { entries.append(entry) }
                }
                cursor = page.nextCursor
                if let cursor, page.items.isEmpty || !cursors.insert(cursor).inserted {
                    throw CoreClientError.protocolViolation
                }
            } while cursor != nil
        }
        let people = try await plannerDirectory(people)
        let projects = try await plannerDirectory(projects)
        try Task.checkCancellation()
        return try PlannerSnapshot(entries: entries, people: people, projects: projects)
    }

    private func plannerDirectory<Item: Decodable & Sendable & Identifiable>(
        _ fetch: (DirectoryListParams) async throws -> DirectoryPage<Item>
    ) async throws -> [Item] where Item.ID == UUID {
        var items: [Item] = []
        var ids = Set<UUID>()
        var cursor: UUID?
        var cursors = Set<UUID>()
        repeat {
            try Task.checkCancellation()
            let page = try await fetch(.init(includeArchived: true, cursor: cursor, limit: 100))
            items.append(contentsOf: page.items.filter { ids.insert($0.id).inserted })
            cursor = page.nextCursor
            if let cursor, page.items.isEmpty || !cursors.insert(cursor).inserted {
                throw CoreClientError.protocolViolation
            }
        } while cursor != nil
        return items
    }
}
