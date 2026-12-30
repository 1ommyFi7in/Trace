import Foundation

struct OneOnOneBrief: Sendable {
    let previous: TraceEntry?
    let mine: [TraceEntry]
    let theirs: [TraceEntry]
    let completed: [TraceEntry]
    let questions: [TraceEntry]
    let suggestions: [String]
    let results: [UUID: String]

    static func prepare(personID: UUID, now: Date, excluding: UUID? = nil,
                        entries: @Sendable (String?) async throws -> InboxPage,
                        history: @Sendable (UUID, String?) async throws -> CommitmentHistoryPage) async throws -> Self {
        var records: [UUID: TraceEntry] = [:]
        var cursor: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            let page = try await entries(cursor)
            for entry in page.items where records[entry.id].map({ $0.revision >= entry.revision }) != true {
                records[entry.id] = entry
            }
            cursor = page.nextCursor
            if let cursor, page.items.isEmpty || !seen.insert(cursor).inserted {
                throw CoreClientError.protocolViolation
            }
        } while cursor != nil
        try Task.checkCancellation()

        // Resolve parents after reading every page. An action can precede its meeting in entries.list.
        var meetings: [UUID: Date] = [:]
        var blocked = Set<UUID>()
        if let excluding { blocked.insert(excluding) }
        for item in records.values where item.kind == "meeting" {
            guard item.id != excluding, !item.isPrivate,
                  let date = focusDate(item.dueAt ?? item.createdAt), date <= now
            else { blocked.insert(item.id); continue }
            if item.participants == [personID],
               item.meetingType == "oneOnOne" || (item.meetingType == nil && item.projectId == nil) {
                meetings[item.id] = date
            }
        }
        let last = meetings.max { left, right in
            left.value == right.value ? left.key.uuidString < right.key.uuidString : left.value < right.value
        }

        var commitments: [Commitment] = []
        var questions: [(entry: TraceEntry, date: Date)] = []
        for item in records.values where item.kind != "meeting" {
            try Task.checkCancellation()
            guard !item.isPrivate, item.id != excluding, item.ownerId == nil || item.ownerId == personID,
                  item.parentId.map(blocked.contains) != true,
                  item.ownerId == personID || item.participants.contains(personID) ||
                    item.parentId.flatMap({ meetings[$0] }) != nil,
                  let created = focusDate(item.createdAt), created <= now else { continue }
            switch item.kind {
            case "action", "waiting":
                let commitment = try Commitment(item)
                if let done = commitment.completed, done > now || done <= (last?.value ?? .distantPast) { continue }
                commitments.append(commitment)
            case "inbox", "risk":
                if item.doneAt == nil && (item.kind == "risk" || item.body.contains("?") || item.body.contains("？")) {
                    questions.append((item, created))
                }
            default:
                continue
            }
        }
        commitments.sort(by: Commitment.ordered)
        questions.sort { left, right in
            left.date == right.date ? left.entry.id.uuidString < right.entry.id.uuidString : left.date > right.date
        }
        let open = commitments.filter { $0.completed == nil }
        let completed = commitments.filter { $0.completed != nil }.map(\.entry)
        var results: [UUID: String] = [:]
        for item in completed.prefix(10) {
            results[item.id] = try await latestResult(item, history: history)
        }
        try Task.checkCancellation()
        return Self(previous: last.flatMap { records[$0.key] },
                    mine: open.filter { $0.side == .mine }.map(\.entry),
                    theirs: open.filter { $0.side == .delegated }.map(\.entry),
                    completed: completed, questions: questions.map(\.entry),
                    suggestions: prompts(open: open, risk: questions.first { $0.entry.kind == "risk" }?.entry,
                                         completed: completed.first, now: now),
                    results: results)
    }

    private static func latestResult(_ item: TraceEntry,
                                     history: @Sendable (UUID, String?) async throws -> CommitmentHistoryPage) async throws -> String? {
        var cursor: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            let page = try await history(item.id, cursor)
            // A second completion without a note must never inherit the first result.
            if let event = page.items.first(where: { $0.revision <= item.revision && $0.event == "completed" }) {
                return event.result
            }
            cursor = page.nextCursor
            if let cursor, page.items.isEmpty || !seen.insert(cursor).inserted {
                throw CoreClientError.protocolViolation
            }
        } while cursor != nil
        return nil
    }

    private static func prompts(open: [Commitment], risk: TraceEntry?, completed: TraceEntry?, now: Date) -> [String] {
        var lines: [String] = []
        if let late = open.first(where: { ($0.due ?? .distantFuture) < now }) {
            lines.append("Срок прошёл. Что мешает завершить «\(snippet(late.entry.body))»?")
        }
        if let contact = open.first(where: { ($0.followUp ?? .distantFuture) <= now && ($0.due ?? .distantFuture) >= now }) {
            lines.append("Пора свериться по «\(snippet(contact.entry.body))». Что изменилось?")
        }
        if let unscheduled = open.first(where: { $0.due == nil && $0.followUp == nil }) {
            lines.append("Какой срок согласуем для «\(snippet(unscheduled.entry.body))»?")
        }
        if let risk { lines.append("Как снизить риск «\(snippet(risk.body))»?") }
        if lines.isEmpty {
            if let next = open.first {
                lines.append("Нужна ли помощь с «\(snippet(next.entry.body))»?")
            } else if let completed {
                lines.append("Что изменилось после «\(snippet(completed.body))»?")
            } else {
                lines.append("Какой приоритет сейчас важнее всего и где нужна помощь?")
            }
        }
        return lines
    }

    // Only the date of the last conversation enters the draft. Copying its body
    // would embed a growing chain of earlier agendas on each subsequent 1:1.
    func markdown(person: TracePerson, zone: TimeZone) -> String {
        var sections = ["# 1:1 · " + Self.snippet(person.name)]
        if let previous, let date = projectDisplayDate(previous.dueAt ?? previous.createdAt, zone: zone) {
            sections.append("Прошлая 1:1 — " + date)
        }
        func add(_ title: String, _ items: [TraceEntry]) {
            guard !items.isEmpty else { return }
            var lines = ["## " + title, ""]
            for item in items.prefix(4) {
                var details = [Self.snippet(item.body)]
                if let done = projectDisplayDate(item.doneAt, zone: zone) {
                    details.append(done)
                    if let result = results[item.id] { details.append(Self.snippet(result)) }
                } else {
                    if let due = projectDisplayDate(item.dueAt, zone: zone) { details.append("срок " + due) }
                    if let follow = projectDisplayDate(item.followUpAt, zone: zone) { details.append("свериться " + follow) }
                }
                lines.append("- " + details.joined(separator: " · "))
            }
            if items.count > 4 { lines.append("- Ещё \(items.count - 4)") }
            sections.append(lines.joined(separator: "\n"))
        }
        add("На мне", mine)
        add("На собеседнике", theirs)
        add("Выполнено", completed)
        add("Открытые вопросы", questions)
        sections.append("## Что обсудить\n\n" + suggestions.map { "- " + $0 }.joined(separator: "\n"))
        sections.append("## Итоги\n\n")
        return sections.joined(separator: "\n\n")
    }

    // Bound UTF-8 bytes as well as row counts, leaving space for the meeting notes.
    private static func snippet(_ source: String) -> String {
        let line = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var text = ""
        for character in line {
            if text.utf8.count + character.utf8.count > 180 { return text + "…" }
            text.append(character)
        }
        return text
    }
}

extension CoreClient {
    func oneOnOneBrief(personID: UUID, now: Date, excluding: UUID? = nil) async throws -> OneOnOneBrief {
        try await OneOnOneBrief.prepare(personID: personID, now: now, excluding: excluding,
                                        entries: { try await self.meetingHistoryPage(.init(personId: personID), cursor: $0) },
                                        history: { try await self.commitmentHistory(id: $0, cursor: $1) })
    }
}
