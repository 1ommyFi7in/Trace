import SwiftUI

struct ProjectHealthView: View {
    @Environment(\.traceControlInk) private var controlInk
    let workspace: WorkspaceModel
    let session: ProjectPortfolioSession
    let back: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reports: [ProjectHealth]?
    @State private var error: String?
    @State private var attempt = 0
    @State private var selectedID: UUID?
    @State private var level = ""
    @State private var query = ""
    @State private var pending: TraceEntry?
    @FocusState private var searchFocused: Bool

    private struct Request: Equatable {
        let available: Bool
        let revision: Int
        let zone: TimeZone
        let attempt: Int
    }

    private var request: Request {
        Request(available: session.isCurrent(workspace.sharedSearchScope) && !workspace.importBusy && !workspace.transfer.busy,
                revision: workspace.entryChange, zone: workspace.focus.calendarZone, attempt: attempt)
    }

    var body: some View {
        let current = request
        GeometryReader { geometry in
            let split = geometry.size.width >= 700
            let detailOnly = !split && selectedID != nil && reports != nil
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                header(detailOnly: detailOnly)
                if !current.available {
                    TraceNotice(message: "Хранилище временно недоступно.")
                } else if let reports {
                    dashboard(reports, split: split, detailOnly: detailOnly)
                } else if let error {
                    TraceNotice(message: error)
                    Button("Повторить") { attempt += 1 }.traceAction()
                } else {
                    TraceSkeleton(label: "Проверяем сроки и связи проектов")
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .task(id: current) { await load(current) }
        .confirmationDialog("Открыть источник без сохранения правок во Входящих?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { entry in
            Button("Отбросить правки", role: .destructive) { open(entry, discardDraft: true) }
            Button("Остаться", role: .cancel) {}
        }
    }

    private func header(detailOnly: Bool) -> some View {
        HStack(spacing: TraceSpacing.related) {
            Button(detailOnly ? "Все проекты" : "Портфель", systemImage: "chevron.left") {
                if detailOnly { selectedID = nil } else { back() }
            }
            .traceAction()
            .keyboardShortcut(.cancelAction)
            .smokeRenderedLabel("health-back")
            Text("Здоровье проектов")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button("Обновить", systemImage: "arrow.clockwise") { attempt += 1 }
                .labelStyle(.iconOnly)
                .traceAction()
                .help("Пересчитать состояние проектов")
                .disabled(!request.available || (reports == nil && error == nil))
                .keyboardShortcut("r")
            Button("Закрыть") { dismiss() }
                .smokeRenderedLabel("health-close")
        }
    }

    @ViewBuilder private func dashboard(_ reports: [ProjectHealth], split: Bool, detailOnly: Bool) -> some View {
        let matching = reports.filter { LocalListFilter.includes(query, values: [$0.title]) }
        let visible = matching.filter { level.isEmpty || $0.level == level }
        let selected = visible.first { $0.id == selectedID } ?? (split ? visible.first : nil)
        if !detailOnly {
            filters(reports)
        }
        HStack(alignment: .top, spacing: TraceSpacing.related) {
            if !detailOnly || selected == nil {
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    if !reports.isEmpty {
                        TraceListSearch(query: $query, label: "Название проекта", identifier: "health-search",
                                        focus: $searchFocused)
                            .onChange(of: query) { selectedID = nil }
                    }
                    if visible.isEmpty {
                        ContentUnavailableView {
                            Label(reports.isEmpty ? "Нет активных проектов" : "Проекты не найдены", systemImage: "folder")
                        } actions: {
                            if !reports.isEmpty {
                                Button("Сбросить фильтры") {
                                    level = ""
                                    query = ""
                                }
                            }
                        }
                    } else {
                        projectList(visible, selected: selected?.id)
                    }
                }
                .frame(maxWidth: split && selected != nil ? 265 : .infinity)
            }
            if let selected {
                detail(selected).id(selected.id)
            }
        }
    }

    private func filters(_ reports: [ProjectHealth]) -> some View {
        let counts = Dictionary(grouping: reports, by: \.level).mapValues(\.count)
        let levels = [""] + ["Критично", "Внимание", "Спокойно", "Нет данных"].filter { counts[$0] != nil }
        let title: (String) -> String = { name in
            name.isEmpty ? "Все · \(reports.count)" : "\(name) · \(counts[name, default: 0])"
        }
        let picker = Picker("Состояние", selection: $level) {
            ForEach(levels, id: \.self) { name in Text(title(name)).tag(name) }
        }
        .labelsHidden()
        return ViewThatFits(in: .horizontal) {
            TraceSegments("Состояние", selection: $level, values: levels, title: title).fixedSize()
            picker.pickerStyle(.menu)
        }
        .onChange(of: level) { selectedID = nil }
    }

    private func projectList(_ visible: [ProjectHealth], selected: UUID?) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(visible) { project in
                    let active = selected == project.id
                    Button {
                        searchFocused = false
                        selectedID = project.id
                    } label: {
                        HStack(spacing: TraceSpacing.inline) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(project.title).font(.body.weight(.semibold)).lineLimit(2)
                                HStack(spacing: TraceSpacing.inline) {
                                    HealthLevel(name: project.level)
                                    Text("Открыто \(project.openCount)")
                                        .font(.caption).foregroundStyle(TraceTheme.muted)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right").font(.caption)
                                .foregroundStyle(TraceTheme.muted).accessibilityHidden(true)
                        }
                        .padding(TraceSpacing.related)
                        .traceSelection(selected: active)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(OverviewHoverStyle(tint: controlInk))
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .accessibilityHint("Показать причины оценки")
                    .smokeRenderedLabel("health-project:" + project.id.uuidString)
                }
            }
            .padding(4)
        }
        .traceSurface()
    }

    private func detail(_ project: ProjectHealth) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    HStack(alignment: .top, spacing: TraceSpacing.inline) {
                        Text(project.title)
                            .font(.title3.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Открыть проект", systemImage: "arrow.up.right.square") {
                            guard request.available else { return }
                            dismiss()
                            Task { await workspace.openLinkedProject(project.id, scope: session.scope) }
                        }
                        .traceAction()
                        .labelStyle(.iconOnly)
                        .help("Открыть карточку проекта")
                        .smokeRenderedLabel("health-open-project:" + project.id.uuidString)
                    }
                    HealthLevel(name: project.level)
                    Text(project.forecast)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .tracePanel()
                if !project.signals.isEmpty {
                    Text("Причины · \(project.signals.count)")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    signalList(project.signals)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func signalList(_ signals: [ProjectHealth.Signal]) -> some View {
        let rows = ForEach(signals) { signal in
            HealthSignalRow(signal: signal) { open(signal.source) }
        }
        if signals.count > 30 {
            LazyVStack(alignment: .leading, spacing: TraceSpacing.inline) { rows }
        } else {
            VStack(alignment: .leading, spacing: TraceSpacing.inline) { rows }
        }
    }

    private func open(_ entry: TraceEntry, discardDraft: Bool = false) {
        guard request.available, !entry.isPrivate else { return }
        if !discardDraft, workspace.inbox.hasChanges, workspace.inbox.selection != entry.id {
            pending = entry
            return
        }
        dismiss()
        Task {
            await workspace.openLinkedEntry(EntryDestination(entry), scope: session.scope, discardDraft: discardDraft)
        }
    }

    private func load(_ current: Request) async {
        reports = nil
        pending = nil
        error = nil
        guard current.available else { return }
        do {
            let data = try await workspace.client.projectHealth(now: Date(), zone: current.zone)
            guard !Task.isCancelled, current == request else { return }
            for project in data {
                guard project.signals.allSatisfy({ !$0.source.isPrivate && $0.source.projectId == project.id })
                else { throw CoreClientError.protocolViolation }
            }
            if !data.contains(where: { $0.level == level }) { level = "" }
            if !data.contains(where: { $0.id == selectedID && (level.isEmpty || $0.level == level) }) { selectedID = nil }
            reports = data
        } catch {
            if !Task.isCancelled, current == request { self.error = directoryMessage(error) }
        }
    }
}

private struct HealthLevel: View {
    let name: String

    private var style: (symbol: String, tint: Color) {
        switch name {
        case "Критично": ("exclamationmark.octagon.fill", TraceTheme.danger)
        case "Внимание": ("exclamationmark.triangle.fill", TraceTheme.warning)
        case "Спокойно": ("checkmark.circle.fill", TraceTheme.ocean)
        default: ("minus.circle", TraceTheme.muted)
        }
    }

    var body: some View {
        Label(name, systemImage: style.symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(style.tint)
    }
}

private struct HealthSignalRow: View {
    @Environment(\.traceControlInk) private var controlInk
    let signal: ProjectHealth.Signal
    let open: () -> Void

    private var style: (symbol: String, tint: Color) {
        switch signal.kind {
        case "overdue": ("clock.badge.exclamationmark", TraceTheme.danger)
        case "blocker": ("hand.raised.fill", TraceTheme.danger)
        case "postponed": ("arrow.clockwise", TraceTheme.warning)
        case "load": ("person.2", TraceTheme.warning)
        case "dependency": ("link", controlInk)
        case "stale": ("pause.circle", TraceTheme.warning)
        case "decision": ("checkmark.seal", controlInk)
        default: ("flag", TraceTheme.warning)
        }
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: TraceSpacing.related) {
                TraceGlyph(symbol: style.symbol, tint: style.tint)
                VStack(alignment: .leading, spacing: 5) {
                    Text(signal.title).font(.body.weight(.semibold))
                    Text(signal.detail).font(.callout).foregroundStyle(TraceTheme.muted)
                    Label {
                        Text(TraceMarkdown.plainTitle(signal.source.body, limit: 150) ?? "Открыть источник")
                            .lineLimit(2)
                    } icon: {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .font(.callout.weight(.medium))
                    .foregroundStyle(controlInk)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(TraceSpacing.related)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: controlInk))
        .traceSurface()
        .accessibilityHint("Открыть исходную запись")
        .smokeRenderedLabel("health-\(signal.kind):" + signal.source.id.uuidString)
    }
}
