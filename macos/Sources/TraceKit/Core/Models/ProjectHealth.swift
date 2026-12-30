import Foundation

struct ProjectHealth: Identifiable, Sendable {
    struct Signal: Identifiable, Sendable {
        let kind: String
        let title: String
        let detail: String
        let source: TraceEntry
        var id: String { kind + "." + source.id.uuidString }
    }

    let id: UUID
    let title: String
    let level: String
    let forecast: String
    let signals: [Signal]
    let openCount: Int

    private static let levels = ["Критично", "Внимание", "Спокойно", "Нет данных"]
    private static let priority = ["overdue", "blocker", "postponed", "load", "dependency", "stale", "decision"]

    static func calculate(projects: [TraceProject], people: [TracePerson], entries: [TraceEntry],
                          stats: [UUID: CommitmentStat], now: Date, zone: TimeZone) throws -> [Self] {
        let active = projects.filter { $0.archivedAt == nil }
        let projectNames = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0.pickerLabel(in: active)) })
        let byKey = Dictionary(grouping: active, by: { $0.jiraKey?.uppercased() ?? "" })
        let keys = byKey.compactMapValues { $0.count == 1 ? $0.first?.id : nil }
        let owners = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.name) })
        let shared = entries.filter { !$0.isPrivate && $0.projectId.flatMap { projectNames[$0] } != nil }
        let grouped = Dictionary(grouping: shared, by: \.projectId)
        let parentProjects = Dictionary(uniqueKeysWithValues: shared.map { ($0.id, $0.projectId) }).compactMapValues { $0 }
        let withNextStep = Set(shared.filter { FocusCompletedKind(rawValue: $0.kind) != nil }.compactMap(\.parentId))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let day = Date.VerbatimFormatStyle(format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)",
                                           locale: Locale(identifier: "en_US_POSIX"), timeZone: zone, calendar: calendar)
        let today = now.formatted(day)
        var output: [Self] = []
        for project in active {
            try Task.checkCancellation()
            let rows = grouped[project.id] ?? []
            var signals: [Signal] = []
            var tasks: [Commitment] = []
            for entry in rows where entry.doneAt == nil {
                func add(_ kind: String, _ title: String, _ detail: String) {
                    signals.append(Signal(kind: kind, title: title, detail: detail, source: entry))
                }
                let task = FocusCompletedKind(rawValue: entry.kind) != nil
                if task {
                    let item = try Commitment(entry)
                    tasks.append(item)
                    if let due = item.due, due < now, let date = projectDisplayDate(entry.dueAt, zone: zone) {
                        add("overdue", "Срок прошёл", "Поручение открыто. Срок был \(date).")
                    }
                    if let count = stats[entry.id]?.postponements, count >= 2 {
                        add("postponed", "Повторные переносы", "Переносов на более поздний срок — \(count).")
                    }
                    if let updated = focusDate(entry.updatedAt),
                       let days = calendar.dateComponents([.day], from: updated, to: now).day, days >= 7 {
                        add("stale", "Без движения", "Дней без изменений — \(days).")
                    }
                }
                if entry.kind == "decision", !withNextStep.contains(entry.id) {
                    add("decision", "Уточнить следующий шаг", "У решения нет прямой связи с действием или ожиданием.")
                }
                guard task || entry.kind == "risk" || entry.kind == "decision" else { continue }
                if entry.kind == "risk" {
                    add("blocker", "Открытый риск", "Проверьте, как этот риск влияет на срок проекта.")
                } else if hasBlocker(entry.body) {
                    add("blocker", "Возможная блокировка", "В тексте указано препятствие. Проверьте, актуально ли оно.")
                }
                var related = references(entry.body, keys: keys)
                if let parent = entry.parentId, let other = parentProjects[parent] {
                    related.insert(other)
                }
                related.remove(project.id)
                let names = related.compactMap { projectNames[$0] }.sorted()
                if !names.isEmpty {
                    add("dependency", "Связь с другим проектом", "Проверьте зависимость от «" + names.joined(separator: "», «") + "».")
                }
            }
            for (owner, group) in Dictionary(grouping: tasks, by: { $0.entry.ownerId }) where group.count >= 5 {
                guard let first = group.min(by: Commitment.ordered) else { continue }
                let label = owner.map { owners[$0] ?? "Исполнитель · " + $0.uuidString.suffix(8) } ?? "На мне"
                signals.append(Signal(kind: "load", title: "Нагрузка на одного человека",
                                      detail: "\(label) · открытых поручений в проекте — \(group.count).",
                                      source: first.entry))
            }
            signals.sort {
                let left = priority.firstIndex(of: $0.kind) ?? priority.count
                let right = priority.firstIndex(of: $1.kind) ?? priority.count
                return left == right ? $0.id < $1.id : left < right
            }
            let target = project.targetDate
            let afterTarget = target.map { date in tasks.filter { ($0.due?.formatted(day) ?? "") > date }.count } ?? 0
            let expired = !tasks.isEmpty && target.map { $0 < today } == true
            let critical = signals.contains { $0.kind == "overdue" || $0.kind == "blocker" }
            let attention = !signals.isEmpty || (!tasks.isEmpty && target == today)
            let rank: Int
            if rows.isEmpty { rank = 3 }
            else if expired || afterTarget > 0 || critical { rank = 0 }
            else { rank = attention ? 1 : 2 }
            let forecast = forecast(target: target, today: today, count: tasks.count,
                                    undated: tasks.filter { $0.due == nil }.count, later: afterTarget,
                                    first: signals.first, empty: rows.isEmpty)
            output.append(Self(id: project.id, title: projectNames[project.id] ?? project.title, level: levels[rank],
                               forecast: forecast, signals: signals, openCount: tasks.count))
        }
        return output.sorted {
            let left = levels.firstIndex(of: $0.level) ?? levels.count
            let right = levels.firstIndex(of: $1.level) ?? levels.count
            if left != right { return left < right }
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    private static func forecast(target: String?, today: String, count: Int, undated: Int, later: Int,
                                 first: Signal?, empty: Bool) -> String {
        if empty { return "Для оценки нужны общие записи проекта." }
        guard let target else { return "Дата проекта не задана. Оценить срок пока нельзя." }
        let date = target.split(separator: "-").reversed().joined(separator: ".")
        if count > 0 && target < today { return "Дата проекта \(date) прошла. Открытых поручений — \(count)." }
        if later > 0 { return "Поручений со сроком позже \(date) — \(later). Пересмотрите план." }
        if let first { return "Целевая дата — \(date). \(first.detail)" }
        if count == 0 { return "Целевая дата — \(date). Открытых поручений нет." }
        if target == today { return "Срок проекта сегодня. Открытых поручений — \(count)." }
        if undated > 0 { return "К \(date) нужно уточнить сроки. Поручений без даты — \(undated)." }
        return "Все известные сроки поручений укладываются в план до \(date)."
    }

    private static func hasBlocker(_ text: String) -> Bool {
        let pattern = #/\b(не\s+)?(?:блокер\s*[:—]|заблокирован[оаы]?\b)/#
        return text.lowercased().matches(of: pattern).contains { $0.1 == nil }
    }

    private static func references(_ text: String, keys: [String: UUID]) -> Set<UUID> {
        let pattern = #/\b(не\s+)?(?:зависит|зависят|зависим)\s+от\s+(?:проекта\s+)?([a-z][a-z0-9_]*)(?:-[0-9]+)?\b/#
        return Set(text.lowercased().matches(of: pattern).compactMap { $0.1 == nil ? keys[$0.2.uppercased()] : nil })
    }
}

extension CoreClient {
    func projectHealth(now: Date, zone: TimeZone) async throws -> [ProjectHealth] {
        let projects: [TraceProject] = try await quarterDirectory("projects.list")
        let visible = Set(projects.filter { $0.archivedAt == nil }.map(\.id))
        let people: [TracePerson] = try await quarterDirectory("people.list")
        var cursor: String?
        var cursors = Set<String>()
        var records: [UUID: TraceEntry] = [:]
        repeat {
            try Task.checkCancellation()
            let page = try await meetingHistoryPage(.init(), cursor: cursor)
            for entry in page.items where !entry.isPrivate && entry.projectId.map(visible.contains) == true {
                if records[entry.id].map({ $0.revision >= entry.revision }) != true { records[entry.id] = entry }
            }
            cursor = page.nextCursor
            if let cursor, page.items.isEmpty || !cursors.insert(cursor).inserted {
                throw CoreClientError.protocolViolation
            }
        } while cursor != nil
        let entries = Array(records.values)
        let stats = try await commitmentStats(for: entries.filter { $0.doneAt == nil && FocusCompletedKind(rawValue: $0.kind) != nil })
        try Task.checkCancellation()
        return try ProjectHealth.calculate(projects: projects, people: people, entries: entries,
                                           stats: stats, now: now, zone: zone)
    }
}
