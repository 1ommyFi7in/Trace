import SwiftUI

struct InboxView: View {
    private enum Destination {
        case entry(UUID?)
        case filter(InboxStatus, Bool)
    }

    @Bindable var inbox: InboxModel
    var openQuickEntry: () -> Void
    var returnToOverview: (() -> Void)? = nil
    @State private var query = ""
    @State private var pendingDestination: Destination?
    @State private var confirmDiscard = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: TraceSpacing.related) {
                if let returnToOverview {
                    Button("В обзор", systemImage: "chevron.left", action: returnToOverview)
                        .help("Вернуться в обзор. Черновик останется в редакторе.")
                        .smokeRenderedLabel("inbox-return")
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
            .padding(TraceSpacing.related)
            .background(TraceTheme.paper)
            Divider()
            TraceRecordSplit {
                entryList
            } detail: {
                details
            }
        }
        .traceSectionBackground(.blue)
        .confirmationDialog("Уйти без сохранения изменений?", isPresented: $confirmDiscard) {
            Button("Отбросить изменения", role: .destructive) {
                if let pendingDestination { follow(pendingDestination) }
                pendingDestination = nil
            }
            Button("Остаться", role: .cancel) { pendingDestination = nil }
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
            visibleEntries.contains(where: { $0.id == inbox.selection }) ? inbox.selection : nil
        }, set: { value in
            if value == nil && LocalListFilter.active(query) { return }
            navigate(.entry(value))
        })
    }

    private var entryList: some View {
        VStack(spacing: 0) {
            TraceListSearch(query: $query, label: "Найти запись", identifier: "inbox-search")
                .padding(TraceSpacing.related)
            Divider()
            if let error = inbox.error {
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    TraceNotice(message: error)
                    Button("Загрузить снова") { Task { await inbox.refresh() } }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(TraceSpacing.related)
            }
            if visibleEntries.isEmpty && inbox.error == nil {
                if inbox.busy {
                    ProgressView("Загружаем записи…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if LocalListFilter.active(query) {
                    ContentUnavailableView {
                        Label("Ничего не найдено", systemImage: "magnifyingglass")
                    } description: {
                        Text("Измените запрос или загрузите ещё записи.")
                    } actions: {
                        Button("Очистить поиск") { query = "" }
                    }
                } else if inbox.items.isEmpty {
                    ContentUnavailableView {
                        Label(inbox.status == .open ? "Нет входящих" : "Нет завершённых записей", systemImage: "tray")
                    } description: {
                        if inbox.status == .open { Text("Начните с короткой записи.") }
                    }
                }
            } else if !visibleEntries.isEmpty {
                List(selection: listSelection) {
                    ForEach(visibleEntries) { entry in
                        HStack(alignment: .top, spacing: TraceSpacing.inline) {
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
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .tag(entry.id)
                        .smokeRenderedLabel("inbox-row:" + entry.body)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
            if inbox.nextCursor != nil {
                Button("Загрузить ещё записи") { Task { await inbox.loadMore() } }
                    .disabled(inbox.busy)
                    .padding(TraceSpacing.related)
            }
        }
        .background(TraceTheme.paper)
    }

    @ViewBuilder private var details: some View {
        if let entry = inbox.selected {
            ScrollView {
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                HStack {
                    TraceSectionHeading("Запись", symbol: entry.presentation.symbol, tint: entry.presentation.tint)
                    Spacer()
                    if entry.doneAt != nil {
                        Label("Завершена", systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                entryContext(entry)
                TraceMarkdownEditor(text: $inbox.editor.body, label: "Текст записи",
                                    minHeight: 106, accessibilityID: "inbox-entry-text")
                    .id(entry.id)
                    .disabled(inbox.busy)
                EntryLinksEditor(inbox: inbox, entry: entry)
                    .tracePanel()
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
                TraceChoiceRow {
                    Button(entry.doneAt == nil ? "Завершить" : "Открыть снова") {
                        Task { await inbox.toggleCompleted() }
                    }
                    .traceAction()
                    .disabled(inbox.busy || inbox.resources.busy || inbox.hasChanges)
                    Button("Сохранить") { Task { await inbox.saveEdit() } }
                        .traceAction(primary: true)
                        .controlSize(.large)
                        .accessibilityIdentifier("inbox-entry-save")
                        .smokeRenderedLabel("Сохранить")
                        .disabled(inbox.busy || inbox.resources.busy || inbox.conflictingVersion != nil || !inbox.hasChanges || !inbox.editor.isValid)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                if let notice = saveStatus {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("inbox-save-status")
                        .smokeRenderedLabel(notice)
                }
                EntryAttachmentsView(resources: inbox.resources, entry: entry)
                    .tracePanel()
            }
            .padding(TraceSpacing.section)
            }
        } else {
            ContentUnavailableView("Выберите запись", systemImage: "doc.text",
                                   description: Text("Откройте её из списка, чтобы прочитать или изменить."))
        }
    }

    @ViewBuilder private func entryContext(_ entry: TraceEntry) -> some View {
        TraceChoiceRow {
            Label(entry.presentation.title, systemImage: entry.presentation.symbol)
                .foregroundStyle(entry.presentation.tint)
            if let due = focusDate(entry.dueAt) {
                Label("Срок: \(due.formatted(.dateTime.day().month().hour().minute()))", systemImage: "calendar")
            }
            if let follow = focusDate(entry.followUpAt) {
                Label("Напомнить: \(follow.formatted(.dateTime.day().month().hour().minute()))", systemImage: "bell")
            }
        }
        .font(.callout)
    }

    private var saveStatus: String? {
        if inbox.savingEdit { return "Сохраняем изменения…" }
        if inbox.hasChanges { return "Есть несохранённые изменения" }
        if inbox.didSaveEdit { return "Изменения сохранены" }
        return nil
    }

    private func navigate(_ destination: Destination) {
        switch destination {
        case .entry(let id) where id == inbox.selection: return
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
        case .filter(let status, let scope):
            inbox.status = status
            inbox.privateScope = scope
            Task { await inbox.changeFilter() }
        }
    }
}
