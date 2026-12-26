import Foundation
import Observation

enum ProjectMaterialMode: String, CaseIterable, Identifiable {
    case agenda, report, blockers

    var id: Self { self }
    var title: String {
        switch self {
        case .agenda: "Повестка встречи"
        case .report: "Отчёт за период"
        case .blockers: "Блокеры"
        }
    }
}

struct ProjectMaterialRow: Identifiable {
    enum Group: String, CaseIterable {
        case action = "Действия"
        case waiting = "Ожидания"
        case risk = "Риски"
        case decision = "Решения"
        case completed = "Завершено"
    }

    let entry: TraceEntry
    let group: Group
    let owner: String?
    let details: String
    var id: UUID { entry.id }
}

@MainActor @Observable
final class ProjectMaterials: Identifiable {
    let id = UUID()
    let project: TraceProject
    private let client: CoreClient
    private let now: Date
    private let zone: TimeZone
    private var records: [TraceEntry] = []
    private var people: [UUID: String] = [:]
    private(set) var rows: [ProjectMaterialRow] = []
    private(set) var loading = false
    private(set) var error: String?
    private(set) var generatedText = ""
    private(set) var generatedMode: ProjectMaterialMode?
    var text = ""
    var query = ""
    var selection: Set<UUID> = []
    var mode = ProjectMaterialMode.agenda {
        didSet { updateRows() }
    }
    var days = 7 {
        didSet { updateRows() }
    }

    init(project: TraceProject, client: CoreClient, now: Date = Date(), zone: TimeZone = .autoupdatingCurrent) {
        self.project = project
        self.client = client
        self.now = now
        self.zone = zone
    }

    var visible: [ProjectMaterialRow] {
        rows.filter { LocalListFilter.includes(query, values: [$0.entry.body, $0.owner ?? "", $0.group.rawValue]) }
    }

    var hasEdits: Bool { text != generatedText }

    private var since: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let count = mode == .report ? days : 7
        return calendar.date(byAdding: .day, value: 1 - count, to: calendar.startOfDay(for: now)) ?? now
    }

    var period: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.timeZone = zone
        formatter.dateFormat = "dd.MM.yyyy"
        return formatter.string(from: since) + " – " + formatter.string(from: now)
    }

    func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        error = nil
        do {
            let entries = try await client.projectMaterialEntries(project.id)
            let names = try await client.projectMaterialOwners(project.id)
            try Task.checkCancellation()
            records = entries
            people = names
            updateRows()
        } catch is CancellationError {
        } catch {
            self.error = directoryMessage(error)
        }
    }

    func selectVisible() {
        selection.formUnion(visible.map(\.id))
    }

    func compose() {
        let selected = rows.filter { selection.contains($0.id) }
        guard !selected.isEmpty else { return }
        let heading = mode == .report ? "Отчёт за " + period : mode.title
        var sections = ["# \(heading) · \(singleLine(project.title))"]
        for group in ProjectMaterialRow.Group.allCases {
            let lines = selected.filter { $0.group == group }.map { row in
                let body = singleLine(row.entry.body)
                return "- " + body + (row.details.isEmpty ? "" : " — " + row.details)
            }
            if !lines.isEmpty {
                sections.append("## " + group.rawValue + "\n\n" + lines.joined(separator: "\n"))
            }
        }
        generatedText = sections.joined(separator: "\n\n")
        generatedMode = mode
        text = generatedText
    }

    private func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private func updateRows() {
        let start = since
        rows = records.compactMap { entry in
            guard let group = group(for: entry, since: start) else { return nil }
            let owner = entry.ownerId.map { people[$0] ?? "Ответственный не найден" }
            var details: [String] = []
            if let owner { details.append(singleLine(owner)) }
            if let date = projectDisplayDate(entry.dueAt, zone: zone) { details.append("Срок " + date) }
            if let date = projectDisplayDate(entry.followUpAt, zone: zone) { details.append("Повторный контакт " + date) }
            if let date = projectDisplayDate(entry.doneAt, zone: zone) { details.append("Завершено " + date) }
            if group == .decision, let date = projectDisplayDate(entry.createdAt, zone: zone) { details.append(date) }
            return ProjectMaterialRow(entry: entry, group: group, owner: owner, details: details.joined(separator: " · "))
        }
        selection.formIntersection(rows.map(\.id))
    }

    private func group(for entry: TraceEntry, since: Date) -> ProjectMaterialRow.Group? {
        if entry.kind == "decision" {
            guard mode != .blockers else { return nil }
            if mode == .report {
                guard let date = entry.creationDate, date >= since, date <= now else { return nil }
            }
            return .decision
        }
        if let done = entry.doneAt {
            guard mode != .blockers, ["action", "waiting"].contains(entry.kind),
                  let date = focusDate(done), date >= since, date <= now else { return nil }
            return .completed
        }
        switch entry.kind {
        case "waiting": return .waiting
        case "risk": return .risk
        case "action": return mode == .blockers ? nil : .action
        default: return nil
        }
    }
}

private extension CoreClient {
    func projectMaterialEntries(_ id: UUID) async throws -> [TraceEntry] {
        var cursor: String?
        var cursors = Set<String>()
        var seen = Set<UUID>()
        var entries: [TraceEntry] = []
        repeat {
            try Task.checkCancellation()
            let page = try await relatedEntries(.init(projectId: id), cursor: cursor, limit: 100)
            for entry in page.items where !entry.isPrivate && entry.projectId == id && seen.insert(entry.id).inserted {
                entries.append(entry)
            }
            cursor = page.nextCursor
            if let cursor, page.items.isEmpty || !cursors.insert(cursor).inserted {
                throw CoreClientError.protocolViolation
            }
        } while cursor != nil
        return entries
    }

    func projectMaterialOwners(_ id: UUID) async throws -> [UUID: String] {
        var cursor: UUID?
        var cursors = Set<UUID>()
        var names: [UUID: String] = [:]
        repeat {
            try Task.checkCancellation()
            let page = try await people(.init(includeArchived: true, cursor: cursor, limit: 100, projectId: id))
            for person in page.items { names[person.id] = person.name }
            cursor = page.nextCursor
            if let cursor, page.items.isEmpty || !cursors.insert(cursor).inserted {
                throw CoreClientError.protocolViolation
            }
        } while cursor != nil
        return names
    }
}
