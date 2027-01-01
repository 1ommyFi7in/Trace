import SwiftUI

struct InboxView: View {
    @Environment(\.traceControlInk) private var controlInk
    struct ReturnAction {
        let title: String
        let hint: String
        let identifier: String
        let action: () -> Void
    }

    private enum Destination {
        case entry(UUID?)
        case filter(InboxStatus, Bool, InboxGroup? = nil)
    }

    @Bindable var inbox: InboxModel
    var openQuickEntry: () -> Void
    var returnAction: ReturnAction?
    var detailReveal = 0
    @State private var query = ""
    @State private var selecting = false
    @State private var chosen = Set<UUID>()
    @State private var confirmation: [TraceEntry] = []
    @State private var showConfirmation = false
    @State private var linksRequest = 0
    @State private var pendingDestination: Destination?
    @State private var confirmDiscard = false
    @State private var detailPresented = false
    @State private var wide = false
    @State private var focusSearchOnAppear = false
    @State private var focusEditor = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 700 || geometry.size.height < 550
            VStack(alignment: .leading, spacing: 0) {
                if !compact {
                    TracePageHeader(title: "Входящие", subtitle: "Исходный текст сохраняется при преобразовании.",
                                    eyebrow: "Рабочий день") {
                        captureButton
                    }
                    .padding(.horizontal, 30)
                    .padding(.top, 24)
                }
                toolbar(compact: compact)
                    .padding(.horizontal, compact ? 12 : 30)
                    .padding(.top, compact ? 8 : 18)
                TraceRecordSplit(detailPresented: $detailPresented, hasDetail: inbox.selected != nil,
                                 accessibilityPrefix: "inbox", onBack: requestSearchFocus,
                                 find: showSearch, onCompactOpen: { focusEditor = true },
                                 onWidthClassChange: { wide = $0 }) {
                    entryList
                } detail: {
                    details
                }
            }
        }
        .traceSectionBackground()
        .onChange(of: inbox.selected?.id, initial: true) { _, id in
            detailPresented = id != nil
        }
        .onChange(of: inbox.status) { _, status in
            resetSelection()
            if status != .open { inbox.group = nil }
        }
        .onChange(of: inbox.items.map(\.id)) { _, ids in chosen.formIntersection(ids) }
        .onChange(of: query) { _, _ in chosen.formIntersection(visibleEntries.map(\.id)) }
        .confirmationDialog("Завершить выбранные записи?", isPresented: $showConfirmation) {
            Button("Завершить: \(confirmation.count)") {
                let entries = confirmation
                resetSelection()
                Task { await inbox.completeBatch(entries) }
            }
            Button("Отмена", role: .cancel) { confirmation = [] }
        } message: {
            Text("При ошибке Orbit остановится. Уже завершённые записи останутся завершёнными.")
        }
        .onChange(of: detailReveal) { _, _ in
            resetSelection()
            if inbox.selected != nil {
                searchFocused = false
                detailPresented = true
            }
        }
        .onChange(of: searchFocused) { _, focused in
            if focused { detailPresented = false }
        }
        .confirmationDialog("Уйти без сохранения изменений?", isPresented: $confirmDiscard) {
            Button("Отбросить изменения", role: .destructive) {
                if let pendingDestination { follow(pendingDestination) }
                pendingDestination = nil
            }
            Button("Остаться", role: .cancel) { pendingDestination = nil }
                .smokeRenderedLabel("inbox-stay")
        }
        .task { await inbox.refresh() }
    }

    private func toolbar(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                if let returnAction {
                    Button(returnAction.title, systemImage: "chevron.left", action: returnAction.action)
                        .help(returnAction.hint)
                        .accessibilityIdentifier(returnAction.identifier)
                        .smokeRenderedLabel(returnAction.identifier)
                }
                if compact {
                    Spacer(minLength: 0)
                    captureButton
                }
            }
            if !compact || !detailPresented || wide || selecting {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { filters }.fixedSize()
                    VStack(alignment: .leading, spacing: 6) {
                        ScrollView(.horizontal) {
                            HStack(spacing: 6) { statusButtons }.fixedSize()
                        }
                        .scrollIndicators(.automatic)
                        HStack(spacing: 6) { selectionButtons }
                    }
                }
            }
            if let notice = inbox.batchNotice {
                Text(notice).font(.caption).foregroundStyle(TraceTheme.muted)
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .disabled(inbox.batchBusy)
    }

    private var filters: some View {
        Group {
            statusButtons
            selectionButtons
        }
    }

    private var statusButtons: some View {
        Group {
            Button(inbox.nextCursor == nil && inbox.status == .open && inbox.group == nil ? "Все · \(inbox.items.count)" : "Все") {
                navigate(.filter(.open, inbox.privateScope))
            }
            .tint(inbox.status == .open && inbox.group == nil ? controlInk : TraceTheme.muted)
            Button("Неразобранные") {
                navigate(.filter(.open, inbox.privateScope, .unassigned))
            }
            .tint(inbox.group == .unassigned ? controlInk : TraceTheme.muted)
            Button("С вложениями") {
                navigate(.filter(.open, inbox.privateScope, .attachments))
            }
            .tint(inbox.group == .attachments ? controlInk : TraceTheme.muted)
            .smokeRenderedLabel("inbox-with-attachments")
            Button("Завершённые") {
                navigate(.filter(.completed, inbox.privateScope))
            }
            .tint(inbox.status == .completed ? controlInk : TraceTheme.muted)
        }
        .disabled(selecting)
    }

    private var selectionButtons: some View {
        Group {
            Button("Поиск записей", systemImage: "magnifyingglass", action: showSearch)
                .help("Поиск по загруженным записям (⌘F)")
            if selecting {
                Button("Завершить · \(chosen.count)") {
                    confirmation = visibleEntries.filter { chosen.contains($0.id) }
                    showConfirmation = true
                }
                .disabled(chosen.isEmpty || inbox.busy || inbox.hasChanges || inbox.resources.busy)
                Button("Отменить", action: resetSelection)
            } else if inbox.status == .open && !inbox.privateScope {
                Button("Выбрать несколько") {
                    selecting = true
                    detailPresented = false
                }
                    .disabled(inbox.busy || inbox.hasChanges || inbox.resources.busy || inbox.conflictingVersion != nil || visibleEntries.isEmpty)
            }
        }
    }

    private func resetSelection() {
        selecting = false
        chosen = []
        confirmation = []
    }

    private var captureButton: some View {
        Button("Заметка", systemImage: "plus", action: openQuickEntry)
            .traceAction(primary: true)
            .help("Новая запись (⌘N)")
    }

    private var visibleEntries: [TraceEntry] {
        inbox.items.filter { LocalListFilter.includes(query, values: [$0.body, $0.presentation.title]) }
    }

    private var listSelection: Binding<UUID?> {
        Binding(get: {
            !selecting && (wide || detailPresented) && visibleEntries.contains(where: { $0.id == inbox.selection }) ? inbox.selection : nil
        }, set: { value in
            if let value, !selecting { navigate(.entry(value)) }
        })
    }

    private var entryList: some View {
        VStack(spacing: 0) {
            TraceListSearch(query: $query, label: "Найти запись", identifier: "inbox-search",
                            focus: $searchFocused, submit: openSearchResult)
                .padding(TraceSpacing.related)
                .smokeRenderedLabel("inbox-search")
                .task(id: focusSearchOnAppear) {
                    guard focusSearchOnAppear else { return }
                    searchFocused = true
                    focusSearchOnAppear = false
                }
            Divider()
            if let selected = inbox.selected, !wide, !detailPresented, !selecting, !visibleEntries.contains(where: { $0.id == selected.id }) {
                Button(inbox.hasChanges ? "Продолжить редактирование" : "Открыть выбранную запись",
                       systemImage: "arrow.right", action: { navigate(.entry(selected.id)) })
                    .traceAction()
                    .accessibilityIdentifier("inbox-resume")
                    .smokeRenderedLabel("inbox-resume")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(TraceSpacing.related)
            }
            if let error = inbox.error {
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    TraceNotice(message: error)
                    Button("Загрузить снова") { Task { await inbox.refresh() } }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(TraceSpacing.related)
            }
            listContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if inbox.nextCursor != nil {
                Button("Загрузить ещё записи") { Task { await inbox.loadMore() } }
                    .disabled(inbox.busy)
                    .padding(TraceSpacing.related)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var listContent: some View {
        if !visibleEntries.isEmpty {
            List(selection: listSelection) {
                ForEach(visibleEntries) { entry in
                    HStack(spacing: 8) {
                        if selecting {
                            Toggle(isOn: Binding(get: { chosen.contains(entry.id) }, set: { checked in
                                if checked { chosen.insert(entry.id) } else { chosen.remove(entry.id) }
                            })) { Text(TraceMarkdown.summary(entry.body)) }
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text(TraceMarkdown.summary(entry.body)).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                            HStack(spacing: 5) {
                                if let project = inbox.resources.projects.first(where: { $0.id == entry.projectId }) {
                                    Text(project.title).lineLimit(1)
                                } else {
                                    Text(entry.presentation.title)
                                }
                                if let date = entry.creationDate {
                                    Text(date, format: .dateTime.day().month(.wide).locale(Locale(identifier: "ru_RU")))
                                }
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(TraceTheme.muted)
                        }
                        Spacer(minLength: 0)
                        if !selecting {
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                                .foregroundStyle(TraceTheme.muted).accessibilityHidden(true)
                        }
                    }
                    .padding(.vertical, 7)
                    .traceRecordRow()
                    .tag(entry.id)
                    .smokeRenderedLabel("inbox-row:" + entry.body)
                }
            }
            .traceRecordList()
        } else if inbox.error == nil {
            if inbox.busy && inbox.items.isEmpty && inbox.selected == nil && !inbox.batchBusy && !inbox.savingEdit {
                TraceSkeleton(label: "Загружаем записи").padding(TraceSpacing.panel)
            } else if inbox.busy {
                ProgressView("Загружаем записи…")
            } else if inbox.group == .attachments && !LocalListFilter.active(query) {
                ContentUnavailableView("Нет записей с вложениями", systemImage: "paperclip")
            } else if inbox.group == .unassigned && !LocalListFilter.active(query) {
                ContentUnavailableView("Нет неразобранных записей", systemImage: "tray")
            } else if LocalListFilter.active(query) {
                ContentUnavailableView {
                    Label("Ничего не найдено", systemImage: "magnifyingglass")
                } description: {
                    if inbox.nextCursor != nil { Text("Попробуйте другой запрос или загрузите ещё записи.") }
                } actions: {
                    Button("Очистить поиск") {
                        query = ""
                        searchFocused = true
                    }
                    .accessibilityIdentifier("inbox-search-clear")
                    .smokeRenderedLabel("inbox-search-clear")
                }
                .smokeRenderedLabel("inbox-search-empty")
            } else {
                ContentUnavailableView(inbox.status == .open ? "Нет входящих" : "Нет завершённых записей",
                                       systemImage: "tray")
            }
        } else {
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var details: some View {
        if selecting {
            ContentUnavailableView("Выберите записи", systemImage: "checklist",
                                   description: Text("Завершение применяется только к выбранным открытым записям."))
        } else if let entry = inbox.selected {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        TraceChoiceRow(spacing: TraceSpacing.related) {
                            Text(TraceMarkdown.plainTitle(entry.body, limit: 90) ?? entry.presentation.title)
                                .font(.system(size: wide ? 26 : 18, weight: .semibold))
                                .tracking(-0.5).lineLimit(2).accessibilityAddTraits(.isHeader)
                            if entry.doneAt != nil {
                                Label("Завершена", systemImage: "checkmark.circle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        entryContext(entry)
                        TraceMarkdownEditor(text: $inbox.editor.body, label: "Текст записи",
                                            minHeight: wide ? 150 : 110, focus: $focusEditor, accessibilityID: "inbox-entry-text",
                                            focusChanged: { focused in
                                                if focused { detailPresented = true }
                                            }, onEscape: wide ? nil : showSearch, showsToolbarLabels: wide)
                            .id(entry.id)
                            .disabled(inbox.busy)
                        if let latest = inbox.conflictingVersion {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Версия из хранилища").font(.headline)
                                ScrollView {
                                    Text(TraceMarkdown.summary(latest.body))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 95)
                                TraceChoiceRow {
                                    Button("Оставить мой текст") { inbox.chooseConflictVersion(keepDraft: true) }
                                    Button("Взять версию из базы") { inbox.chooseConflictVersion(keepDraft: false) }
                                }
                            }
                        }
                        if let error = inbox.editError {
                            TraceNotice(message: error)
                            if inbox.conflictingVersion == nil {
                                Button("Показать версию из базы") { Task { await inbox.reloadSelected() } }
                                    .disabled(inbox.busy)
                            }
                        }
                        Divider()
                        if entry.kind == "inbox" && !entry.isPrivate {
                            conversionActions
                        }
                        EntryLinksEditor(inbox: inbox, entry: entry, expansionRequest: linksRequest)
                            .id(entry.id)
                        Divider()
                        EntryAttachmentsView(resources: inbox.resources, entry: entry)
                    }
                    .tracePage(padding: wide ? TraceSpacing.section : TraceSpacing.compact)
                }
                Divider()
                editorActions(entry)
            }
        } else {
            ContentUnavailableView("Выберите запись", systemImage: "doc.text",
                                   description: Text("Откройте её из списка, чтобы прочитать или изменить."))
        }
    }

    private var conversionActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { conversionButtons }.fixedSize()
            Menu("Преобразовать…") { conversionButtons }.traceMenuAction()
        }
        .font(.system(size: 12, weight: .semibold))
        .disabled(inbox.busy || inbox.resources.busy)
    }

    private var conversionButtons: some View {
        Group {
            Button("Тип и связи…") { linksRequest += 1 }
            Button("Задача") { inbox.links?.changeKind("action") }
            Button("Ожидание") {
                inbox.links?.changeKind("waiting")
                linksRequest += 1
            }
            Button("Решение") { inbox.links?.changeKind("decision") }
            Button("Связать человека") { linksRequest += 1 }
        }
    }

    private func editorActions(_ entry: TraceEntry) -> some View {
        TraceChoiceRow {
            if let notice = saveStatus {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("inbox-save-status")
                    .smokeRenderedLabel(notice)
            }
            HStack {
                Button(entry.doneAt == nil ? "Завершить" : "Открыть снова") {
                    Task { await inbox.toggleCompleted() }
                }
                .traceAction()
                .disabled(inbox.busy || inbox.resources.busy || inbox.hasChanges)
                Button("Сохранить") { Task { await inbox.saveEdit() } }
                    .traceAction(primary: true)
                    .accessibilityIdentifier("inbox-entry-save")
                    .smokeRenderedLabel("Сохранить")
                    .disabled(inbox.busy || inbox.resources.busy || inbox.conflictingVersion != nil || !inbox.hasChanges || !inbox.editor.isValid)
            }
        }
        .frame(maxWidth: TraceSpacing.readingWidth, alignment: .trailing)
        .padding(.horizontal, wide ? TraceSpacing.section : TraceSpacing.compact)
        .padding(.vertical, TraceSpacing.related)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private func entryContext(_ entry: TraceEntry) -> some View {
        let due = focusDate(entry.dueAt)
        let follow = focusDate(entry.followUpAt)
        if due != nil || follow != nil {
            TraceChoiceRow {
                if let due {
                    Label("Срок: \(due.formatted(.dateTime.day().month().hour().minute()))", systemImage: "calendar")
                }
                if let follow {
                    Label("Напомнить: \(follow.formatted(.dateTime.day().month().hour().minute()))", systemImage: "bell")
                }
            }
            .font(.callout)
        }
    }

    private var saveStatus: String? {
        if inbox.savingEdit { return "Сохраняем изменения…" }
        if inbox.hasChanges { return "Есть несохранённые изменения" }
        if inbox.didSaveEdit { return "Изменения сохранены" }
        return nil
    }

    private func navigate(_ destination: Destination) {
        guard !selecting, !inbox.batchBusy else { return }
        switch destination {
        case .entry(let id) where id == inbox.selection:
            detailPresented = id != nil
            return
        case .filter(let status, let scope, let group) where status == inbox.status && scope == inbox.privateScope && group == inbox.group: return
        default: break
        }
        if inbox.hasChanges {
            pendingDestination = destination
            confirmDiscard = true
        } else {
            follow(destination)
        }
    }

    private func follow(_ destination: Destination) {
        switch destination {
        case .entry(let id):
            inbox.selection = id
            inbox.choose(id)
            detailPresented = inbox.selected != nil
        case .filter(let status, let scope, let group):
            inbox.group = group
            inbox.status = status
            inbox.privateScope = scope
            Task { await inbox.changeFilter() }
        }
    }

    private func requestSearchFocus() {
        focusEditor = false
        focusSearchOnAppear = true
    }

    private func showSearch() {
        detailPresented = false
        requestSearchFocus()
    }

    private func openSearchResult() {
        guard !selecting else { return }
        if let entry = visibleEntries.first {
            navigate(.entry(entry.id))
        }
    }
}
