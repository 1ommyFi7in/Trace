import SwiftUI

struct OneOnOnePreparation: Equatable {
    let person: TracePerson
    let scope: SharedSearchScope
}

struct OneOnOnePreparationView: View {
    @Environment(\.traceControlInk) private var controlInk
    let workspace: WorkspaceModel
    let preparation: OneOnOnePreparation
    let openEntry: (TraceEntry) -> Void
    let back: () -> Void
    let start: (TracePerson, String) -> Void
    @State private var content: Content?
    @State private var error: String?
    @State private var retry = 0

    private struct Request: Equatable {
        let preparation: OneOnOnePreparation
        let revision: Int
        let available: Bool
        let retry: Int
    }

    private struct Content {
        let request: Request
        let person: TracePerson
        let brief: OneOnOneBrief
    }

    private var request: Request {
        Request(preparation: preparation, revision: workspace.entryChange,
                available: workspace.sharedSearchScope == preparation.scope && workspace.meetings.preparation == preparation
                    && !workspace.importBusy && !workspace.transfer.busy && !workspace.meetings.isPrivate,
                retry: retry)
    }

    private var zone: TimeZone { workspace.focus.calendarZone }

    var body: some View {
        let current = request
        ScrollView {
            VStack(alignment: .leading, spacing: TraceSpacing.panel) {
                HStack(spacing: TraceSpacing.inline) {
                    Button("К встречам", systemImage: "chevron.left", action: back)
                        .traceAction()
                        .smokeRenderedLabel("brief-back")
                    Spacer(minLength: 0)
                    if let content, content.request == current {
                        Button("Обновить", systemImage: "arrow.clockwise") { retry += 1 }
                            .labelStyle(.iconOnly)
                            .traceAction()
                            .help("Обновить повестку")
                            .keyboardShortcut("r")
                        Button("Провести 1:1", systemImage: "square.and.pencil") {
                            guard content.request == request else { return }
                            start(content.person, content.brief.markdown(person: content.person, zone: zone))
                        }
                        .traceAction(primary: true)
                        .help("Открыть редактируемую повестку встречи")
                        .smokeRenderedLabel("brief-start")
                    }
                }
                if !current.available {
                    TraceNotice(message: "Хранилище временно недоступно.")
                } else if let content, current == content.request {
                    TracePageHeader(title: content.person.name, subtitle: content.person.subtitle,
                                    eyebrow: "Подготовка к 1:1")
                    agenda(content.brief)
                } else if let error {
                    TraceNotice(message: error)
                    Button("Повторить") { retry += 1 }.traceAction()
                } else {
                    TraceSkeleton(label: "Собираем общие записи").tracePanel()
                }
            }
            .frame(maxWidth: TraceSpacing.readingWidth, alignment: .leading)
            .padding(TraceSpacing.section)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .onExitCommand(perform: back)
        .task(id: current) { await load(current) }
    }

    @ViewBuilder private func agenda(_ brief: OneOnOneBrief) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Label("Что обсудить", systemImage: "bubble.left.and.bubble.right")
                .font(.headline)
                .foregroundStyle(controlInk)
                .accessibilityAddTraits(.isHeader)
            ForEach(brief.suggestions.indices, id: \.self) { index in
                Text(brief.suggestions[index])
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .tracePanel()
        .smokeRenderedLabel("brief-suggestions")

        if let previous = brief.previous {
            section("Прошлая 1:1", symbol: "person.2", rows: [previous])
        } else {
            Text("Предыдущих общих встреч 1:1 пока нет.")
                .foregroundStyle(TraceTheme.muted)
        }
        section("На мне", symbol: "person", rows: brief.mine)
        section("На собеседнике", symbol: "person.badge.clock", rows: brief.theirs)
        section("Выполнено", symbol: "checkmark.circle", rows: brief.completed, results: brief.results)
        section("Открытые вопросы", symbol: "questionmark.bubble", rows: brief.questions)
    }

    @ViewBuilder private func section(_ title: String, symbol: String, rows: [TraceEntry],
                                      results: [UUID: String] = [:]) -> some View {
        if !rows.isEmpty {
            OneOnOneSources(title: title, symbol: symbol, rows: rows, results: results, zone: zone) { entry in
                guard request.available, content?.request == request, !entry.isPrivate else { return }
                openEntry(entry)
            }
        }
    }

    private func load(_ current: Request) async {
        content = nil
        error = nil
        guard current.available else { return }
        do {
            // Validate the active person again after returning from a source or a directory edit.
            let item = try await workspace.client.directoryItem(.people, id: current.preparation.person.id)
            guard !Task.isCancelled, current == request else { return }
            guard case .person(let person) = item, person.id == preparation.person.id else {
                throw CoreClientError.protocolViolation
            }
            guard person.archivedAt == nil else {
                error = "Карточка в архиве. Подготовка доступна только для активных людей."
                return
            }
            let brief = try await workspace.client.oneOnOneBrief(personID: person.id, now: Date())
            guard !Task.isCancelled, current == request else { return }
            content = Content(request: current, person: person, brief: brief)
        } catch {
            guard !Task.isCancelled, current == request else { return }
            self.error = directoryMessage(error)
        }
    }
}

private struct OneOnOneSources: View {
    @Environment(\.traceControlInk) private var controlInk
    let title: String
    let symbol: String
    let rows: [TraceEntry]
    let results: [UUID: String]
    let zone: TimeZone
    let open: (TraceEntry) -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack(spacing: TraceSpacing.inline) {
                Label(title, systemImage: symbol).font(.headline).accessibilityAddTraits(.isHeader)
                if rows.count > 1 {
                    Text(rows.count, format: .number).font(.callout).foregroundStyle(TraceTheme.muted)
                }
            }
            ForEach(rows.prefix(expanded ? rows.count : 4)) { entry in
                Button { open(entry) } label: {
                    HStack(spacing: TraceSpacing.related) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(TraceMarkdown.summary(entry.body))
                                .lineLimit(entry.kind == "meeting" ? 3 : 2)
                            if let result = results[entry.id] {
                                Text(TraceMarkdown.summary(result))
                                    .foregroundStyle(TraceTheme.ocean)
                                    .lineLimit(3)
                                    .smokeRenderedLabel("brief-result:" + entry.id.uuidString)
                            }
                            if let details = metadata(entry) {
                                Text(details).font(.caption).foregroundStyle(TraceTheme.muted)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.up.right").font(.callout).foregroundStyle(TraceTheme.muted)
                            .accessibilityHidden(true)
                    }
                    .padding(TraceSpacing.inline)
                    .contentShape(Rectangle())
                }
                .buttonStyle(OverviewHoverStyle(tint: controlInk))
                .accessibilityHint("Открыть исходную запись")
                .smokeRenderedLabel("brief-source:" + entry.id.uuidString)
            }
            if rows.count > 4 {
                Button(expanded ? "Свернуть" : "Ещё \(rows.count - 4)") { expanded.toggle() }
                    .traceAction()
            }
        }
        .tracePanel()
    }

    private func metadata(_ entry: TraceEntry) -> String? {
        if entry.kind == "meeting" { return projectDisplayDate(entry.dueAt ?? entry.createdAt, zone: zone) }
        if let date = projectDisplayDate(entry.doneAt, zone: zone) { return "Выполнено · " + date }
        if entry.kind == "risk" { return "Риск" }
        if entry.kind == "inbox" { return "Входящие" }
        let due = projectDisplayDate(entry.dueAt, zone: zone).map { "Срок " + $0 } ?? "Без срока"
        let follow = projectDisplayDate(entry.followUpAt, zone: zone).map { "Контакт " + $0 }
        return [due, follow].compactMap { $0 }.joined(separator: " · ")
    }
}
