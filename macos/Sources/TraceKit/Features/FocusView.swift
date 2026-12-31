import AppKit
import SwiftUI

struct FocusView: View {
    @Environment(\.traceControlInk) private var controlInk
    @Bindable var model: FocusModel
    let reminders: ReminderCoordinator
    var scope: SharedSearchScope?
    var openEntry: (EntryDestination) -> Void
    var openPerson: (UUID) -> Void
    var openProject: (UUID) -> Void
    var openInbox: () -> Void
    @State private var showFilters = false
    @State private var inspected: UUID?
    @State private var showReminders = false
    @State private var showCommitments = false
    @State private var dateEntry: TraceEntry?
    @State private var newEntry: FocusCreationDraft?
    @State private var clockChange = 0
    private static let textIndent = TraceSpacing.iconRail + TraceSpacing.inline

    var body: some View {
        if showCommitments {
            CommitmentView(focus: model, reminders: reminders, openEntry: openEntry) {
                showCommitments = false
            }
            .onChange(of: scope) { _, _ in showCommitments = false }
        } else {
            focusContent
        }
    }

    private var focusContent: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 640
            let inset: CGFloat = compact ? 16 : 30
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? 12 : 18) {
                    masthead
                    navigation
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        if let error = model.error { failure(error) }
                        if let error = model.editError, dateEntry == nil && newEntry == nil { failure(error) }
                        if let notice = model.moveNotice {
                            TraceChoiceRow {
                                Label(notice, systemImage: "checkmark.circle")
                                    .foregroundStyle(.secondary)
                                if model.mode != .upcoming {
                                    Button("Будущие дела") { model.mode = .upcoming }
                                }
                            }
                            .padding(.leading, Self.textIndent)
                        }
                        if model.busy && !model.didLoad {
                            ProgressView("Загружаем дела…")
                                .controlSize(.small)
                                .padding(.leading, Self.textIndent)
                                .padding(.vertical, TraceSpacing.related)
                        } else if currentGroupsEmpty && model.error == nil {
                            empty
                        } else {
                            if geometry.size.width >= 950, let entry = inspectedEntry {
                                HStack(alignment: .top, spacing: 18) {
                                    groups
                                    FocusInspector(entry: entry, model: model) { editDates(entry) }
                                        .frame(width: min(315, geometry.size.width * 0.26))
                                }
                            } else {
                                groups
                            }
                        }
                        if model.canLoadMore {
                            Button("Загрузить ещё") { Task { await model.loadMore() } }
                                .traceAction()
                                .padding(.leading, Self.textIndent)
                                .disabled(model.busy)
                        }
                    }
                }
                .frame(maxWidth: 1160, alignment: .leading)
                .padding(.horizontal, inset)
                .padding(.vertical, compact ? 12 : 24)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .traceSectionBackground()
        .task {
            await model.refresh()
            if model.didLoad { await model.prepareCreationOptions() }
        }
        .task(id: "\(model.calendarZone.identifier):\(clockChange)") { await watchDayBoundary() }
        .onChange(of: scope) { _, _ in
            inspected = nil
        }
        .onChange(of: model.mode) { _, _ in reload() }
        .onChange(of: model.filters) { _, _ in reload() }
        .onChange(of: model.zone) { _, _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in clockChanged() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in clockChanged() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in clockChanged() }
        .sheet(item: $dateEntry) { entry in
            FocusDatesForm(entry: entry, model: model, reminders: reminders)
        }
        .sheet(item: $newEntry) { draft in FocusEditor(model: model, scope: scope, draft: draft) }
        .sheet(isPresented: $showReminders) {
            UpcomingReminders(reminders: reminders, open: openEntry)
                .environment(\.timeZone, model.calendarZone)
        }
    }

    private var masthead: some View {
        TracePageHeader(title: "Фокус", subtitle: "Задачи и поручения из встреч, проектов и входящих.",
                        eyebrow: "Рабочий день") {
            reminderButton
            createButton(.waiting, symbol: "clock.badge.plus", marker: "focus-add-waiting", primary: false)
            createButton(.action, symbol: "plus", marker: "focus-add-action", primary: true)
        }
    }

    private var inspectedEntry: TraceEntry? {
        let entries = visibleGroups.flatMap(\.entries)
        return entries.first { $0.id == inspected } ?? entries.first
    }

    private func editDates(_ entry: TraceEntry) {
        model.prepareDates()
        dateEntry = entry
    }

    private var reminderButton: some View {
        Button("Напоминания", systemImage: "bell") { showReminders = true }
            .traceAction()
            .smokeRenderedLabel("focus-reminders")
    }

    private func createButton(_ kind: FocusCreationKind, symbol: String, marker: String, primary: Bool) -> some View {
        Button(kind == .action ? "Задача" : kind.title, systemImage: symbol) {
            model.prepareDates()
            let project = model.projects.first { $0.id == model.filters.projectId && $0.archivedAt == nil }
            let owner = model.people.first { $0.id == model.filters.ownerId && $0.archivedAt == nil }
            newEntry = FocusCreationDraft(kind: kind, projectId: project?.id, ownerId: owner?.id)
        }
        .traceAction(primary: primary)
        .help("Создать \(kind.title.lowercased())")
        .smokeRenderedLabel(marker)
    }

    private var currentGroupsEmpty: Bool { visibleGroups.isEmpty }

    private var choice: FocusFilterChoice {
        switch model.mode {
        case .active: model.activeFilter
        case .upcoming: .upcoming
        case .completed: .completed
        }
    }

    private var empty: some View {
        ContentUnavailableView {
            switch model.mode {
            case .active: Label("Пока нет дел в Фокусе", systemImage: "calendar.badge.clock")
            case .upcoming:
                Label(model.canLoadMore ? "На этой странице нет будущих дел" : "Нет будущих дел",
                      systemImage: "calendar")
            case .completed: Label("Нет завершённых дел", systemImage: "checkmark.circle")
            }
        } description: {
            if model.filters != .init() || (model.mode == .active && choice != .all) {
                Text("По выбранным фильтрам ничего не найдено.")
            } else if model.canLoadMore {
                Text("Можно проверить следующие записи.")
            } else if model.mode == .active {
                Text("Добавьте действие или ожидание. Дела с более поздним сроком видны в разделе «Будущие».")
            }
        } actions: {
            if model.filters != .init() {
                Button("Сбросить фильтры") { model.filters = .init() }
            } else if model.mode != .active || choice != .all {
                Button("К актуальным делам") { select(.all) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func select(_ value: FocusFilterChoice) {
        if value.mode == .active { model.activeFilter = value }
        inspected = nil
        model.mode = value.mode
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { chips }.fixedSize()
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach([FocusFilterChoice.all, .overdue, .today, .upcoming], content: filterButton)
                    }
                    HStack(spacing: 8) {
                        ForEach([FocusFilterChoice.waiting, .undated, .completed], content: filterButton)
                    }
                }
            }
            .smokeRenderedLabel("focus-modes")
            HStack(spacing: 8) {
                DisclosureGroup(isExpanded: $showFilters) {
                    filterOptions
                } label: {
                    Text("Часовой пояс и фильтры")
                        .smokeRenderedLabel("layout-focus-filters")
                }
                .disclosureGroupStyle(FocusFilterDisclosure())
                .padding(.leading, 12)
                .onChange(of: showFilters) { _, visible in
                    if visible { Task { await model.prepareCreationOptions() } }
                }
                Spacer(minLength: 2)
                Button {
                    showCommitments = true
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Label("Договорённости", systemImage: "checklist").fixedSize()
                        Image(systemName: "checklist")
                    }
                }
                .traceAction()
                .accessibilityLabel("Договорённости")
                .help("Договорённости, сроки и результаты")
                .smokeRenderedLabel("focus-commitments")
                if model.filters != .init() {
                    Button("Сбросить фильтры", systemImage: "xmark.circle") { model.filters = .init() }
                        .labelStyle(.iconOnly)
                        .traceAction()
                        .help("Сбросить фильтры")
                        .smokeRenderedLabel("focus-reset-filters")
                }
                if model.busy && model.didLoad { ProgressView().controlSize(.small) }
                Button("Обновить", systemImage: "arrow.clockwise", action: reload)
                    .labelStyle(.iconOnly)
                    .traceAction()
                    .help("Обновить список")
                    .disabled(model.busy)
            }
            .font(.system(size: 12, weight: .medium))
        }
    }

    private var chips: some View {
        ForEach(FocusFilterChoice.allCases, content: filterButton)
    }

    private func filterButton(_ value: FocusFilterChoice) -> some View {
        let shape = RoundedRectangle(cornerRadius: TraceRadius.control, style: .continuous)
        return Button { select(value) } label: {
            Text(value.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(choice == value ? controlInk : TraceTheme.muted)
                .padding(.horizontal, 10).frame(height: 32)
                .background(choice == value ? controlInk.opacity(0.16) : TraceTheme.paper, in: shape)
                .overlay(shape.strokeBorder(choice == value ? .clear : TraceTheme.line))
                .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: controlInk))
        .accessibilityAddTraits(choice == value ? .isSelected : [])
        .smokeRenderedLabel(value == .all || value.mode != .active ? "focus-mode:" + value.mode.rawValue : nil)
    }

    private var filterOptions: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Picker("Часовой пояс", selection: $model.zone) {
                Text("Системный").tag(String?.none)
                Text("UTC").tag(Optional("UTC"))
                ForEach(TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" }, id: \.self) {
                    Text($0).tag(Optional($0))
                }
            }
            Picker("Проект", selection: $model.filters.projectId) {
                Text("Все проекты").tag(UUID?.none)
                ForEach(model.projects) { project in
                    Text(project.pickerLabel(in: model.projects) + (project.archivedAt == nil ? "" : " · архив"))
                        .tag(Optional(project.id))
                }
            }
            Picker("Ответственный", selection: $model.filters.ownerId) {
                Text("Все ответственные").tag(UUID?.none)
                ForEach(model.people) { person in
                    Text(person.pickerLabel(in: model.people)).tag(Optional(person.id))
                }
            }
            TraceChoiceRow {
                if model.projectCursor != nil {
                    Button("Ещё проекты") { Task { await model.loadFilterOptions(projectsOnly: true) } }
                }
                if model.personCursor != nil {
                    Button("Ещё люди") { Task { await model.loadFilterOptions(projectsOnly: false) } }
                }
            }
            .disabled(model.busy)
            if let error = model.optionsError {
                TraceNotice(message: error)
                Button("Повторить загрузку") { Task { await model.loadFilterOptions() } }.disabled(model.busy)
            }
        }
        .padding(.top, TraceSpacing.inline)
    }

    private var visibleGroups: [FocusSection] {
        switch model.mode {
        case .active:
            return choice.sections(model.groups)
        case .upcoming:
            return model.upcoming.isEmpty ? [] : [FocusSection(title: "Предстоящие дела", entries: model.upcoming)]
        case .completed:
            return FocusCompletedKind.allCases.compactMap { kind in
                let entries = model.completed[kind, default: []]
                return entries.isEmpty ? nil : FocusSection(title: kind.title, entries: entries)
            }
        }
    }

    private var groups: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(visibleGroups) { group in
                groupRows(group)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func groupRows(_ group: FocusSection) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(group.title) · \(group.entries.count)").font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .smokeRenderedLabel("layout-focus-title:" + group.title)
                .smokeRenderedLabel(group.title)
                .padding(.leading, Self.textIndent)
                .padding(.bottom, 4)
            ForEach(group.entries) { entry in
                FocusEntryRow(entry: entry, model: model, openEntry: openEntry,
                              openProject: openProject, openPerson: openPerson) { editDates(entry) }
                    .onHover { if $0 { inspected = entry.id } }
                if entry.id != group.entries.last?.id { Divider().padding(.leading, Self.textIndent) }
            }
        }
        .tracePanel(padding: 12)
    }

    private func failure(_ text: String) -> some View {
        TraceChoiceRow {
            TraceNotice(message: text)
            Button("Повторить", action: reload).disabled(model.busy)
        }
    }

    private func reload() {
        Task { await model.refresh() }
    }

    private func clockChanged() {
        clockChange += 1
        reload()
    }

    private func watchDayBoundary() async {
        while !Task.isCancelled {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = model.calendarZone
            let now = Date()
            guard let boundary = calendar.dateInterval(of: .day, for: now)?.end else { return }
            do {
                try await Task.sleep(for: .seconds(max(1, boundary.timeIntervalSince(now))))
                reload()
            } catch {
                return
            }
        }
    }
}

private struct FocusEntryRow: View {
    let entry: TraceEntry
    let model: FocusModel
    let openEntry: (EntryDestination) -> Void
    let openProject: (UUID) -> Void
    let openPerson: (UUID) -> Void
    let editDates: () -> Void
    @State private var showMove = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: TraceSpacing.inline) {
            Button(entry.doneAt == nil ? "Завершить" : "Вернуть в работу",
                   systemImage: entry.doneAt == nil ? "circle" : "checkmark.circle.fill") {
                Task { await model.toggleDone(entry) }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(entry.doneAt == nil ? Color.indigo : Color.green)
            .frame(width: TraceSpacing.iconRail)
            .help(entry.doneAt == nil ? "Завершить" : "Вернуть в работу")
            .disabled(model.busy)
            .smokeRenderedLabel("focus-complete:" + entry.body)

            VStack(alignment: .leading, spacing: 5) {
                Button { openEntry(EntryDestination(entry)) } label: {
                    let summary = TraceMarkdown.summary(entry.body)
                    Text(summary).font(.system(size: 13, weight: .semibold))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .smokeRenderedLabel(entry.body)
                        .smokeRenderedLabel("focus-rendered:" + String(summary.characters))
                }
                .buttonStyle(.plain)
                metadata
            }

            Button("Срок и напоминание…", systemImage: "calendar") { showMove.toggle() }
                .labelStyle(.iconOnly)
                .traceAction()
                .help("Перенести срок или настроить напоминание")
                .disabled(model.busy)
                .smokeRenderedLabel("focus-move:" + entry.body)
                .popover(isPresented: $showMove, arrowEdge: .trailing) {
                    VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                        if entry.doneAt == nil {
                            Text("Перенести срок").font(.headline)
                            Button("Сегодня") { move(0) }.smokeRenderedLabel("focus-move-today")
                            Button("Завтра") { move(1) }.smokeRenderedLabel("focus-move-tomorrow")
                            Divider()
                        }
                        Button("Выбрать дату…") {
                            showMove = false
                            Task { @MainActor in editDates() }
                        }
                        .smokeRenderedLabel("focus-move-custom")
                    }
                    .padding(TraceSpacing.related)
                    .frame(minWidth: 155, alignment: .leading)
                }
        }
        .padding(.vertical, 14)
    }

    private var metadata: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: TraceSpacing.inline) { details }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 4) { details }
        }
        .font(.system(size: 11))
        .foregroundStyle(TraceTheme.muted)
    }

    @ViewBuilder private var details: some View {
        if entry.kind == "waiting" {
            Label("Ожидание", systemImage: "clock")
                .foregroundStyle(.orange)
        }
        if let due = focusDate(entry.dueAt) {
            let tint = due < Date() && entry.doneAt == nil ? TraceTheme.danger : TraceTheme.accent
            Text(date(due))
                .foregroundStyle(tint)
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: TraceRadius.badge))
                .accessibilityLabel("Срок: " + date(due))
        }
        if let followUp = focusDate(entry.followUpAt) {
            Label(date(followUp), systemImage: "bell")
                .accessibilityLabel("Контрольная дата: " + date(followUp))
        }
        if let project = entry.projectId {
            Button(model.projects.first { $0.id == project }?.title ?? "Проект", systemImage: "folder") {
                openProject(project)
            }
            .buttonStyle(.borderless)
            .lineLimit(1)
        }
        if let owner = entry.ownerId {
            Button(model.people.first { $0.id == owner }?.name ?? "Ответственный", systemImage: "person") {
                openPerson(owner)
            }
            .buttonStyle(.borderless)
            .lineLimit(1)
        }
    }

    private func date(_ value: Date) -> String {
        var style = Date.FormatStyle.dateTime.day().month(.abbreviated).hour().minute()
        style.timeZone = model.calendarZone
        return value.formatted(style)
    }

    private func move(_ days: Int) {
        showMove = false
        Task { await model.moveDue(entry, daysFromToday: days) }
    }
}

private struct FocusFilterDisclosure: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: TraceSpacing.inline) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: TraceSpacing.iconRail)
                        .accessibilityHidden(true)
                    configuration.label
                }
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Развёрнуто" : "Свёрнуто")
            if configuration.isExpanded {
                configuration.content.padding(.leading, TraceSpacing.iconRail + TraceSpacing.inline)
            }
        }
    }
}

struct FocusDatesForm: View {
    @Environment(\.dismiss) private var dismiss
    let entry: TraceEntry
    let model: FocusModel
    let reminders: ReminderCoordinator
    @State private var draft: FocusDatesDraft
    @State private var editingRule = false

    init(entry: TraceEntry, model: FocusModel, reminders: ReminderCoordinator) {
        self.entry = entry
        self.model = model
        self.reminders = reminders
        _draft = State(initialValue: FocusDatesDraft(entry))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Text("Срок и напоминание").font(.title2.weight(.semibold))
            Text(model.calendarZone.identifier)
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Срок выполнения", isOn: $draft.hasDue)
            if draft.hasDue {
                DatePicker("Срок выполнения", selection: $draft.due).labelsHidden()
            }
            Toggle("Повторный контакт", isOn: $draft.hasFollowUp)
            if draft.hasFollowUp {
                DatePicker("Повторный контакт", selection: $draft.followUp).labelsHidden()
            }
            if ReminderCoordinator.isEligible(entry) {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                        Text("Отдельные напоминания сохраняются независимо от сроков.")
                            .font(.caption).foregroundStyle(.secondary)
                        ReminderRuleControls(reminders: reminders, entryId: entry.id, editing: $editingRule)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 210)
            }
            if let error = model.editError {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                if draft.patch.isEmpty {
                    Button("Готово") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .traceAction(primary: true)
                        .disabled(editingRule)
                } else {
                    Button("Отменить изменения дат") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(editingRule)
                    Button("Сохранить даты") {
                        Task { if await model.saveDates(entry, patch: draft.patch) { dismiss() } }
                    }
                    .keyboardShortcut(.defaultAction)
                    .traceAction(primary: true)
                    .disabled(model.busy || editingRule)
                }
            }
        }
        .environment(\.timeZone, model.calendarZone)
        .padding(TraceSpacing.section)
        .frame(minWidth: 360)
        .interactiveDismissDisabled(editingRule)
    }
}
