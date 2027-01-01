import Foundation
import Observation

struct PlannerChange: Identifiable {
    let id = UUID()
    let scope: SharedSearchScope
    let tasks: [PlannerTask]
    var due: Date?
}

struct PlannerResult {
    struct Issue: Identifiable {
        let id: UUID
        let title: String
        let message: String

        init(_ task: PlannerTask, message: String) {
            id = task.id
            let summary = String(TraceMarkdown.summary(task.entry.body).characters)
            let firstLine = summary.split(whereSeparator: \.isNewline).first ?? "Поручение"
            let short = String(firstLine.prefix(72)) + (firstLine.count > 72 ? "…" : "")
            title = short + " · " + id.uuidString.suffix(8).lowercased()
            self.message = message
        }
    }

    var changed = 0
    var notice: String?
    var failures: [Issue] = []
    var uncertain = false
    var skipped: [Issue] = []
}

enum PlannerMode: String, CaseIterable, Identifiable {
    case week, workload, board
    var id: Self { self }

    var title: String {
        switch self {
        case .week: "Неделя"
        case .workload: "Нагрузка по людям"
        case .board: "Канбан по срокам"
        }
    }
}

@MainActor @Observable
final class PlannerModel {
    enum Presentation {
        case loading, recovery(String), retry(String), content(PlannerSnapshot)
    }

    private let client: CoreClient
    private var generation = 0
    private var selectionScope: SharedSearchScope?
    private(set) var scope: SharedSearchScope?
    private(set) var snapshot: PlannerSnapshot?
    private(set) var loading = false
    private(set) var saving = false
    private(set) var error: String?
    private(set) var result: PlannerResult?
    var anchor = Date()
    var queue: PlannerQueue = .week {
        didSet { selection.removeAll() }
    }
    var filters = PlannerFilters() {
        didSet { selection.removeAll() }
    }
    private(set) var mode: PlannerMode = .week {
        didSet {
            guard mode != oldValue else { return }
            selection.removeAll()
            lane = nil
        }
    }
    var workload: Bool {
        get { mode == .workload }
        set { if newValue || workload { mode = newValue ? .workload : .week } }
    }
    var showBoard: Bool {
        get { mode == .board }
        set { if newValue || showBoard { mode = newValue ? .board : .week } }
    }
    var filtersExpanded = false
    var lane: PlannerLane?
    var savedFilters: [PlannerSavedFilter] = []
    var selection = Set<UUID>()

    init(client: CoreClient) {
        self.client = client
    }

    func presentation(in workspace: WorkspaceModel) -> Presentation {
        if case .unavailable(let message) = workspace.connection { return .recovery(message) }
        guard let scope, scope == workspace.sharedSearchScope else { return .loading }
        if let snapshot { return .content(snapshot) }
        if let error { return .retry(error) }
        return .loading
    }

    func reset() {
        generation += 1
        selectionScope = nil
        scope = nil
        snapshot = nil
        loading = false
        saving = false
        error = nil
        result = nil
        anchor = Date()
        queue = .week
        mode = .week
        lane = nil
        filtersExpanded = false
        savedFilters = []
        filters = PlannerFilters()
    }

    func selectMode(_ requested: PlannerMode) {
        mode = requested == .workload && mode == .workload ? .week : requested
    }

    func restore(_ item: PlannerSavedFilter, scope: SharedSearchScope) -> Bool {
        guard self.scope == scope, let snapshot, savedFilters.contains(item),
              item.filters.available(in: snapshot) else { return false }
        filters = item.filters
        return true
    }

    func refresh(scope: SharedSearchScope?, preservingResult: Bool = false) async {
        guard !saving else { return }
        // При проверке подключения сохраняем фильтры до подтверждения той же базы.
        if let scope, selectionScope != scope { reset() }
        self.scope = scope
        generation += 1
        let request = generation
        loading = scope != nil
        error = nil
        snapshot = nil
        selection.removeAll()
        if !preservingResult || scope == nil { result = nil }
        guard let scope else { return }
        selectionScope = scope
        defer { if request == generation { loading = false } }
        do {
            let fresh = try await client.plannerSnapshot()
            guard generation == request, !Task.isCancelled else { return }
            snapshot = fresh
        } catch {
            if generation == request && !Task.isCancelled { self.error = directoryMessage(error) }
        }
    }

    func moveWeek(_ offset: Int, calendar: Calendar) {
        guard let date = calendar.date(byAdding: .weekOfYear, value: offset, to: anchor) else { return }
        anchor = date
        queue = .week
    }

    func reportBusy() {
        result = PlannerResult(notice: "Orbit выполняет другой запрос. Повторите действие позже.")
    }

    func apply(_ change: PlannerChange, protecting draftID: UUID?) async -> PlannerResult? {
        guard !saving, !loading, change.scope == scope, let snapshot, !change.tasks.isEmpty else { return nil }
        let current = Dictionary(uniqueKeysWithValues: snapshot.tasks.map { ($0.id, $0.entry) })
        guard change.tasks.allSatisfy({ current[$0.id] == $0.entry }),
              Set(change.tasks.map(\.id)).count == change.tasks.count else {
            result = PlannerResult(notice: "Список изменился. Выберите поручения заново.")
            return nil
        }
        let request = generation
        saving = true
        defer { if request == generation { saving = false } }
        var result = PlannerResult()
        for (index, task) in change.tasks.enumerated() {
            guard request == generation, !Task.isCancelled else { return nil }
            if task.id == draftID {
                result.failures.append(.init(task, message: "Сначала сохраните черновик во «Входящих»."))
                continue
            }
            do {
                let updated: TraceEntry
                if let due = change.due {
                    updated = try await client.updateFocusDates(task.entry, patch: .init(due: .date(due), followUp: .unchanged))
                } else {
                    updated = try await client.markEntry(task.entry, completed: true)
                }
                guard updated.id == task.id, updated.revision > task.entry.revision, !updated.isPrivate,
                      updated.followUpAt == task.entry.followUpAt,
                      (change.due == nil ? updated.doneAt != nil : updated.doneAt == nil && focusDate(updated.dueAt) == change.due)
                else { throw CoreClientError.protocolViolation }
                result.changed += 1
            } catch {
                let code = (error as? CoreProblem)?.code
                if code != "VALIDATION" && code != "CONFLICT" && code != "NOT_FOUND" {
                    result.uncertain = true
                    result.failures.append(.init(task, message: "Исход неизвестен. Проверьте запись перед повтором."))
                    result.skipped = change.tasks.dropFirst(index + 1).map { .init($0, message: "Запрос не отправлен.") }
                    break
                }
                result.failures.append(.init(task, message: directoryMessage(error)))
            }
        }
        guard request == generation else { return nil }
        selection.removeAll()
        self.result = result
        return result
    }
}
