import Foundation

enum ManagerReportKind: String, CaseIterable, Identifiable, Sendable {
    case status, project, commitments, achievements, review, growth

    var id: Self { self }
    var needsPerson: Bool { self == .achievements || self == .review || self == .growth }
    var needsProject: Bool { self == .project }

    var title: String {
        switch self {
        case .status: "Статус"
        case .project: "Отчёт по проекту"
        case .commitments: "Исполнение договорённостей"
        case .achievements: "Достижения"
        case .review: "Performance Review"
        case .growth: "План развития"
        }
    }
}

struct ManagerReport: Equatable, Sendable {
    let markdown: String
    // Re-check the actual source revisions, even if an edit left the visible excerpt unchanged.
    private let revisions: [UUID: Int64]

    private static func bounds(_ period: QuarterPeriod) throws -> Range<Date> {
        let calendar = period.calendar
        guard TimeZone(identifier: period.timeZone) != nil else { throw CoreClientError.protocolViolation }
        if period.unit == .week {
            let monday = period.monday
            guard let end = calendar.date(byAdding: .day, value: 7, to: monday) else {
                throw CoreClientError.protocolViolation
            }
            return monday..<end
        }
        let count = period.unit == .quarter ? 3 : 1
        let month = period.unit == .quarter ? (period.quarter - 1) * 3 + 1 : period.month
        guard (1...9999).contains(period.year), (1...12).contains(month),
              let start = calendar.date(from: DateComponents(year: period.year, month: month, day: 1)),
              let end = calendar.date(byAdding: .month, value: count, to: start) else {
            throw CoreClientError.protocolViolation
        }
        return start..<end
    }

    static func generate(kind: ManagerReportKind, period: QuarterPeriod, now: Date, entries: [TraceEntry],
                         people: [TracePerson], projects: [TraceProject],
                         stats: @Sendable ([TraceEntry]) async throws -> [UUID: CommitmentStat]) async throws -> Self {
        let dates = try bounds(period)
        let zone = period.calendar.timeZone
        let names = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.pickerLabel(in: people)) })
        let titles = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.pickerLabel(in: projects)) })
        guard !kind.needsPerson || period.personId != nil, !kind.needsProject || period.projectId != nil,
              period.personId.map({ names[$0] != nil }) != false, period.projectId.map({ titles[$0] != nil }) != false
        else { throw CoreProblem(code: "VALIDATION", message: "Проверьте выбор человека и проекта.", retryable: false) }

        let shared = entries.filter { !$0.isPrivate && (period.projectId == nil || $0.projectId == period.projectId) }
        let sources = Dictionary(uniqueKeysWithValues: shared.map { ($0.id, $0) })
        var tasks: [Commitment] = []
        var decisions: [TraceEntry] = []
        var risks: [TraceEntry] = []
        for entry in shared {
            try Task.checkCancellation()
            guard let created = focusDate(entry.createdAt), created <= now, created < dates.upperBound else { continue }
            if FocusCompletedKind(rawValue: entry.kind) != nil {
                let task = try Commitment(entry)
                if let done = task.completed {
                    if kind != .growth, done <= now, dates.contains(done) { tasks.append(task) }
                } else if kind != .achievements, period.personId == nil || entry.ownerId == period.personId {
                    tasks.append(task)
                }
                continue
            }
            guard kind == .status || kind == .project else { continue }
            if let person = period.personId, entry.ownerId != person, !entry.participants.contains(person),
               entry.parentId.flatMap({ sources[$0] })?.participants.contains(person) != true { continue }
            if entry.kind == "decision", dates.contains(created) { decisions.append(entry) }
            if entry.kind == "risk", entry.doneAt == nil { risks.append(entry) }
        }
        tasks.sort(by: Commitment.ordered)
        let history = try await stats(tasks.map(\.entry))
        try Task.checkCancellation()
        // An empty snapshot means there was no owner or deadline when the task was closed.
        // Only records with no completion event fall back to their current fields.
        func assignment(_ entry: TraceEntry) -> CommitmentStat.Completion {
            history[entry.id]?.completion ?? .init(ownerId: entry.ownerId, dueAt: entry.dueAt)
        }
        let done = tasks.filter {
            $0.completed != nil && (period.personId == nil || assignment($0.entry).ownerId == period.personId)
        }
        let open = tasks.filter { $0.completed == nil }

        let date = Date.VerbatimFormatStyle(format: "\(day: .twoDigits).\(month: .twoDigits).\(year: .defaultDigits)",
                                            locale: Locale(identifier: "ru_RU"), timeZone: zone, calendar: period.calendar)
        let last = dates.upperBound.addingTimeInterval(-1)
        var header = ["# " + kind.title + " · " + period.unit.rawValue,
                      dates.lowerBound.formatted(date) + " — " + last.formatted(date) + " · " + period.timeZone]
        if let id = period.projectId, let title = titles[id] { header.append("Проект — " + line(title)) }
        if let id = period.personId, let name = names[id] { header.append("Человек — " + line(name)) }
        if kind == .project, let project = projects.first(where: { $0.id == period.projectId }) {
            if let target = project.targetDate { header.append("Целевая дата — " + target) }
            if let lead = project.leadId.flatMap({ names[$0] }) { header.append("Руководитель — " + line(lead)) }
        }

        var revisions: [UUID: Int64] = [:]
        func evidence(_ item: TraceEntry) -> String {
            revisions[item.id] = item.revision
            var details = [line(item.body)]
            if period.projectId == nil, let label = item.projectId.flatMap({ titles[$0] }) {
                details.append(line(label))
            }
            if let parent = item.parentId.flatMap({ sources[$0] }),
               let created = focusDate(parent.createdAt), created <= now {
                revisions[parent.id] = parent.revision
                let subject = String(parent.body.split(whereSeparator: \.isNewline).first ?? "")
                details.append("Источник — «" + line(subject) + "»")
            }
            return details.joined(separator: " · ")
        }
        func taskLine(_ task: Commitment) -> String {
            let entry = task.entry
            var parts = [evidence(entry)]
            if period.personId == nil {
                parts.append(assignment(entry).ownerId.map { line(names[$0] ?? "Исполнитель не найден") } ?? "На мне")
            }
            if let stamp = projectDisplayDate(entry.doneAt, zone: zone) { parts.append("выполнено " + stamp) }
            if let due = projectDisplayDate(assignment(entry).dueAt, zone: zone) {
                parts.append("срок " + due)
            } else if entry.doneAt == nil {
                parts.append("без срока")
            }
            if task.completed == nil, let next = projectDisplayDate(entry.followUpAt, zone: zone) {
                parts.append("свериться " + next)
            }
            if let stat = history[entry.id] {
                if stat.postponements > 0 { parts.append("переносов за всё время — \(stat.postponements)") }
                if task.completed != nil, let result = stat.result { parts.append("итог — " + line(result)) }
            }
            return parts.joined(separator: " · ")
        }
        func section(_ title: String, _ items: [String]) -> String {
            let text = items.isEmpty ? "Нет записей по выбранным условиям." : items.map { "- " + $0 }.joined(separator: "\n")
            return "## " + title + "\n\n" + text
        }
        func dated(_ items: [TraceEntry]) -> [String] {
            items.sorted { left, right in
                if left.createdAt == right.createdAt { return left.id.uuidString < right.id.uuidString }
                return left.createdAt > right.createdAt
            }.map { (projectDisplayDate($0.createdAt, zone: zone) ?? "") + " · " + evidence($0) }
        }

        var parts = [header.joined(separator: "\n\n")]
        let asOf = "на " + now.formatted(date)
        switch kind {
        case .status, .project:
            parts.append(section("Результаты за период", done.map(taskLine)))
            parts.append(section("Планы · открыто " + asOf, open.map(taskLine)))
            parts.append(section("Решения за период", dated(decisions)))
            parts.append(section("Риски · открыто " + asOf, dated(risks)))
        case .commitments:
            let late = done.filter { ($0.completed ?? .distantPast) > (focusDate(assignment($0.entry).dueAt) ?? .distantFuture) }.count
            let undated = done.filter { assignment($0.entry).dueAt == nil }.count
            let overdue = open.filter { ($0.due ?? .distantFuture) < now }.count
            parts.append("Выполнено за период — \(done.count). По сохранённым срокам вовремя — \(done.count - late - undated), "
                         + "позже — \(late), без срока — \(undated).")
            parts.append("Открыто \(asOf) — \(open.count), из них просрочено — \(overdue).")
            parts.append(section("Выполнено", done.map(taskLine)))
            parts.append(section("Открытые договорённости", open.map(taskLine)))
        case .achievements:
            parts.append(section("Выполнено за период", done.map(taskLine)))
        case .review:
            parts.append(section("Факты за период", done.map(taskLine)))
            parts.append(section("Открытые договорённости " + asOf, open.map(taskLine)))
            parts.append(section("Вопросы к разговору", [
                "Как изменился результат работы и чем это можно подтвердить?",
                "Где нужна поддержка? Что стоит попробовать дальше?"
            ]))
        case .growth:
            parts.append(section("Открытые задачи " + asOf, open.map(taskLine)))
            if !open.isEmpty {
                parts.append(section("Предложения для обсуждения", open.prefix(3).map {
                    "Какой навык можно отработать на задаче «\(line($0.entry.body))»? Как проверить прогресс?"
                }))
            }
            parts.append(section("Заполнить вместе", [
                "Навык и цель — ___", "Практический шаг — ___", "Критерий результата — ___",
                "Поддержка — ___", "Дата следующей проверки — ___"
            ]))
        }
        return Self(markdown: parts.joined(separator: "\n\n") + "\n", revisions: revisions)
    }

    private static func line(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

extension CoreClient {
    func managerReport(kind: ManagerReportKind, period: QuarterPeriod, now: Date) async throws -> ManagerReport {
        let projects: [TraceProject] = try await quarterDirectory("projects.list")
        let people: [TracePerson] = try await quarterDirectory("people.list")
        // A task can be reassigned after completion. Apply the person filter after loading snapshots.
        let filters = EntryFilters(projectId: period.projectId)
        var cursor: String?
        var seen = Set<String>()
        var records: [UUID: TraceEntry] = [:]
        repeat {
            try Task.checkCancellation()
            let page = try await meetingHistoryPage(filters, cursor: cursor)
            for entry in page.items where !entry.isPrivate {
                if records[entry.id].map({ $0.revision >= entry.revision }) != true { records[entry.id] = entry }
            }
            cursor = page.nextCursor
            if let cursor, page.items.isEmpty || !seen.insert(cursor).inserted {
                throw CoreClientError.protocolViolation
            }
        } while cursor != nil
        return try await ManagerReport.generate(kind: kind, period: period, now: now, entries: Array(records.values),
                                                people: people, projects: projects, stats: { try await self.commitmentStats(for: $0) })
    }
}
