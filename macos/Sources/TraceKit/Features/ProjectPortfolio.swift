import Foundation
import Observation

@MainActor @Observable
final class ProjectPortfolioSession: Identifiable {
    let scope: SharedSearchScope
    private(set) var expired = false
    private(set) var portfolio: ProjectPortfolio?
    private(set) var editor: ProjectPortfolioEditor?

    init(scope: SharedSearchScope) {
        self.scope = scope
    }

    func isCurrent(_ current: SharedSearchScope?) -> Bool {
        !expired && current == scope
    }

    func checkScope(_ known: SharedSearchScope?) {
        // A connection check temporarily clears the active scope. Only a confirmed change ends the session.
        guard let known, known != scope else { return }
        expired = true
        editor?.close()
        editor = nil
        portfolio = nil
    }

    func openRequest(_ row: ProjectPortfolio.Row) {
        guard !expired, editor == nil, let request = ProjectPortfolioRequest(row: row) else { return }
        editor = ProjectPortfolioEditor(request)
    }

    func closeRequest(_ current: ProjectPortfolioEditor) {
        guard editor === current else { return }
        current.close()
        editor = nil
    }

    func shouldLoad(_ current: SharedSearchScope?) -> Bool {
        isCurrent(current) && portfolio == nil
    }

    func receive(_ data: ProjectPortfolio, current: SharedSearchScope?) {
        guard shouldLoad(current) else { return }
        portfolio = data
    }
}

@MainActor @Observable
final class ProjectPortfolioEditor {
    private(set) var draft: ProjectPortfolioRequest
    private(set) var isOpen = true

    init(_ draft: ProjectPortfolioRequest) {
        self.draft = draft
    }

    func update(_ next: ProjectPortfolioRequest) {
        guard isOpen else { return }
        draft = next
    }

    func close() { isOpen = false }
}

struct ProjectPortfolio {
    struct Row: Identifiable {
        let project: TraceProject
        let title: String
        let lead: String?
        let tasks: [PlannerTask]
        let overdue: Int
        let unassigned: Int
        let undated: Int
        let targetExpired: Bool
        let owners: [UUID: String]
        let now: Date
        let zone: TimeZone

        var id: UUID { project.id }
        var needsAttention: Bool { overdue > 0 || targetExpired || unassigned > 0 || undated > 0 }
        var canRequest: Bool { unassigned < tasks.count }

        init(project: TraceProject, tasks: [PlannerTask], snapshot: PlannerSnapshot,
             now: Date, today: String, zone: TimeZone) {
            self.project = project
            self.tasks = tasks
            self.now = now
            self.zone = zone
            title = snapshot.project(project.id)
            lead = project.leadId.map { snapshot.owner($0) }
            owners = snapshot.owners
            overdue = tasks.lazy.filter { $0.due.map { $0 < now } == true }.count
            unassigned = tasks.lazy.filter { $0.entry.ownerId == nil }.count
            undated = tasks.lazy.filter { $0.due == nil }.count
            targetExpired = !tasks.isEmpty && project.targetDate.map { $0 < today } == true
        }

        func precedes(_ other: Row) -> Bool {
            if needsAttention != other.needsAttention { return needsAttention }
            if overdue != other.overdue { return overdue > other.overdue }
            if targetExpired != other.targetExpired { return targetExpired }
            if unassigned != other.unassigned { return unassigned > other.unassigned }
            if undated != other.undated { return undated > other.undated }
            let order = title.localizedStandardCompare(other.title)
            return order == .orderedSame ? id.uuidString < other.id.uuidString : order == .orderedAscending
        }
    }

    let rows: [Row]

    init(snapshot: PlannerSnapshot, now: Date, zone: TimeZone) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: now)
        let grouped = Dictionary(grouping: snapshot.tasks, by: { $0.entry.projectId })
        rows = snapshot.projectRecords.filter { $0.archivedAt == nil }.map { project in
            Row(project: project, tasks: grouped[project.id] ?? [], snapshot: snapshot,
                now: now, today: today, zone: zone)
        }.sorted { $0.precedes($1) }
    }

    func filtered(query: String, risksOnly: Bool) -> [Row] {
        rows.filter { row in
            (!risksOnly || row.needsAttention) &&
                LocalListFilter.includes(query, values: [row.title, row.lead ?? ""])
        }
    }
}

struct ProjectPortfolioRequest {
    struct Owner: Identifiable {
        let id: UUID
        let label: String
        let tasks: [PlannerTask]
        let overdue: Set<UUID>
    }

    let row: ProjectPortfolio.Row
    let owners: [Owner]
    private(set) var owner: Owner
    private(set) var selected = Set<UUID>()
    private var generated = ""
    private var copied: String?
    var text = ""

    var hasUnsavedEdits: Bool { text != generated && text != copied }
    var canCopy: Bool { !selected.isEmpty && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    init?(row: ProjectPortfolio.Row) {
        self.row = row
        let grouped = Dictionary(grouping: row.tasks, by: { $0.entry.ownerId })
        owners = grouped.compactMap { id, tasks -> Owner? in
            guard let id else { return nil }
            let label = row.owners[id] ?? "Ответственный · " + id.uuidString.suffix(8)
            let overdue = tasks.filter { $0.due.map { $0 < row.now } == true }
            return Owner(id: id, label: label, tasks: tasks, overdue: Set(overdue.map(\.id)))
        }.sorted { left, right in
            if left.overdue.count != right.overdue.count { return left.overdue.count > right.overdue.count }
            let order = left.label.localizedStandardCompare(right.label)
            return order == .orderedSame ? left.id.uuidString < right.id.uuidString : order == .orderedAscending
        }
        guard let first = owners.first else { return nil }
        owner = first
        selectOwner(first.id)
    }

    mutating func selectOwner(_ id: UUID) {
        guard let next = owners.first(where: { $0.id == id }) else { return }
        owner = next
        selected = next.overdue.isEmpty ? Set(next.tasks.map(\.id)) : next.overdue
        compose()
    }

    mutating func toggle(_ id: UUID) {
        guard owner.tasks.contains(where: { $0.id == id }) else { return }
        if !selected.insert(id).inserted { selected.remove(id) }
        compose()
    }

    mutating func markCopied() { copied = text }

    func deadline(_ task: PlannerTask) -> String {
        guard let date = projectDisplayDate(task.entry.dueAt, zone: row.zone) else { return "Без срока" }
        return "Срок " + date
    }

    private mutating func compose() {
        let lines = owner.tasks.filter { selected.contains($0.id) }.map { task in
            let title = task.entry.body.split(whereSeparator: \.isNewline).joined(separator: " ")
            return "• \(title) — \(deadline(task).lowercased())"
        }
        let question = lines.count == 1 ? "Уже готово? Если нет, когда ждать результат?"
            : "Что уже готово и когда ждать результат по оставшимся пунктам?"
        generated = lines.isEmpty ? "" : """
            Добрый день! Подскажите, пожалуйста, какой сейчас статус по проекту «\(row.title)»?

            \(lines.joined(separator: "\n"))

            \(question)
            """
        text = generated
        copied = nil
    }
}
