import SwiftUI

struct OfflineWorkspaceView: View {
    let model: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var base: OfflineItem?
    @State private var creating: String?
    @State private var editorScope: ReminderScope?
    @State private var bindingScope: ReminderScope?
    @State private var draft = OfflineValues()
    @State private var editorID = UUID()
    @State private var focusEditor = false
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var error: String?
    @State private var next: Destination?
    @State private var confirmBinding = false
    @State private var discard: OfflineItem?
    @FocusState private var searchFocused: Bool

    private enum Destination { case create(String), select(UUID), close }
    private enum Filter: Hashable { case all, pending, conflicts }
    private var store: OfflineWorkspace { model.offline }
    private var dirty: Bool { draft != (base?.values ?? OfflineValues()) }
    private var latest: OfflineItem? {
        guard let base else { return creating == nil ? store.items.first : nil }
        return store.items.first { $0.id == base.id }
    }
    private var stale: Bool {
        guard base != nil, dirty else { return false }
        return latest?.values != base?.values || latest?.conflict != nil
    }
    private var canSave: Bool { dirty && draft.valid }
    private var rows: [OfflineItem] {
        store.items.filter { item in
            if filter == .pending && !item.pending { return false }
            if filter == .conflicts && item.conflict == nil { return false }
            return LocalListFilter.includes(query, values: [item.values.body, item.conflict?.remote?.body ?? ""])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            header
            if let issue = error ?? store.storageError {
                TraceNotice(message: issue).smokeRenderedLabel("offline-error")
            } else if store.needsBinding {
                Text("На этом Mac есть записи без привязки. Выберите «Привязать», чтобы перенести их в подключённую базу.")
                    .foregroundStyle(TraceTheme.warning)
            } else if !store.hasScope {
                Text("Можно работать без базы. После первого подключения привяжите локальные записи к рабочему пространству.")
                    .foregroundStyle(TraceTheme.muted)
            } else if store.otherPendingCount > 0 {
                Text("В другой базе остались правки (\(store.otherPendingCount)). Для обмена вернитесь к ней.")
                    .font(.callout).foregroundStyle(TraceTheme.muted)
            } else if let message = store.message {
                Text(message).font(.callout).foregroundStyle(TraceTheme.muted)
            }
            GeometryReader { area in
                HStack(alignment: .top, spacing: TraceSpacing.related) {
                    sidebar.frame(width: min(320, max(250, area.size.width * 0.37)))
                    Group {
                        if let base, let conflict = base.conflict, !dirty {
                            comparison(base, remote: conflict.remote)
                        } else if let kind = creating ?? base?.kind {
                            editor(kind)
                        } else {
                            ContentUnavailableView("Нет записей", systemImage: "tray",
                                                   description: Text("Создайте входящую запись или задачу."))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .tracePanel(padding: TraceSpacing.related)
                }
            }
        }
        .padding(TraceSpacing.panel)
        .frame(minWidth: 650, minHeight: 460)
        .environment(\.timeZone, model.focus.calendarZone)
        .interactiveDismissDisabled(dirty)
        .onChange(of: latest, initial: true) { refreshSelection() }
        .onChange(of: dirty) {
            store.editingDraft = dirty
            refreshSelection()
        }
        .onChange(of: store.scope) { if !dirty { edit(store.items.first) } }
        .onDisappear { store.editingDraft = false }
        .confirmationDialog("Сохранить правки на этом Mac?", isPresented: Binding(
            get: { next != nil }, set: { if !$0 { next = nil } }
        ), presenting: next) { target in
            if canSave {
                Button(stale ? "Сохранить отдельную копию" : "Сохранить") {
                    if save() { move(target) }
                }
            }
            Button("Отбросить правки", role: .destructive) { move(target) }
            Button("Продолжить редактирование", role: .cancel) {}
        }
        .confirmationDialog("Привязать локальные записи к этой базе?", isPresented: $confirmBinding) {
            Button("Привязать") {
                if let scope = bindingScope { Task { await model.bindOffline(to: scope) } }
            }.smokeRenderedLabel("offline-confirm-bind")
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Записи станут общими в базе «\(bindingScope?.database ?? "Trace")».")
        }
        .confirmationDialog("Отказаться от локальной записи?", isPresented: Binding(
            get: { discard != nil }, set: { if !$0 { discard = nil } }
        ), presenting: discard) { item in
            Button("Отказаться", role: .destructive) { resolve(item, .remote) }
            Button("Отмена", role: .cancel) {}
        }
    }

    private var header: some View {
        HStack(spacing: TraceSpacing.inline) {
            TraceGlyph(symbol: "internaldrive", tint: TraceTheme.accent, size: 38)
            VStack(alignment: .leading, spacing: 3) {
                Text("Офлайн · общие записи").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                HStack(spacing: 5) {
                    Text(store.isPaused ? "На паузе" : store.isConnected ? "База подключена" : "Без подключения")
                    if let date = store.lastSync {
                        Text("· \(date, style: .relative) назад").help("Последняя синхронизация")
                    }
                }
                .font(.caption).foregroundStyle(TraceTheme.muted)
            }
            Spacer(minLength: 0)
            if store.isSyncing {
                ProgressView().controlSize(.small).accessibilityLabel("Синхронизация")
            } else if store.needsBinding {
                Button("Привязать…") {
                    bindingScope = store.connectedScope
                    confirmBinding = true
                }
                .traceAction(primary: true).disabled(dirty)
                    .smokeRenderedLabel("offline-bind")
            } else {
                if !store.isPaused {
                    Button("Приостановить", systemImage: "pause") { store.pause() }
                        .labelStyle(.iconOnly).traceAction().help("Приостановить синхронизацию")
                        .smokeRenderedLabel("offline-pause")
                }
                Button(store.isPaused ? "Продолжить" : store.isConnected ? "Синхронизировать" : "Подключить",
                       systemImage: "arrow.triangle.2.circlepath") { Task { await model.syncOffline() } }
                    .traceAction(primary: true).smokeRenderedLabel("offline-sync")
            }
            Button("Закрыть") { request(.close) }.keyboardShortcut(.cancelAction).smokeRenderedLabel("offline-close")
        }
    }

    private var filters: some View {
        Picker("Показать", selection: $filter) {
            Text("Все").tag(Filter.all)
            Text("Ждут \(store.pendingCount)").tag(Filter.pending)
            Text("Конфликты \(store.conflictCount)").tag(Filter.conflicts)
        }
        .labelsHidden().controlSize(.small)
    }

    private var sidebar: some View {
        let visible = rows
        return VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack {
                Button("Входящая", systemImage: "plus") { request(.create("inbox")) }
                    .traceAction().keyboardShortcut("n").smokeRenderedLabel("offline-new")
                Button("Задача", systemImage: "plus") { request(.create("action")) }
                    .traceAction().smokeRenderedLabel("offline-new-task")
            }
            TraceListSearch(query: $query, label: "Искать на этом Mac", identifier: "offline-search", focus: $searchFocused)
            ViewThatFits(in: .horizontal) {
                filters.pickerStyle(.segmented).fixedSize()
                filters.pickerStyle(.menu)
            }
            .smokeRenderedLabel("offline-pending:\(store.pendingCount)")
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(visible) { row($0) }
                    if visible.isEmpty {
                        Text("Записей нет").foregroundStyle(TraceTheme.muted).padding()
                    }
                }
                .padding(4)
            }
            .traceSurface()
        }
    }

    private func row(_ item: OfflineItem) -> some View {
        let kind = EntryPresentation.presentation(item.kind)
        let active = base?.id == item.id
        return Button { if !active { request(.select(item.id)) } } label: {
            HStack(alignment: .top, spacing: TraceSpacing.inline) {
                Image(systemName: item.values.completed ? "checkmark.circle.fill" : kind.symbol)
                    .foregroundStyle(item.values.completed ? TraceTheme.ocean : kind.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text(TraceMarkdown.plainTitle(item.values.body, limit: 150) ?? kind.title)
                        .font(.body.weight(.medium)).lineLimit(2)
                    Text(item.conflict != nil ? "Конфликт" : item.pending ? "Ждёт отправки" : kind.title)
                        .font(.caption).foregroundStyle(item.conflict != nil ? TraceTheme.danger : TraceTheme.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(TraceSpacing.inline).traceSelection(selected: active).contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: TraceTheme.accent))
        .accessibilityAddTraits(active ? .isSelected : [])
        .smokeRenderedLabel("offline-row:" + item.id.uuidString)
    }

    private func editor(_ kind: String) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            HStack {
                Text(creating == nil ? EntryPresentation.presentation(kind).title : kind == "action" ? "Новая задача" : "Новая входящая")
                    .font(.headline).smokeRenderedLabel(base.map { "offline-selected:" + $0.id.uuidString })
                Spacer()
                if dirty { Text("Не сохранено").font(.caption).foregroundStyle(TraceTheme.warning) }
            }
            if stale { TraceNotice(message: "Запись изменилась. Сохраните черновик отдельной входящей записью.") }
            if !draft.body.isEmpty && !draft.valid { TraceNotice(message: "Нужен непустой текст до 16 КиБ без нулевых байтов.") }
            TraceMarkdownEditor(text: $draft.body, label: "Текст записи", minHeight: 75, compact: true,
                                focus: $focusEditor, accessibilityID: "offline-body", placeholder: "Текст в Markdown")
                .id(editorID).smokeRenderedLabel("offline-body")
            HStack {
                Toggle("Срок", isOn: Binding(get: { draft.dueAt != nil }, set: { draft.dueAt = $0 ? Date() : nil }))
                    .smokeRenderedLabel("offline-due")
                if let date = Binding($draft.dueAt) { DatePicker("Срок", selection: date).labelsHidden() }
            }
            HStack {
                Toggle("Выполнено", isOn: $draft.completed).smokeRenderedLabel("offline-completed")
                Spacer(minLength: 0)
                Button(stale ? "Сохранить копию" : "Сохранить") { _ = save() }
                    .traceAction(primary: true).keyboardShortcut("s").disabled(!canSave)
                    .smokeRenderedLabel("offline-save")
            }
        }
    }

    private func comparison(_ item: OfflineItem, remote: OfflineValues?) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Label("Конфликт изменений", systemImage: "exclamationmark.triangle")
                .font(.headline).foregroundStyle(TraceTheme.danger).smokeRenderedLabel("offline-conflict")
            ScrollView {
                VStack(alignment: .leading, spacing: TraceSpacing.related) {
                    version("На этом Mac", item.values)
                    Divider()
                    if let remote { version("В базе", remote) }
                    else { Text("Оригинал недоступен. Можно оставить отдельную входящую запись.") }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if remote != nil {
                HStack {
                    Button("Оставить мою") { resolve(item, .local) }.traceAction().smokeRenderedLabel("offline-local")
                    Button("Взять из базы") { resolve(item, .remote) }.traceAction().smokeRenderedLabel("offline-remote")
                }
            } else {
                Button("Отказаться от локальной", role: .destructive) { discard = item }.smokeRenderedLabel("offline-remote")
            }
            Button("Сохранить мою отдельной копией") { resolve(item, .copy) }
                .traceAction(primary: true).smokeRenderedLabel("offline-copy")
        }
    }

    private func version(_ title: String, _ values: OfflineValues) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(verbatim: values.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(values.completed ? "Выполнено" : "Открыто")
                if let date = values.dueAt { Text(date, format: .dateTime.day().month().year().hour().minute()) }
                else { Text("Без срока") }
            }
            .font(.callout).foregroundStyle(TraceTheme.muted)
        }
    }

    private func request(_ target: Destination) { if dirty { next = target } else { move(target) } }

    private func refreshSelection() {
        guard !dirty, creating == nil else { return }
        let item = latest ?? store.items.first
        if item?.id != base?.id || item?.values != base?.values { edit(item) }
        else { base = item }
    }

    private func move(_ target: Destination) {
        switch target {
        case .close: dismiss()
        case .select(let id): edit(store.items.first { $0.id == id })
        case .create(let kind): edit(nil, new: kind)
        }
    }

    private func edit(_ item: OfflineItem?, new: String? = nil) {
        editorScope = store.scope
        base = item
        creating = new
        draft = item?.values ?? OfflineValues()
        editorID = UUID()
        focusEditor = new != nil
        error = nil
    }

    private func save() -> Bool {
        do {
            let id = try store.save(id: stale ? nil : base?.id, kind: stale ? "inbox" : (creating ?? base?.kind ?? "inbox"), values: draft, in: editorScope)
            edit(store.items.first { $0.id == id })
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func resolve(_ item: OfflineItem, _ choice: OfflineChoice) {
        guard latest == item else { return }
        do {
            let id = try store.resolve(id: item.id, choice: choice)
            edit(store.items.first { $0.id == id } ?? store.items.first)
        } catch { self.error = error.localizedDescription }
    }
}
