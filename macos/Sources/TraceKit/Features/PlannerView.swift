import SwiftUI

struct PlannerView: View {
    let workspace: WorkspaceModel
    let openEntry: (EntryDestination) -> Void
    @State private var now = Date()
    @State private var change: PlannerChange?
    @State private var filterRequest: FilterRequest?
    @FocusState private var searchFocused: Bool
    private var model: PlannerModel { workspace.planner }
    private var zone: TimeZone { workspace.focus.calendarZone }

    private struct FilterRequest: Identifiable {
        let id = UUID()
        let scope: SharedSearchScope
        let draft: PlannerFilters?
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width - 2 * TraceSpacing.compact
            ScrollView {
                VStack(alignment: .leading, spacing: TraceSpacing.related) {
                    switch model.presentation(in: workspace) {
                    case .content(let snapshot):
                        if let result = model.result { outcome(result) }
                        content(snapshot, width: width)
                    case .recovery(let message):
                        WorkspaceConnectionRecovery(model: workspace, message: message, dataID: "planner-open-data")
                            .tracePanel()
                    case .retry(let error):
                        if let result = model.result { outcome(result) }
                        TraceNotice(message: error)
                        Button("Повторить", action: refresh).traceAction().smokeRenderedLabel("planner-retry")
                    case .loading:
                        ProgressView("Загружаем поручения…")
                    }
                }
                .tracePage(padding: TraceSpacing.compact)
            }
        }
        .disabled(model.saving || workspace.switchingDatabase || workspace.importBusy)
        .traceSectionBackground()
        .environment(\.timeZone, zone)
        .smokeRenderedLabel("planner")
        .task(id: workspace.sharedSearchScope) { await model.refresh(scope: workspace.sharedSearchScope) }
        .task {
            while !Task.isCancelled {
                now = Date()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .onChange(of: zone) { model.queue = .week }
        .onChange(of: workspace.sharedSearchScope) {
            change = nil
            filterRequest = nil
        }
        .sheet(item: $filterRequest) { request in
            PlannerFilterSheet(workspace: workspace, scope: request.scope, draft: request.draft)
        }
        .sheet(item: $change) { change in
            PlannerConfirmation(change: change, zone: zone, submit: workspace.applyPlannerChange)
        }
    }

    private func refresh() {
        Task { await model.refresh(scope: workspace.sharedSearchScope) }
    }

    @ViewBuilder
    private func content(_ snapshot: PlannerSnapshot, width: CGFloat) -> some View {
        @Bindable var model = model
        if model.showBoard {
            let board = PlannerBoard(snapshot: snapshot, filters: model.filters, now: now, zone: zone)
            HStack {
                Button("Неделя", systemImage: "calendar") { model.showBoard = false }
                    .traceAction().smokeRenderedLabel("planner-board-week")
                Text("Открыто · \(board.total)").font(.headline.monospacedDigit())
                    .accessibilityAddTraits(.isHeader)
                    .smokeRenderedLabel("planner-board-total:\(board.total)")
                Spacer()
                if model.lane != nil {
                    Button("Все сроки") { model.lane = nil }
                        .buttonStyle(.link).smokeRenderedLabel("planner-board-all")
                }
                Button("Обновить", systemImage: "arrow.clockwise", action: refresh)
                    .labelStyle(.iconOnly).help("Обновить").traceAction().smokeRenderedLabel("planner-refresh")
            }
            filters(snapshot, width: width)
            PlannerBoardView(board: board, snapshot: snapshot, wide: width >= 740, lane: $model.lane,
                             openEntry: openEntry) { task, move in
                propose([task], move: move)
            }
        } else {
            let week = PlannerWeek(snapshot: snapshot, filters: model.filters, anchor: model.anchor, now: now, zone: zone)
            weekContent(snapshot, week: week, width: width)
        }
    }

    private func weekContent(_ snapshot: PlannerSnapshot, week: PlannerWeek, width: CGFloat) -> some View {
        let tasks = week.tasks(in: model.queue)
        return VStack(alignment: .leading, spacing: TraceSpacing.related) {
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                navigation(week, compact: width < 550)
                days(week)
                queues(week)
            }
            .tracePanel(padding: TraceSpacing.related)
            filters(snapshot, width: width)
            if tasks.isEmpty {
                ContentUnavailableView("Нет поручений", systemImage: "calendar",
                                       description: Text("Выберите другой день или измените фильтры."))
                    .smokeRenderedLabel("planner-empty")
            } else if model.workload {
                workload(week, snapshot: snapshot)
            } else {
                actions(tasks)
                LazyVStack(spacing: 4) {
                    ForEach(tasks) { task in
                        row(task, snapshot: snapshot)
                    }
                }
                .tracePanel(padding: TraceSpacing.inline)
            }
        }
    }

    private func navigation(_ week: PlannerWeek, compact: Bool) -> some View {
        HStack(spacing: TraceSpacing.inline) {
            Text(week.days[0].formatted(style.day().month(.abbreviated)) + " – " +
                 week.days[6].formatted(compact ? style.day().month(.abbreviated) : style.day().month(.abbreviated).year()))
                .font(.headline).accessibilityAddTraits(.isHeader)
                .smokeRenderedLabel("planner-week-start:\(Int(week.days[0].timeIntervalSince1970))")
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Доска", systemImage: "rectangle.split.3x1") { model.showBoard = true }
                .help("Все открытые поручения по срокам").smokeRenderedLabel("planner-board")
            Button("Предыдущая неделя", systemImage: "chevron.left") {
                model.moveWeek(-1, calendar: week.calendar)
            }
            .labelStyle(.iconOnly).help("Предыдущая неделя").smokeRenderedLabel("planner-previous")
            Button("Сегодня") {
                now = Date()
                model.anchor = now
                model.queue = .day((week.calendar.component(.weekday, from: now) + 5) % 7)
            }
            .smokeRenderedLabel("planner-today")
            Button("Следующая неделя", systemImage: "chevron.right") {
                model.moveWeek(1, calendar: week.calendar)
            }
            .labelStyle(.iconOnly).help("Следующая неделя").smokeRenderedLabel("planner-next")
            Button("Обновить", systemImage: "arrow.clockwise", action: refresh)
                .labelStyle(.iconOnly).help("Обновить").smokeRenderedLabel("planner-refresh")
        }
        .traceAction()
    }

    private var style: Date.FormatStyle {
        Date.FormatStyle(locale: Locale(identifier: "ru_RU"), timeZone: zone)
    }

    private func days(_ week: PlannerWeek) -> some View {
        HStack(spacing: 4) {
            ForEach(week.days.indices, id: \.self) { index in
                let day = week.days[index]
                let today = week.calendar.isDate(day, inSameDayAs: now)
                let count = week.byDay[index].count
                let selected = model.queue == .day(index)
                Button { model.queue = .day(index) } label: {
                    VStack(spacing: 5) {
                        Text(day.formatted(style.weekday(.abbreviated)))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(day.formatted(style.day()))
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(today ? TraceTheme.accent : Color.primary)
                        Text("\(count)").font(.caption.monospacedDigit())
                            .foregroundStyle(count == 0 ? Color.secondary : Color.primary)
                            .smokeRenderedLabel("planner-day-count:\(index):\(count)")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                    .traceSelection(selected: selected, hovered: today)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(day.formatted(style.weekday(.wide).day().month(.wide)))
                .accessibilityValue("\(count)")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .smokeRenderedLabel("planner-day:\(index)")
            }
        }
    }

    private func queues(_ week: PlannerWeek) -> some View {
        TraceChoiceRow {
            queueButton(.week, "Неделя", "planner-week", count: week.tasks(in: .week).count)
            queueButton(.overdue, "Просрочено", "planner-overdue", count: week.overdue.count)
            queueButton(.undated, "Без срока", "planner-undated", count: week.undated.count)
        }
    }

    private func queueButton(_ queue: PlannerQueue, _ title: String, _ marker: String, count: Int) -> some View {
        Button("\(title) · \(count)") { model.queue = queue }
            .traceAction(primary: model.queue == queue)
            .accessibilityAddTraits(model.queue == queue ? .isSelected : [])
            .smokeRenderedLabel(marker)
    }

    private func filters(_ snapshot: PlannerSnapshot, width: CGFloat) -> some View {
        @Bindable var model = model
        return VStack(spacing: TraceSpacing.inline) {
            HStack {
                TraceListSearch(query: $model.filters.query, label: "Задача, проект или человек",
                                identifier: "planner-search", focus: $searchFocused)
                    .smokeRenderedLabel("planner-search")
                if !model.showBoard {
                    Button(model.workload ? "Поручения" : "Нагрузка", systemImage: model.workload ? "list.bullet" : "person.2") {
                        model.workload.toggle()
                    }
                    .traceAction(primary: model.workload).smokeRenderedLabel("planner-workload")
                }
                if width >= 650 || model.showBoard { savedActions(compact: width < 550) }
            }
            HStack {
                Picker("Вид", selection: $model.filters.kind) {
                    Text("Все виды").tag(nil as FocusCompletedKind?)
                    ForEach(FocusCompletedKind.allCases) { kind in Text(kind.title).tag(Optional(kind)) }
                }
                .smokeRenderedLabel("planner-type")
                directoryPicker("Все проекты", labels: snapshot.projects, selection: $model.filters.project)
                    .smokeRenderedLabel("planner-project")
                directoryPicker("Все ответственные", labels: snapshot.owners, selection: $model.filters.owner)
                    .smokeRenderedLabel("planner-owner")
            }
            .labelsHidden()
            if width < 650 && !model.showBoard {
                HStack {
                    savedActions(compact: false)
                    Spacer()
                }
            }
            if !model.filters.available(in: snapshot) {
                TraceNotice(message: "Ответственный или проект недоступен. Измените фильтры.")
            }
        }
    }

    @ViewBuilder private func savedActions(compact: Bool) -> some View {
        if compact {
            filterButtons.labelStyle(.iconOnly)
        } else {
            filterButtons
        }
    }

    private var filterButtons: some View {
        HStack(spacing: TraceSpacing.inline) {
            Button("Мои фильтры", systemImage: "line.3.horizontal.decrease.circle") {
                requestFilters(nil)
            }
            .help("Мои фильтры").smokeRenderedLabel("planner-saved-filters")
            Button("Сохранить", systemImage: "bookmark") { requestFilters(model.filters) }
                .disabled(model.filters.isEmpty)
                .help("Сохранить текущие фильтры").smokeRenderedLabel("planner-save-filter")
            if !model.filters.isEmpty {
                Button("Сбросить фильтры", systemImage: "arrow.counterclockwise") {
                    searchFocused = false
                    model.filters = PlannerFilters()
                }
                .labelStyle(.iconOnly).help("Сбросить фильтры").smokeRenderedLabel("planner-reset-filters")
            }
        }
        .traceAction()
    }

    private func requestFilters(_ draft: PlannerFilters?) {
        guard let scope = workspace.sharedSearchScope, scope == model.scope else { return }
        searchFocused = false
        filterRequest = FilterRequest(scope: scope, draft: draft)
    }

    private func directoryPicker(_ title: String, labels: [UUID: String], selection: Binding<UUID?>) -> some View {
        Picker(title, selection: selection) {
            Text(title).tag(nil as UUID?)
            if let id = selection.wrappedValue, labels[id] == nil {
                Text("Недоступно · " + id.uuidString.suffix(8)).tag(Optional(id))
            }
            ForEach(labels.keys.sorted { labels[$0, default: ""].localizedStandardCompare(labels[$1, default: ""]) == .orderedAscending },
                    id: \.self) { id in
                Text(labels[id, default: ""]).tag(Optional(id))
            }
        }
    }

    private func actions(_ tasks: [PlannerTask]) -> some View {
        let selected = tasks.filter { model.selection.contains($0.id) }
        return HStack {
            Button(selected.count == tasks.count ? "Снять выбор" : "Выбрать все") {
                model.selection = selected.count == tasks.count ? [] : Set(tasks.map(\.id))
            }
            .buttonStyle(.link).smokeRenderedLabel("planner-select-all")
            Spacer()
            if !selected.isEmpty {
                Text("\(selected.count)").font(.headline.monospacedDigit())
                    .smokeRenderedLabel("planner-selected:\(selected.count)")
                Button("Перенести", systemImage: "calendar.badge.clock") {
                    propose(selected, move: true)
                }
                .traceAction().smokeRenderedLabel("planner-move")
                Button("Завершить", systemImage: "checkmark") {
                    propose(selected, move: false)
                }
                .traceAction().smokeRenderedLabel("planner-complete")
            }
        }
    }

    private func propose(_ tasks: [PlannerTask], move: Bool) {
        guard let scope = workspace.sharedSearchScope, scope == model.scope else { return }
        let tomorrow = focusRescheduledDate(original: nil, daysFromToday: 1, now: Date(), zone: zone)
        guard !move || tomorrow != nil else { return }
        change = PlannerChange(scope: scope, tasks: tasks, due: move ? tomorrow : nil)
    }

    private func row(_ task: PlannerTask, snapshot: PlannerSnapshot) -> some View {
        let title = TraceMarkdown.summary(task.entry.body)
        let selected = model.selection.contains(task.id)
        return HStack(spacing: TraceSpacing.related) {
            Toggle("Выбрать " + String(title.characters), isOn: Binding(get: { model.selection.contains(task.id) }, set: { checked in
                if checked { model.selection.insert(task.id) } else { model.selection.remove(task.id) }
            }))
            .toggleStyle(.checkbox).labelsHidden().smokeRenderedLabel("planner-select:" + task.id.uuidString)
            Button { openEntry(EntryDestination(task.entry)) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body.weight(.medium)).lineLimit(2)
                    Text(snapshot.owner(task.entry.ownerId) + " · " + snapshot.project(task.entry.projectId))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    HStack {
                        Label(task.entry.kind == "action" ? "Действие" : "Ожидание",
                              systemImage: task.entry.kind == "action" ? "checkmark.circle" : "clock")
                        if let due = task.due {
                            Text(due.formatted(style.day().month(.abbreviated).hour().minute()))
                                .foregroundStyle(due < now ? Color.red : Color.secondary)
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).smokeRenderedLabel("planner-open:" + task.id.uuidString)
            Menu {
                Button("Перенести") { propose([task], move: true) }
                Button("Завершить") { propose([task], move: false) }
            } label: {
                Label("Действия", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(TraceSpacing.inline)
        .traceSelection(selected: selected)
    }

    private func workload(_ week: PlannerWeek, snapshot: PlannerSnapshot) -> some View {
        let groups = week.workload(in: model.queue, snapshot: snapshot)
        return VStack(spacing: TraceSpacing.related) {
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(group.title).font(.headline)
                        Spacer()
                        Text("\(group.tasks.count)").monospacedDigit()
                    }
                    ProgressView(value: Double(group.tasks.count), total: Double(groups.first?.tasks.count ?? 1))
                        .tint(TraceTheme.accent)
                    ForEach(group.tasks) { task in
                        Button { openEntry(EntryDestination(task.entry)) } label: {
                            Text(TraceMarkdown.summary(task.entry.body))
                        }
                        .buttonStyle(.link).lineLimit(1).smokeRenderedLabel("planner-open:" + task.id.uuidString)
                    }
                }
                .smokeRenderedLabel("planner-load:" + group.title)
            }
        }
        .tracePanel()
    }

    private func outcome(_ result: PlannerResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Изменено · \(result.changed)").font(.headline)
            if let notice = result.notice { TraceNotice(message: notice) }
            if !result.failures.isEmpty {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                        ForEach(result.failures + result.skipped) { issue in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(issue.title).font(.callout.weight(.medium))
                                Text(issue.message).foregroundStyle(.secondary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, TraceSpacing.inline)
                } label: {
                    TraceNotice(message: "Ошибок · \(result.failures.count)   Не отправлено · \(result.skipped.count)")
                }
                .smokeRenderedLabel("planner-issues")
            }
        }
        .smokeRenderedLabel("planner-result:\(result.changed):\(result.failures.count)")
    }
}
