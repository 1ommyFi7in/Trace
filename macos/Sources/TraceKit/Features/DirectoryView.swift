import SwiftUI

struct DirectoryView: View {
    @Bindable var model: DirectoryModel
    var openEntry: (EntryDestination) -> Void
    var openPerson: (UUID) -> Void
    var startPersonMeeting: ((TracePerson) -> Void)? = nil
    var preparePersonMeeting: ((TracePerson) -> Void)? = nil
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
    @State private var selection = DirectoryFilters()
    private let pageWidth: CGFloat = 1080
    @State private var detailPresented = false
    @State private var wide = false
    @FocusState private var searchFocused: Bool
    @State private var focusSearchOnAppear = false

    private var visibleItems: [DirectoryItem] {
        model.items.filter(selection.matches)
    }

    private func choices(_ field: KeyPath<TracePerson, String>, selected: String) -> [String] {
        var names = Set(model.items.compactMap { item -> String? in
            guard case .person(let person) = item else { return nil }
            return person[keyPath: field]
        })
        names.insert(selected)
        names.remove("")
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    @ViewBuilder private var teamFilter: some View {
        let teams = choices(\.team, selected: selection.team)
        if !teams.isEmpty {
            ViewThatFits(in: .horizontal) {
                if teams.count <= 4 {
                    HStack(spacing: TraceSpacing.inline) {
                        teamButton("", title: "Все команды")
                        ForEach(teams, id: \.self) { team in
                            teamButton(team, title: team)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                Picker("Команда", selection: $selection.team) {
                    Text("Все команды").tag("")
                    ForEach(teams, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .frame(minWidth: 128, maxWidth: 200)
                .smokeRenderedLabel("directory-team-picker")
            }
        }
    }

    private func teamButton(_ team: String, title: String) -> some View {
        let selected = selection.team == team
        return Button(title) { selection.team = team }
            .traceAction(primary: selected)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .smokeRenderedLabel("directory-team:" + (team.isEmpty ? "all" : team))
    }

    var body: some View {
        GeometryReader { geometry in
            let page = geometry.size.width >= pageWidth
            TraceRecordSplit(detailPresented: $detailPresented, hasDetail: model.selected != nil,
                             accessibilityPrefix: "directory", onBack: requestSearchFocus,
                             onWidthClassChange: { wide = $0 }, pageLayoutWidth: pageWidth) {
                records(page: page)
            } detail: {
                GeometryReader { size in
                    card(compact: size.size.width < 510, page: page)
                }
            }
        }
        .traceSectionBackground()
        .onKeyPress("f", phases: .down) { key in
            guard key.modifiers == .command, !wide, detailPresented else { return .ignored }
            detailPresented = false
            requestSearchFocus()
            return .handled
        }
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

    private func records(page: Bool) -> some View {
        VStack(alignment: .leading, spacing: page ? TraceSpacing.panel : 0) {
            if page {
                TracePageHeader(title: model.kind == .people ? "Люди" : "Проекты",
                                subtitle: model.kind == .people
                                    ? "Команды, встречи 1:1 и открытые договорённости."
                                    : "Сроки, открытые вопросы и участники проектов.",
                                eyebrow: "Контекст") {
                    createButton
                }
            }
            filters(page: page)
                .padding(page ? 0 : TraceSpacing.related)
            if !page { Divider() }
            if let error = model.error {
                VStack(alignment: .leading, spacing: 6) {
                    TraceNotice(message: error)
                    Button("Повторить") { Task { await model.refresh() } }
                }
                .padding(TraceSpacing.related)
            }
            directoryList(page: page)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if model.cursor != nil {
                Button("Показать ещё") { Task { await model.loadMore() } }
                    .disabled(model.busy)
                    .padding(8)
            }
        }
    }

    private var createButton: some View {
        Button(model.kind == .people ? "Добавить человека" : "Добавить проект", systemImage: "plus") {
            edit(nil)
        }
        .traceAction(primary: true)
        .disabled(model.busy)
        .smokeRenderedLabel("directory-add")
    }

    private func filters(page: Bool) -> some View {
        let roles = choices(\.role, selected: selection.role)
        let layout = page ? AnyLayout(HStackLayout(alignment: .top, spacing: TraceSpacing.inline))
                          : AnyLayout(VStackLayout(alignment: .leading, spacing: TraceSpacing.inline))
        return layout {
            if model.kind == .people {
                teamFilter.frame(maxWidth: page ? 400 : .infinity, alignment: .leading)
            }
            TraceListSearch(query: $selection.query, label: model.kind == .people ? "Поиск по имени" : "Найти проект",
                            identifier: "directory-search", focus: $searchFocused, submit: {
                if let first = visibleItems.first { choose(first.id) }
            })
            .smokeRenderedLabel("directory-search")
            .task(id: focusSearchOnAppear) {
                guard focusSearchOnAppear else { return }
                searchFocused = true
                focusSearchOnAppear = false
            }
            TraceChoiceRow {
                if !page { createButton }
                if model.kind == .projects {
                    Picker("Статус", selection: $selection.state) {
                        Text("Все статусы").tag(ProjectState?.none)
                        ForEach(ProjectState.allCases) { Text($0.title).tag(Optional($0)) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 150)
                } else if !roles.isEmpty {
                    Picker("Роль", selection: $selection.role) {
                        Text("Все роли").tag("")
                        ForEach(roles, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 200)
                }
                Toggle("С архивом", isOn: $model.showArchived)
                    .toggleStyle(.checkbox)
                    .fixedSize(horizontal: true, vertical: true)
                    .smokeRenderedLabel("directory-archive")
                    .accessibilityLabel("Показать архив")
                    .help("Показать архивные карточки")
                    .disabled(model.busy)
            }
        }
    }

    @ViewBuilder private func directoryList(page: Bool) -> some View {
        if model.items.isEmpty && model.busy && model.selected == nil && !showEditor && !saving {
            TraceSkeleton(label: model.kind == .people ? "Загружаем сотрудников" : "Загружаем проекты")
                .padding(TraceSpacing.panel)
        } else if visibleItems.isEmpty && !model.busy && model.error == nil {
            if selection.active {
                ContentUnavailableView {
                    Label("Ничего не найдено", systemImage: "magnifyingglass")
                } actions: {
                    Button("Сбросить фильтры") {
                        selection = DirectoryFilters()
                    }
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
                            Text(item.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                            if case .person(let person) = item, !person.subtitle.isEmpty {
                                Text(person.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    .help(person.subtitle)
                            } else if case .project(let project) = item {
                                let subtitle = [project.jiraKey, project.targetDate.map { "Срок " + $0 }]
                                    .compactMap { $0 }.joined(separator: " · ")
                                if !subtitle.isEmpty {
                                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                        if item.archived {
                            statusBadge("Архив", tint: TraceTheme.muted)
                        } else if case .project(let project) = item {
                            statusBadge(ProjectState(rawValue: project.state)?.title ?? project.state,
                                        tint: project.state == ProjectState.active.rawValue
                                            ? TraceTheme.accent : TraceTheme.muted)
                        }
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                    .traceRecordRow()
                    .frame(minHeight: page ? 72 : 54)
                    .tag(item.id)
                    .smokeRenderedLabel("directory-row:" + item.title)
                }
            }
            .traceRecordList()
            .traceSurface(if: page)
        }
    }

    private func statusBadge(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: TraceRadius.badge))
    }

    @ViewBuilder private func card(compact: Bool, page: Bool) -> some View {
        if let item = model.selected {
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? TraceSpacing.inline : TraceSpacing.related) {
                    HStack(alignment: .top, spacing: TraceSpacing.related) {
                        DirectoryGlyph(item: item, size: page ? 48 : compact ? 34 : 40)
                        VStack(alignment: .leading, spacing: compact ? 2 : 4) {
                            Text(item.title)
                                .font(.system(size: page ? 36 : 22, weight: .semibold))
                                .tracking(page ? -1.4 : 0)
                                .accessibilityAddTraits(.isHeader)
                                .fixedSize(horizontal: false, vertical: true)
                                .smokeRenderedLabel(item.title)
                            switch item {
                            case .person(let person):
                                if !person.subtitle.isEmpty { Text(person.subtitle).foregroundStyle(.secondary) }
                            case .project(let project):
                                TraceChoiceRow {
                                    Text(ProjectState(rawValue: project.state)?.title ?? project.state)
                                        .foregroundStyle(.secondary)
                                        .fixedSize()
                                    if let jira = project.jiraKey { Text(jira).textSelection(.enabled) }
                                    if let date = project.targetDate {
                                        Text("Срок " + date).foregroundStyle(.secondary).fixedSize()
                                    }
                                }
                                .font(.callout)
                            }
                            if item.archived {
                                Label("В архиве", systemImage: "archivebox")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(spacing: TraceSpacing.inline) {
                        if case .person(let person) = item, let startPersonMeeting, person.archivedAt == nil {
                            TraceChoiceRow {
                                Button("Встреча 1:1…", systemImage: "person.2") {
                                    guard model.selected?.id == person.id, !model.cardBusy else { return }
                                    startPersonMeeting(person)
                                }
                                .traceAction(primary: true)
                                .help("Общая встреча 1:1")
                                .smokeRenderedLabel("directory-person-meeting")
                                if let preparePersonMeeting {
                                    Button("Подготовить 1:1", systemImage: "list.bullet.clipboard") {
                                        guard model.selected?.id == person.id, !model.cardBusy else { return }
                                        preparePersonMeeting(person)
                                    }
                                    .traceAction()
                                    .help("Собрать повестку из общих записей")
                                    .smokeRenderedLabel("directory-person-prepare")
                                }
                            }
                        }
                        if case .project(let project) = item, let startProjectMeeting,
                           project.archivedAt == nil, project.state == ProjectState.active.rawValue {
                            Button("Встреча по проекту…", systemImage: "person.3") { startProjectMeeting(project) }
                                .traceAction(primary: true)
                                .help("Назначить встречу по проекту")
                                .smokeRenderedLabel("directory-project-meeting")
                        }
                        Spacer(minLength: 0)
                        Button { edit(item) } label: {
                            if compact { Image(systemName: "square.and.pencil") }
                            else { Label("Изменить", systemImage: "square.and.pencil") }
                        }
                        .traceAction()
                        .help("Изменить карточку")
                        .accessibilityLabel("Изменить карточку")
                        .smokeRenderedLabel("directory-edit")
                        if !item.archived {
                            Menu {
                                Button("Переместить в архив", systemImage: "archivebox") { confirmArchive = true }
                                    .disabled(model.busy)
                            } label: {
                                if compact { Image(systemName: "ellipsis.circle") }
                                else { Label("Действия", systemImage: "ellipsis.circle") }
                            }
                            .traceMenuAction()
                            .help("Действия с карточкой")
                            .accessibilityLabel("Действия с карточкой")
                            .smokeRenderedLabel("directory-actions")
                        }
                    }
                    .disabled(model.kind == .people ? model.cardBusy : model.busy)
                    if !page { Divider() }
                    relatedControls
                    related(compact: compact, page: page)
                    if model.relatedCursor != nil || model.memberCursor != nil {
                        Button("Показать ещё") { Task { await model.loadMoreRelated() } }
                            .disabled(model.busy)
                    }
                }
                .frame(maxWidth: page ? .infinity : 640, alignment: .leading)
                .padding(page ? 0 : compact ? TraceSpacing.related : TraceSpacing.section)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ContentUnavailableView("Выберите карточку", systemImage: "rectangle.stack")
        }
    }

    private var relatedControls: some View {
        HStack(spacing: TraceSpacing.inline) {
            if model.kind == .people {
                TraceChoiceRow {
                    ForEach(model.tabs) { tab in
                        let selected = model.tab == tab
                        Button(tab.title) { Task { await model.changeTab(tab) } }
                            .traceAction(primary: selected)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .smokeRenderedLabel("directory-tab-" + tab.rawValue)
                    }
                }
                .disabled(model.busy)
            } else {
                ViewThatFits(in: .horizontal) {
                    TraceSegments("Связи", selection: relatedSelection, values: model.tabs, title: \.title)
                        .fixedSize()
                        .disabled(model.busy)
                    relatedPicker.pickerStyle(.menu)
                }
                Spacer(minLength: 0)
                Button("Подготовить…", systemImage: "doc.text") { model.prepareMaterials() }
                    .traceAction()
                    .disabled(model.busy)
                    .help("Подготовить повестку, отчёт или список блокеров")
                    .smokeRenderedLabel("project-materials")
            }
        }
    }

    private var relatedSelection: Binding<RelatedSection> {
        Binding(get: { model.tab }, set: { tab in
            Task { await model.changeTab(tab) }
        })
    }

    private var relatedPicker: some View {
        Picker("Связи", selection: relatedSelection) {
            ForEach(model.tabs) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .disabled(model.busy)
    }

    @ViewBuilder private func related(compact: Bool, page: Bool) -> some View {
        if model.tab == .summary {
            ProjectSummaryView(model: model, openEntry: openEntry, compact: compact, page: page)
                .id(model.selected?.id)
        } else if let error = model.relatedError {
            TraceNotice(message: error)
            Button("Повторить") { Task { await model.refresh() } }
        } else if model.tab == .members, !model.members.isEmpty {
            VStack(spacing: 0) {
                ForEach(model.members) { person in
                    if person.id != model.members.first?.id { Divider() }
                    Button {
                        openPerson(person.id)
                    } label: {
                        HStack {
                            DirectoryGlyph(item: .person(person), size: 32)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(person.name).font(.system(size: 13, weight: .semibold))
                                if !person.subtitle.isEmpty {
                                    Text(person.subtitle).font(.caption).foregroundStyle(TraceTheme.muted)
                                }
                            }
                            Spacer()
                            if person.archivedAt != nil { Text("Архив").foregroundStyle(.secondary) }
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .padding(.vertical, TraceSpacing.related)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(page ? TraceSpacing.panel : 0)
            .traceSurface(if: page)
        } else if !model.linkedEntries.isEmpty {
            VStack(spacing: 0) {
                ForEach(model.linkedEntries) { entry in
                    if entry.id != model.linkedEntries.first?.id { Divider() }
                    Button {
                        openEntry(EntryDestination(entry))
                    } label: {
                        HStack {
                            Image(systemName: entry.doneAt == nil ? "doc.text" : "checkmark.circle")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(TraceMarkdown.summary(entry.body))
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(2)
                                    .smokeRenderedLabel(entry.body)
                                HStack {
                                    if let date = entry.creationDate {
                                        Text(date, format: .dateTime.day().month(.wide))
                                    }
                                    Text(EntryPresentation.presentation(entry.kind).title)
                                }
                                .font(.caption)
                                .foregroundStyle(TraceTheme.muted)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .padding(.vertical, TraceSpacing.related)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(page ? TraceSpacing.panel : 0)
            .traceSurface(if: page)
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
            TextField("Команда", text: $draft.team)
                .accessibilityIdentifier("directory-team-field")
                .smokeRenderedLabel("directory-team-field")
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

struct DirectoryGlyph: View {
    let item: DirectoryItem
    let size: CGFloat
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let initials = item.title.split(whereSeparator: \.isWhitespace).prefix(2)
            .compactMap(\.first).map(String.init).joined().uppercased()
        Text(initials)
            .font(.system(size: size * 0.35, weight: .semibold))
            .foregroundStyle(prominence == .increased ? Color.primary : tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.15), in: Circle())
            .accessibilityHidden(true)
    }

    private var tint: Color {
        if item.archived { return .secondary }
        let colors: [Color] = [TraceTheme.accent, TraceTheme.ocean, TraceTheme.warning, TraceTheme.muted]
        return colors[Int(item.id.uuid.0) % colors.count]
    }
}
