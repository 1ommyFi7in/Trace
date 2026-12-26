import SwiftUI

struct DirectoryView: View {
    @Bindable var model: DirectoryModel
    var openEntry: (EntryDestination) -> Void
    var openPerson: (UUID) -> Void
    var startPersonMeeting: ((TracePerson) -> Void)? = nil
    var startProjectMeeting: ((TraceProject) -> Void)? = nil
    var startPreparedMeeting: ((TraceProject, String) -> Void)? = nil
    var detailReveal = 0
    @State private var draft = DirectoryDraft()
    @State private var draftID = UUID()
    @State private var noteID = UUID()
    @State private var note = ""
    @State private var noteVisible = false
    @State private var additionalVisible = false
    @State private var originalDraft = DirectoryDraft()
    @State private var confirmDiscard = false
    @State private var saving = false
    @State private var showEditor = false
    @State private var preparedMeeting: (TraceProject, String)?
    @State private var confirmArchive = false
    @State private var query = ""
    @State private var detailPresented = false
    @State private var wide = false
    @FocusState private var searchFocused: Bool
    @State private var focusSearchOnAppear = false

    private var visibleItems: [DirectoryItem] {
        model.items.filter { item in
            switch item {
            case .person(let person):
                return LocalListFilter.includes(query, values: [person.name, person.role])
            case .project(let project):
                return LocalListFilter.includes(query, values: [project.title, project.jiraKey ?? ""])
            }
        }
    }

    var body: some View {
        TraceRecordSplit(detailPresented: $detailPresented, hasDetail: model.selected != nil,
                         accessibilityPrefix: "directory", onBack: requestSearchFocus, find: showSearch,
                         onWidthClassChange: { wide = $0 }) {
            VStack(spacing: 0) {
                TraceListSearch(query: $query, label: model.kind == .people ? "Найти человека" : "Найти проект",
                                identifier: "directory-search", focus: $searchFocused, submit: {
                    if let first = visibleItems.first { choose(first.id) }
                })
                    .padding([.horizontal, .top], TraceSpacing.related)
                    .smokeRenderedLabel("directory-search")
                    .task(id: focusSearchOnAppear) {
                        guard focusSearchOnAppear else { return }
                        searchFocused = true
                        focusSearchOnAppear = false
                    }
                TraceChoiceRow {
                    Button(model.kind == .people ? "Добавить человека" : "Добавить проект", systemImage: "plus") {
                        edit(nil)
                    }
                    .traceAction()
                    .disabled(model.busy)
                    .smokeRenderedLabel("directory-add")
                    Toggle("С архивом", isOn: $model.showArchived)
                        .toggleStyle(.checkbox)
                        .accessibilityLabel("Показать архив")
                        .help("Показать архивные карточки")
                        .disabled(model.busy)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(TraceSpacing.related)
                Divider()
                if let error = model.error {
                    VStack(alignment: .leading, spacing: 6) {
                        TraceNotice(message: error)
                        Button("Повторить") { Task { await model.refresh() } }
                    }
                    .padding(10)
                }
                if visibleItems.isEmpty && !model.busy && model.error == nil {
                    if LocalListFilter.active(query) {
                        ContentUnavailableView {
                            Label("Ничего не найдено", systemImage: "magnifyingglass")
                        } actions: {
                            Button("Очистить поиск") { query = "" }
                        }
                    } else {
                        ContentUnavailableView {
                            Label(model.kind == .people ? "Список людей пуст" : "Список проектов пуст",
                                  systemImage: model.kind == .people ? "person.2" : "folder")
                        }
                    }
                } else {
                    List(selection: Binding(get: {
                        (wide || detailPresented) && visibleItems.contains(where: { $0.id == model.selected?.id })
                            ? model.selected?.id : nil
                    }, set: { id in
                        if let id { choose(id) }
                    })) {
                        ForEach(visibleItems) { item in
                            HStack(alignment: .center, spacing: TraceSpacing.related) {
                                DirectoryGlyph(item: item, size: 32)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title).font(.body.weight(.medium)).lineLimit(2)
                                    if case .person(let person) = item, !person.role.isEmpty {
                                        Text(person.role).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    } else if case .project(let project) = item {
                                        Text(ProjectState(rawValue: project.state)?.title ?? project.state)
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .traceRecordRow()
                            .tag(item.id)
                            .smokeRenderedLabel("directory-row:" + item.title)
                        }
                    }
                    .traceRecordList()
                }
                if model.cursor != nil {
                    Button("Показать ещё") { Task { await model.loadMore() } }
                        .disabled(model.busy)
                        .padding(8)
                }
            }
        } detail: {
            card
        }
        .traceSectionBackground()
        .onChange(of: model.selected?.id, initial: true) { _, id in
            detailPresented = id != nil
        }
        .onChange(of: detailReveal) { _, _ in
            if model.selected != nil {
                searchFocused = false
                detailPresented = true
            }
        }
        .onChange(of: searchFocused) { _, focused in
            if focused { detailPresented = false }
        }
        .task { await model.refresh() }
        .onChange(of: model.showArchived) { _, _ in Task { await model.refresh() } }
        .sheet(isPresented: $showEditor) {
            editor
        }
        .sheet(item: $model.materials, onDismiss: presentPreparedMeeting) { materials in
            ProjectMaterialsView(model: materials, canStartMeeting: startPreparedMeeting != nil,
                                 isCurrent: { model.materials === materials }) { text in
                guard model.materials === materials else { return }
                preparedMeeting = (materials.project, text)
                model.materials = nil
            }
        }
        .confirmationDialog("Переместить карточку в архив?", isPresented: $confirmArchive) {
            Button("Архивировать", role: .destructive) { Task { await model.archive() } }
        } message: {
            Text("Существующие записи и связи сохранятся.")
        }
    }

    @ViewBuilder private var card: some View {
        if let item = model.selected {
            ScrollView {
                VStack(alignment: .leading, spacing: TraceSpacing.related) {
                    HStack(alignment: .top, spacing: TraceSpacing.related) {
                        DirectoryGlyph(item: item, size: 40)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title)
                                .font(.title2.weight(.semibold))
                                .accessibilityAddTraits(.isHeader)
                                .fixedSize(horizontal: false, vertical: true)
                                .smokeRenderedLabel(item.title)
                            switch item {
                            case .person(let person):
                                if !person.role.isEmpty { Text(person.role).foregroundStyle(.secondary) }
                            case .project(let project):
                                Text(ProjectState(rawValue: project.state)?.title ?? project.state)
                                    .foregroundStyle(.secondary)
                                if let date = project.targetDate { LabeledContent("Срок", value: date) }
                                if let jira = project.jiraKey { Text(jira).textSelection(.enabled) }
                            }
                            if item.archived {
                                Label("В архиве", systemImage: "archivebox")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    TraceChoiceRow {
                        Button("Изменить", systemImage: "square.and.pencil") { edit(item) }
                            .traceAction()
                            .help("Изменить карточку")
                            .accessibilityLabel("Изменить карточку")
                            .smokeRenderedLabel("directory-edit")
                        if case .person(let person) = item, let startPersonMeeting, person.archivedAt == nil {
                            Button("Встреча 1:1…", systemImage: "person.2") { startPersonMeeting(person) }
                                .traceAction()
                                .help("Общая встреча 1:1")
                                .smokeRenderedLabel("directory-person-meeting")
                        }
                        if case .project(let project) = item, let startProjectMeeting,
                           project.archivedAt == nil, project.state == ProjectState.active.rawValue {
                            Button("Встреча по проекту…", systemImage: "person.3") { startProjectMeeting(project) }
                                .traceAction()
                                .smokeRenderedLabel("directory-project-meeting")
                        }
                        if !item.archived {
                            Menu("Действия", systemImage: "ellipsis.circle") {
                                Button("Переместить в архив", systemImage: "archivebox") { confirmArchive = true }
                            }
                        }
                    }
                    .disabled(model.busy)
                    Divider()
                    relatedControls
                    related
                    if model.relatedCursor != nil || model.memberCursor != nil {
                        Button("Показать ещё") { Task { await model.loadMoreRelated() } }
                            .disabled(model.busy)
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(TraceSpacing.section)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ContentUnavailableView("Выберите карточку", systemImage: "rectangle.stack")
        }
    }

    private var relatedControls: some View {
        HStack(spacing: TraceSpacing.inline) {
            ViewThatFits(in: .horizontal) {
                relatedPicker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                relatedPicker.pickerStyle(.menu)
            }
            if model.kind == .projects {
                Spacer(minLength: 0)
                Button("Подготовить…", systemImage: "doc.text") { model.prepareMaterials() }
                    .traceAction()
                    .disabled(model.busy)
                    .help("Подготовить повестку, отчёт или список блокеров")
                    .smokeRenderedLabel("project-materials")
            }
        }
    }

    private var relatedPicker: some View {
        Picker("Связи", selection: Binding(get: { model.tab }, set: { tab in
            Task { await model.changeTab(tab) }
        })) {
            ForEach(model.tabs) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .disabled(model.busy)
    }

    @ViewBuilder private var related: some View {
        if model.tab == .summary {
            ProjectSummaryView(model: model, openEntry: openEntry)
                .id(model.selected?.id)
        } else if let error = model.relatedError {
            TraceNotice(message: error)
            Button("Повторить") { Task { await model.refresh() } }
        } else if model.tab == .members, !model.members.isEmpty {
            ForEach(model.members) { person in
                Button {
                    openPerson(person.id)
                } label: {
                    HStack {
                        Label(person.name, systemImage: "person")
                        Spacer()
                        if person.archivedAt != nil { Text("Архив").foregroundStyle(.secondary) }
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } else if !model.linkedEntries.isEmpty {
            ForEach(model.linkedEntries) { entry in
                Button {
                    openEntry(EntryDestination(entry))
                } label: {
                    HStack {
                        Image(systemName: entry.doneAt == nil ? "doc.text" : "checkmark.circle")
                            .foregroundStyle(.secondary)
                        Text(TraceMarkdown.summary(entry.body)).lineLimit(2).smokeRenderedLabel(entry.body)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } else if model.busy {
            ProgressView().controlSize(.small)
        } else {
            Text("Пока ничего нет")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(draft.id == nil ? (model.kind == .people ? "Новый человек" : "Новый проект") : "Изменить карточку")
                .font(.title2.weight(.semibold))
            Form {
                TextField(model.kind == .people ? "Имя" : "Название", text: $draft.title)
                if draft.id == nil {
                    DisclosureGroup("Дополнительно", isExpanded: $additionalVisible) { additionalFields }
                        .accessibilityIdentifier("directory-additional")
                        .smokeRenderedLabel("directory-additional")
                } else {
                    additionalFields
                }
            }
            .frame(minHeight: compactForm ? 85 : 150, idealHeight: compactForm ? 95 : model.kind == .projects ? 240 : 170)
            .disabled(saving || model.linkedNotePending)
            if draft.id == nil {
                if model.linkedNotePending {
                    VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                        Text("Заметка к карточке").font(.headline)
                        ScrollView { Text(verbatim: note).textSelection(.enabled) }
                            .frame(maxHeight: 100)
                    }
                    .tracePanel()
                } else if noteVisible {
                    TraceMarkdownEditor(text: $note, label: "Заметка к карточке", minHeight: 90,
                                        compact: true, accessibilityID: "directory-note")
                        .disabled(saving)
                } else {
                    Button("Добавить заметку", systemImage: "doc.badge.plus") { noteVisible = true }
                        .traceAction()
                        .smokeRenderedLabel("directory-note-toggle")
                }
            }
            if let error = model.formError {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(model.linkedNotePending ? "Закрыть без повтора" : "Отмена", action: cancelEditing)
                    .keyboardShortcut(.cancelAction)
                    .smokeRenderedLabel("directory-cancel")
                    .disabled(saving)
                Button(model.linkedNotePending ? "Повторить заметку" : "Сохранить") {
                    guard !saving else { return }
                    saving = true
                    let submittedDraft = draft
                    let submittedNote = note
                    Task {
                        let saved = await model.save(submittedDraft, newID: draftID, note: submittedNote, noteID: noteID)
                        saving = false
                        if saved { showEditor = false }
                    }
                }
                .traceAction(primary: true)
                .disabled(model.busy || saving || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .smokeRenderedLabel("directory-save")
            }
        }
        .padding(TraceSpacing.section)
        .frame(minWidth: 470)
        .interactiveDismissDisabled(saving || model.linkedNotePending || draft != originalDraft || !note.isEmpty)
        .confirmationDialog(model.linkedNotePending ? "Закрыть форму без повтора заметки?" : "Удалить черновик?",
                            isPresented: $confirmDiscard) {
            Button(model.linkedNotePending ? "Закрыть без повтора" : "Удалить черновик", role: .destructive) {
                model.discardLinkedNote(for: draftID)
                showEditor = false
            }
            Button("Продолжить", role: .cancel) {}
        } message: {
            if model.linkedNotePending {
                Text("Карточка сохранена. Если хранилище приняло заметку, она останется в карточке.")
            }
        }
        .task(id: additionalVisible) {
            if model.kind == .projects && !compactForm { await model.loadLeads() }
        }
    }

    private var compactForm: Bool { draft.id == nil && !additionalVisible }

    @ViewBuilder private var additionalFields: some View {
        if model.kind == .people {
            TextField("Роль", text: $draft.role)
        } else {
            Picker("Статус", selection: $draft.state) {
                ForEach(ProjectState.allCases) { Text($0.title).tag($0) }
            }
            Picker("Ведущий", selection: $draft.lead) {
                Text("Без ведущего").tag(UUID?.none)
                ForEach(model.leadOptions.filter { $0.archivedAt == nil || $0.id == draft.lead }) { person in
                    Text(person.pickerLabel(in: model.leadOptions))
                        .tag(Optional(person.id))
                }
                if let lead = draft.lead, !model.leadOptions.contains(where: { $0.id == lead }) {
                    Text("Текущий ведущий").tag(Optional(lead))
                }
            }
            if model.leadCursor != nil {
                Button("Загрузить ещё людей") { Task { await model.loadLeads(append: true) } }
                    .disabled(model.busy)
            }
            TextField("Ключ Jira", text: $draft.jira)
            TextField("Срок", text: $draft.targetDate, prompt: Text("ГГГГ-ММ-ДД"))
        }
    }

    private func cancelEditing() {
        if model.linkedNotePending || draft != originalDraft || !note.isEmpty { confirmDiscard = true }
        else { showEditor = false }
    }

    private func presentPreparedMeeting() {
        guard let (project, text) = preparedMeeting else { return }
        preparedMeeting = nil
        guard model.selected?.id == project.id else { return }
        startPreparedMeeting?(project, text)
    }

    private func choose(_ id: UUID) {
        guard !model.busy else { return }
        detailPresented = true
        if id != model.selected?.id { Task { await model.choose(id) } }
    }

    private func requestSearchFocus() { focusSearchOnAppear = true }

    private func showSearch() {
        detailPresented = false
        requestSearchFocus()
    }

    private func edit(_ item: DirectoryItem?) {
        model.prepareForm()
        draft = item.map(DirectoryDraft.init) ?? DirectoryDraft()
        originalDraft = draft
        draftID = UUID()
        noteID = UUID()
        note = ""
        noteVisible = false
        additionalVisible = false
        showEditor = true
    }
}

private struct DirectoryGlyph: View {
    let item: DirectoryItem
    let size: CGFloat
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        switch item {
        case .person(let person):
            let initials = person.name.split(whereSeparator: \.isWhitespace).prefix(2)
                .compactMap(\.first).map(String.init).joined().uppercased()
            Text(initials)
                .font(.system(size: size * 0.35, weight: .semibold))
                .foregroundStyle(prominence == .increased ? Color.primary : tint)
                .frame(width: size, height: size)
                .background(tint.opacity(0.15), in: Circle())
                .accessibilityHidden(true)
        case .project:
            TraceGlyph(symbol: "folder.fill", tint: item.archived ? .secondary : .teal, size: size)
        }
    }

    private var tint: Color {
        if item.archived { return .secondary }
        let colors: [Color] = [.indigo, .purple, .teal, .blue, .pink]
        return colors[Int(item.id.uuid.0) % colors.count]
    }
}
