import SwiftUI

struct InboxView: View {
    struct ReturnAction {
        let title: String
        let hint: String
        let identifier: String
        let action: () -> Void
    }

    private enum Destination {
        case entry(UUID?)
        case filter(InboxStatus, Bool)
    }

    @Bindable var inbox: InboxModel
    var openQuickEntry: () -> Void
    var returnAction: ReturnAction?
    var detailReveal = 0
    @State private var query = ""
    @State private var pendingDestination: Destination?
    @State private var confirmDiscard = false
    @State private var detailPresented = false
    @State private var wide = false
    @State private var focusSearchOnAppear = false
    @State private var focusEditor = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: TraceSpacing.related) {
                if let returnAction {
                    Button(returnAction.title, systemImage: "chevron.left", action: returnAction.action)
                        .help(returnAction.hint)
                        .accessibilityIdentifier(returnAction.identifier)
                        .smokeRenderedLabel(returnAction.identifier)
                }
                Picker("Статус", selection: Binding(
                    get: { inbox.status },
                    set: { navigate(.filter($0, inbox.privateScope)) }
                )) {
                    ForEach(InboxStatus.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 235)

                Spacer(minLength: 4)
                ViewThatFits(in: .horizontal) {
                    captureButton.fixedSize()
                    captureButton.labelStyle(.iconOnly)
                }
            }
            .padding(.horizontal, TraceSpacing.panel)
            .padding(.top, TraceSpacing.related)
            TraceRecordSplit(detailPresented: $detailPresented, hasDetail: inbox.selected != nil,
                             accessibilityPrefix: "inbox", onBack: requestSearchFocus,
                             find: showSearch, onCompactOpen: { focusEditor = true },
                             onWidthClassChange: { wide = $0 }) {
                entryList
            } detail: {
                details
            }
        }
        .traceSectionBackground()
        .onChange(of: inbox.selected?.id, initial: true) { _, id in
            detailPresented = id != nil
        }
        .onChange(of: detailReveal) { _, _ in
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

    private var captureButton: some View {
        Button("Новая запись", systemImage: "square.and.pencil", action: openQuickEntry)
            .traceAction(primary: true)
            .help("Новая запись (⌘N)")
    }

    private var visibleEntries: [TraceEntry] {
        inbox.items.filter { LocalListFilter.includes(query, values: [$0.body, $0.presentation.title]) }
    }

    private var listSelection: Binding<UUID?> {
        Binding(get: {
            (wide || detailPresented) && visibleEntries.contains(where: { $0.id == inbox.selection }) ? inbox.selection : nil
        }, set: { value in
            if let value { navigate(.entry(value)) }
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
            if let selected = inbox.selected, !wide, !detailPresented, !visibleEntries.contains(where: { $0.id == selected.id }) {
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
                    HStack(alignment: .center, spacing: TraceSpacing.related) {
                        TraceGlyph(symbol: entry.presentation.symbol, tint: entry.presentation.tint)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(TraceMarkdown.summary(entry.body)).font(.body.weight(.medium)).lineLimit(2)
                            HStack(spacing: 5) {
                                Text(entry.presentation.title)
                                if let date = entry.creationDate {
                                    Text(date, format: .dateTime.day().month(.abbreviated))
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .traceRecordRow()
                    .tag(entry.id)
                    .smokeRenderedLabel("inbox-row:" + entry.body)
                }
            }
            .traceRecordList()
        } else if inbox.error == nil {
            if inbox.busy {
                ProgressView("Загружаем записи…")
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
        if let entry = inbox.selected {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        TraceChoiceRow(spacing: TraceSpacing.related) {
                            TraceSectionHeading(entry.presentation.title, symbol: entry.presentation.symbol,
                                                tint: entry.presentation.tint)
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
                                            }, onEscape: wide ? nil : showSearch)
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
                        EntryLinksEditor(inbox: inbox, entry: entry)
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
        switch destination {
        case .entry(let id) where id == inbox.selection:
            detailPresented = id != nil
            return
        case .filter(let status, let scope) where status == inbox.status && scope == inbox.privateScope: return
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
        case .filter(let status, let scope):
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
        if let entry = visibleEntries.first {
            navigate(.entry(entry.id))
        }
    }
}
