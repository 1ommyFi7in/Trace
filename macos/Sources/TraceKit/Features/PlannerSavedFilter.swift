import Foundation

struct PlannerSavedFilter: Identifiable, Equatable, Codable {
    let id: UUID
    let name: String
    let filters: PlannerFilters

    init(name: String, filters: PlannerFilters) {
        self.id = UUID()
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.filters = filters
    }

    var valid: Bool {
        !name.isEmpty && name.count <= 60 && name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !name.contains(where: \.isNewline) && !filters.isEmpty
    }

    func conflicts(with existing: [PlannerSavedFilter]) -> Bool {
        existing.contains { $0.name.lowercased() == name.lowercased() }
    }

    static func store(scope: SharedSearchScope, directory: URL = URL.applicationSupportDirectory
        .appending(path: "Trace/PlannerFilters", directoryHint: .isDirectory)) -> ScopedLocalStore<Self> {
        let key = scope.workspace.uuidString + ":" + (scope.database.map { "db:" + $0 } ?? "none")
        return ScopedLocalStore(directory: directory, key: key) { items in
            items.allSatisfy(\.valid) && Set(items.map(\.id)).count == items.count &&
                Set(items.map { $0.name.lowercased() }).count == items.count
        }
    }
}

extension PlannerFilters: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, owner, project, query
    }

    init(from decoder: Decoder) throws {
        // Отсутствующий ключ означает повреждение, а явный null — отсутствие ограничения.
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let raw = try values.decode(String?.self, forKey: .kind) {
            guard let kind = FocusCompletedKind(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(forKey: .kind, in: values, debugDescription: "Invalid task kind")
            }
            self.kind = kind
        }
        owner = try values.decode(UUID?.self, forKey: .owner)
        project = try values.decode(UUID?.self, forKey: .project)
        query = try values.decode(String.self, forKey: .query)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(kind?.rawValue, forKey: .kind)
        try values.encode(owner, forKey: .owner)
        try values.encode(project, forKey: .project)
        try values.encode(query, forKey: .query)
    }
}
