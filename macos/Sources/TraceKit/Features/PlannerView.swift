import SwiftUI

struct PlannerView: View {
    @Environment(\.traceControlInk) private var controlInk
    let workspace: WorkspaceModel
    let openEntry: (EntryDestination) -> Void
    @State private var now = Date()
    @State private var change: PlannerChange?
    @State private var filterRequest: FilterRequest?
    @State private var workloadSelection: UUID?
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
            let padding = geometry.size.width >= 760 ? TraceSpacing.page : TraceSpacing.compact
            let width = geometry.size.width - 2 * padding
            ScrollView {
                VStack(alignment: .leading, spacing: TraceSpacing.panel) {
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
                        TraceSkeleton(label: "Загружаем поручения").tracePanel()
                    }
                }
                .padding(padding)
                .frame(maxWidth: .infinity, alignment: .leading)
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
            workloadSelection = nil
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
        let board = model.mode == .board ? PlannerBoard(snapshot: snapshot, filters: model.filters, now: now, zone: zone) : nil
        let week = PlannerWeek(snapshot: snapshot, filters: model.filters, anchor: model.anchor, now: now, zone: zone)
        TracePageHeader(title: "Планировщик", subtitle: subtitle(week, board: board), eyebrow: "Рабочий день") {
            Button("Запись", systemImage: "plus", action: workspace.openQuickEntry)
                .traceAction(primary: true)
        }
        HStack(spacing: TraceSpacing.inline) {
            modes(compact: width < 600)
            Spacer(minLength: 0)
            if let board {
                if model.lane != nil {
                    Button("Все сроки", systemImage: "square.grid.2x2") { model.lane = nil }
                        .labelStyle(.iconOnly).help("Все сроки").traceAction().smokeRenderedLabel("planner-board-all")
                }
                Text("Открыто · \(board.total)").font(.callout.monospacedDigit())
                    .smokeRenderedLabel("planner-board-total:\(board.total)")
            }
            refreshButton
        }
        filters(snapshot, week: week, width: width)
        if let board {
            PlannerBoardView(board: board, snapshot: snapshot, wide: width >= 740, lane: $model.lane,
                             openEntry: openEntry) { task, move in
                propose([task], move: move)
            }
        } else {
            weekContent(snapshot, week: week, width: width)
        }
    }

    private func subtitle(_ week: PlannerWeek, board: PlannerBoard?) -> String {
        if let board { return "Поручения по срокам · \(board.total)" }
        let start = week.days[0]
        let end = week.days[6]
        let crossesYear = !week.calendar.isDate(start, equalTo: end, toGranularity: .year)
        let first = start.formatted(crossesYear ? style.day().month(.wide).year() : style.day().month(.wide))
        return first + " — " + end.formatted(style.day().month(.wide).year()) +
            " · Поручений на неделю — \(week.tasks(in: .week).count)"
    }

    private func modes(compact: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(PlannerMode.allCases) { mode in
                let selected = model.mode == mode
                let title = compact && mode != .week ? (mode == .board ? "Доска" : "Нагрузка") : mode.title
                Button(title) { model.selectMode(mode) }
                    .font(.callout.weight(.medium))
                    .traceAction(primary: selected)
                    .accessibilityLabel(mode.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityHint(mode == .workload && selected ? "Нажмите ещё раз, чтобы вернуться к неделе." : "")
                    .smokeRenderedLabel(mode == .week ? "planner-mode-week" : "planner-" + mode.rawValue)
                    .background {
                        if mode == .week && model.mode == .board {
                            Color.clear.smokeRenderedLabel("planner-board-week")
                        }
                    }
            }
        }
        .smokeRenderedLabel("planner-mode:" + model.mode.rawValue)
    }

    private var refreshButton: some View {
        Button("Обновить", systemImage: "arrow.clockwise", action: refresh)
            .labelStyle(.iconOnly).help("Обновить").traceAction().smokeRenderedLabel("planner-refresh")
    }

    private func weekContent(_ snapshot: PlannerSnapshot, week: PlannerWeek, width: CGFloat) -> some View {
        let tasks = week.tasks(in: model.queue)
        let columns = width >= 740 && model.queue == .week
        return VStack(alignment: .leading, spacing: TraceSpacing.related) {
            queues(week)
                .controlSize(width < 500 ? .small : .regular)
            if !columns { days(week) }
            if tasks.isEmpty {
                ContentUnavailableView("Нет поручений", systemImage: "calendar",
                                       description: Text("Выберите другой день или измените фильтры."))
                    .smokeRenderedLabel("planner-empty")
            } else if model.mode == .workload {
                workload(week, snapshot: snapshot, columns: columns)
            } else {
                actions(tasks)
                if columns {
                    weekColumns(week, snapshot: snapshot)
                } else {
                    LazyVStack(spacing: 4) {
                        ForEach(tasks) { task in row(task, snapshot: snapshot) }
                    }
                    .tracePanel(padding: TraceSpacing.inline)
                }
            }
        }
    }

    private func navigation(_ week: PlannerWeek) -> some View {
        HStack(spacing: 4) {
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
        }
        .traceAction()
        .smokeRenderedLabel("planner-week-start:\(Int(week.days[0].timeIntervalSince1970))")
    }

    private func weekColumns(_ week: PlannerWeek, snapshot: PlannerSnapshot) -> some View {
        HStack(alignment: .top, spacing: TraceSpacing.related) {
            ForEach(week.columns, id: \.self) { index in
                let day = week.days[index]
                let today = week.calendar.isDate(day, inSameDayAs: now)
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    Button { model.queue = .day(index) } label: {
                        Text(day.formatted(style.weekday(.abbreviated).day()).capitalized)
                            .font(.headline)
                            .foregroundStyle(today ? controlInk : Color.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .help(day.formatted(style.weekday(.wide).day().month(.wide)))
                    .smokeRenderedLabel("planner-day:\(index)")
                    Divider()
                    if week.byDay[index].isEmpty {
                        Text("Нет задач").font(.callout).foregroundStyle(TraceTheme.muted)
                    } else {
                        ForEach(week.byDay[index]) { task in
                            weekCard(task, snapshot: snapshot)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 340, alignment: .topLeading)
                .tracePanel(padding: TraceSpacing.related)
            }
        }
    }

    private func weekCard(_ task: PlannerTask, snapshot: PlannerSnapshot) -> some View {
        let overdue = task.due.map { $0 < now } ?? false
        let color = overdue ? TraceTheme.danger : (task.entry.kind == "waiting" ? TraceTheme.ocean : controlInk)
        let title = TraceMarkdown.summary(task.entry.body)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                if let due = task.due {
                    Text(due.formatted(style.hour().minute())).monospacedDigit()
                        .accessibilityLabel((overdue ? "Просрочено. Срок " : "Срок ") + due.formatted(style.hour().minute()))
                }
                Spacer(minLength: 0)
                taskSelection(task)
            }
            .font(.caption).foregroundStyle(color)
            Button { openEntry(EntryDestination(task.entry)) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.callout.weight(.semibold)).lineLimit(3)
                    Text(snapshot.project(task.entry.projectId)).font(.caption).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(color)
            .help(String(title.characters))
            .smokeRenderedLabel("planner-open:" + task.id.uuidString)
        }
        .padding(TraceSpacing.inline)
        .background(color.opacity(0.13), in: RoundedRectangle(cornerRadius: TraceRadius.badge))
        .overlay {
            if model.selection.contains(task.id) {
                RoundedRectangle(cornerRadius: TraceRadius.badge).strokeBorder(color).allowsHitTesting(false)
            }
        }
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
                    VStack(spacing: 2) {
                        Text(day.formatted(style.weekday(.abbreviated).day()))
                            .font(.body.weight(.medium))
                            .foregroundStyle(today ? controlInk : Color.primary)
                        Text("\(count)").font(.caption.monospacedDigit())
                            .foregroundStyle(count == 0 ? Color.secondary : Color.primary)
                            .smokeRenderedLabel("planner-day-count:\(index):\(count)")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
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
            queueButton(.week, "Вся неделя", "planner-week", count: week.tasks(in: .week).count)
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

    private func filters(_ snapshot: PlannerSnapshot, week: PlannerWeek, width: CGFloat) -> some View {
        @Bindable var model = model
        let count = model.filters.activeCount
        return VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            if width < 670 && model.mode != .board { navigation(week) }
            HStack(alignment: .top, spacing: TraceSpacing.inline) {
                if width >= 670 && model.mode != .board { navigation(week) }
                TraceListSearch(query: $model.filters.query, label: "Задача, проект или человек",
                                identifier: "planner-search", focus: $searchFocused)
                    .smokeRenderedLabel("planner-search")
                Button(count == 0 ? "Фильтры" : "Фильтры · \(count)") {
                    model.filtersExpanded.toggle()
                }
                .traceAction(primary: model.filtersExpanded)
                .accessibilityValue(model.filtersExpanded ? "Развёрнуты" : "Свёрнуты")
                .accessibilityHint("Тип, проект и ответственный")
                .smokeRenderedLabel("planner-filter-toggle")
                .smokeRenderedLabel("planner-filter-count:\(count)")
                savedActions(compact: width < 850)
            }
            // Reserve the search hint's height so typing cannot move the queue buttons.
            .frame(minHeight: 42, alignment: .top)
            if model.filtersExpanded {
                let layout = width < 500
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(spacing: TraceSpacing.inline))
                layout {
                    Picker("Вид", selection: $model.filters.kind) {
                        Text("Все виды").tag(nil as FocusCompletedKind?)
                        ForEach(FocusCompletedKind.allCases) { kind in Text(kind.title).tag(Optional(kind)) }
                    }
                    .smokeRenderedLabel("planner-type")
                    directoryPicker("Проект", all: "Все проекты", labels: snapshot.projects, selection: $model.filters.project)
                        .smokeRenderedLabel("planner-project")
                    directoryPicker("Ответственный", all: "Все ответственные", labels: snapshot.owners, selection: $model.filters.owner)
                        .smokeRenderedLabel("planner-owner")
                }
                .labelsHidden()
                .smokeRenderedLabel("planner-filter-options")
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
            Button("Мои фильтры", systemImage: "book.closed") {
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

    private func directoryPicker(_ title: String, all: String, labels: [UUID: String], selection: Binding<UUID?>) -> some View {
        Picker(title, selection: selection) {
            Text(all).tag(nil as UUID?)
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

    private func taskSelection(_ task: PlannerTask) -> some View {
        let title = TraceMarkdown.summary(task.entry.body)
        return Toggle("Выбрать " + String(title.characters), isOn: Binding(get: { model.selection.contains(task.id) }, set: { checked in
            if checked { model.selection.insert(task.id) } else { model.selection.remove(task.id) }
        }))
        .toggleStyle(.checkbox).labelsHidden().smokeRenderedLabel("planner-select:" + task.id.uuidString)
    }

    private func row(_ task: PlannerTask, snapshot: PlannerSnapshot) -> some View {
        let title = TraceMarkdown.summary(task.entry.body)
        let selected = model.selection.contains(task.id)
        return HStack(spacing: TraceSpacing.related) {
            taskSelection(task)
            Button { openEntry(EntryDestination(task.entry)) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body.weight(.medium)).lineLimit(2)
                    Text(snapshot.owner(task.entry.ownerId) + " · " + snapshot.project(task.entry.projectId))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    HStack {
                        Label(task.entry.kind == "action" ? "Действие" : "Ожидание",
                              systemImage: task.entry.kind == "action" ? "checkmark.circle" : "clock")
                        if let due = task.due {
                            let time = due.formatted(style.day().month(.abbreviated).hour().minute())
                            if due < now {
                                Label(time, systemImage: "exclamationmark.circle.fill")
                                    .foregroundStyle(Color.red)
                                    .accessibilityLabel("Просрочено. Срок \(time)")
                                    .smokeRenderedLabel("planner-overdue-item:" + task.id.uuidString)
                            } else {
                                Text(time)
                            }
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
                Label("Действия для «\(String(title.characters))»", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .traceMenuAction(indicator: false).fixedSize()
            .help("Действия с поручением")
            .smokeRenderedLabel("planner-actions:" + task.id.uuidString)
        }
        .padding(TraceSpacing.inline)
        .traceSelection(selected: selected)
    }

    @ViewBuilder private func workload(_ week: PlannerWeek, snapshot: PlannerSnapshot, columns: Bool) -> some View {
        let groups = week.workload(in: model.queue, snapshot: snapshot)
        if columns {
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                HStack(spacing: TraceSpacing.inline) {
                    Text("Человек").frame(width: 145, alignment: .leading)
                    ForEach(week.columns, id: \.self) { index in
                        Text(week.days[index].formatted(style.weekday(.abbreviated).day()).capitalized)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.callout.weight(.medium)).foregroundStyle(TraceTheme.muted)
                ForEach(groups) { group in
                    HStack(spacing: TraceSpacing.inline) {
                        Text(group.title).font(.callout.weight(.semibold)).lineLimit(2)
                            .frame(width: 125, alignment: .leading)
                            .padding(10).traceSurface()
                        ForEach(week.columns, id: \.self) { index in
                            workloadCell(week.tasks(for: group, on: index), day: week.days[index],
                                         index: index, owner: group.title)
                        }
                    }
                    .smokeRenderedLabel("planner-load:" + group.title)
                }
            }
        } else {
            VStack(spacing: TraceSpacing.related) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(group.title).font(.headline)
                            Spacer()
                            Text(group.estimate.label).monospacedDigit()
                                .multilineTextAlignment(.trailing)
                                .accessibilityLabel("Поручений — \(group.tasks.count). " + group.estimate.label)
                        }
                        if let peak = groups.first?.estimate.minutes, peak > 0 {
                            ProgressView(value: Double(group.estimate.minutes), total: Double(peak))
                                .tint(controlInk)
                        }
                        workloadTasks(group.tasks)
                    }
                    .smokeRenderedLabel("planner-load:" + group.title)
                }
            }
            .tracePanel()
        }
    }

    private func workloadCell(_ tasks: [PlannerTask], day: Date, index: Int, owner: String) -> some View {
        let overdue = tasks.contains { $0.due.map { $0 < now } ?? false }
        let estimate = PlannerEstimate(tasks)
        let workloadColor = estimate.minutes >= 6 * 60 ? TraceTheme.warning : controlInk
        let color = overdue ? TraceTheme.danger : workloadColor
        let label = owner + ", " + day.formatted(style.day().month(.wide)) + ", поручений — \(tasks.count)"
            + (tasks.isEmpty ? "" : ". " + estimate.label)
        return Button {
            workloadSelection = tasks.first?.id
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                if estimate.minutes > 0 || tasks.isEmpty {
                    Text(estimate.duration).font(.callout.weight(.semibold).monospacedDigit())
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
                if estimate.unestimated > 0 {
                    Text("Без оценки · \(estimate.unestimated)").font(.caption.monospacedDigit())
                        .lineLimit(2)
                }
            }
            .foregroundStyle(tasks.isEmpty ? TraceTheme.muted : color)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .padding(.horizontal, TraceSpacing.inline)
            .background(tasks.isEmpty ? TraceTheme.paper : color.opacity(0.15),
                        in: RoundedRectangle(cornerRadius: TraceRadius.row))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(tasks.isEmpty)
        .accessibilityLabel(label)
        .help(label)
        .smokeRenderedLabel("planner-load:\(owner):\(index):\(estimate.minutes)")
        .popover(isPresented: Binding(get: { workloadSelection == tasks.first?.id && !tasks.isEmpty },
                                      set: { if !$0 { workloadSelection = nil } })) {
            ScrollView {
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    Text(owner).font(.headline)
                    workloadTasks(tasks)
                }
                .padding()
            }
            .frame(width: 300, height: 190)
        }
    }

    @ViewBuilder private func workloadTasks(_ tasks: [PlannerTask]) -> some View {
        ForEach(tasks) { task in
            Button {
                workloadSelection = nil
                openEntry(EntryDestination(task.entry))
            } label: {
                HStack {
                    if let due = task.due, due < now {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(TraceTheme.danger)
                            .accessibilityLabel("Просрочено")
                    }
                    Text(TraceMarkdown.summary(task.entry.body))
                    Spacer(minLength: 4)
                    Text(task.entry.durationMinutes == nil ? "Без оценки" : PlannerEstimate([task]).duration)
                        .font(.caption.monospacedDigit())
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .buttonStyle(.link).lineLimit(1).smokeRenderedLabel("planner-open:" + task.id.uuidString)
        }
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
