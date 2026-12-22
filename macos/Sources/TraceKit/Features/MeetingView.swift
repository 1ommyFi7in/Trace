import SwiftUI

struct MeetingView: View {
    @Bindable var model: MeetingModel
    var projectToMeet: Binding<TraceProject?>? = nil
    var openPeople: (() -> Void)? = nil
    var openEntry: (TraceEntry) -> Void
    @State private var draft = MeetingDraft()
    @State private var editing = false
    @State private var participantsVisible = false
    @State private var saving = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                TraceSectionHeading(model.isPrivate ? "Повестка 1:1" : "Встречи и договорённости", symbol: "person.2.wave.2", tint: .pink)
                TraceChoiceRow(spacing: TraceSpacing.related) {
                    Picker("Собеседник", selection: Binding(get: { model.person }, set: { id in
                        Task { await model.select(id) }
                    })) {
                        Text("Выберите человека").tag(UUID?.none)
                        ForEach(model.people) { person in
                            Text(person.pickerLabel(in: model.people))
                                .tag(Optional(person.id))
                        }
                    }
                    .disabled(model.busy)
                    if model.peopleCursor != nil {
                        Button("Ещё люди") { Task { await model.loadPeople(append: true) } }
                            .disabled(model.busy)
                    }
                    if let person = model.people.first(where: { $0.id == model.person }), person.archivedAt == nil {
                        Button(model.isPrivate ? "Личная встреча…" : "Записать встречу…", systemImage: "plus") {
                            openForm(projectMeeting: false)
                        }
                        .traceAction(primary: true)
                        .disabled(model.busy)
                    }
                    if !model.isPrivate {
                        Button("Встреча по проекту…", systemImage: "person.3", action: { openForm(projectMeeting: true) })
                            .traceAction(primary: true)
                            .disabled(model.busy)
                    }
                }
                .tracePanel()
                if let error = model.error {
                    HStack {
                        TraceNotice(message: error)
                        Button("Повторить") { Task { await reload() } }.disabled(model.busy)
                    }
                }
                if model.person == nil {
                    ContentUnavailableView {
                        Label(model.people.isEmpty ? "Сначала добавьте человека" : "Выберите собеседника",
                              systemImage: "person.2")
                    } description: {
                        Text(model.people.isEmpty
                             ? "Создайте карточку в разделе «Люди», чтобы записать встречу с этим человеком."
                             : "После выбора появятся договорённости и кнопка записи новой встречи.")
                    } actions: {
                        if model.people.isEmpty, let openPeople {
                            Button("Перейти к людям", action: openPeople)
                        }
                    }
                } else {
                    ForEach(AgendaGroup.allCases) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.title).font(.headline).accessibilityAddTraits(.isHeader)
                                .padding(.leading, TraceSpacing.iconRail + TraceSpacing.inline)
                            if model.groups[group, default: []].isEmpty {
                                Text("Нет пунктов").font(.callout).foregroundStyle(.secondary)
                                    .padding(.leading, TraceSpacing.iconRail + TraceSpacing.inline)
                            }
                            ForEach(model.groups[group, default: []]) { entry in
                                Button {
                                    openEntry(entry)
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: TraceSpacing.inline) {
                                        Image(systemName: entry.doneAt == nil ? "doc.text" : "checkmark.circle")
                                            .foregroundStyle(entry.doneAt == nil ? Color.accentColor : Color.green)
                                            .frame(width: TraceSpacing.iconRail)
                                            .accessibilityHidden(true)
                                        Text(TraceMarkdown.summary(entry.body)).lineLimit(2).smokeRenderedLabel(entry.body)
                                        Spacer()
                                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 7)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .tracePanel()
                    }
                    if model.cursor != nil {
                        Button("Показать ещё") { Task { await model.load(append: true) } }.disabled(model.busy)
                    }
                }
            }
            .frame(maxWidth: 820, alignment: .leading)
            .tracePage()
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .traceSectionBackground(.pink)
        .task { if !editing && projectToMeet?.wrappedValue == nil { await reload() } }
        .onChange(of: projectToMeet?.wrappedValue, initial: true) { _, project in
            if let project, !model.isPrivate {
                projectToMeet?.wrappedValue = nil
                if !editing { openForm(projectMeeting: true, project: project) }
            }
        }
        .sheet(isPresented: $editing) { editor }
    }

    private func reload() async {
        if model.people.isEmpty { await model.loadPeople() }
        if model.person != nil { await model.load() }
    }

    private func openForm(projectMeeting: Bool, project: TraceProject? = nil) {
        draft = MeetingDraft()
        draft.isProjectMeeting = projectMeeting
        draft.projectId = project?.id
        participantsVisible = projectMeeting
        model.prepareForm(project: project)
        editing = true
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(model.isPrivate ? "Личная встреча" : draft.isProjectMeeting ? "Встреча по проекту" : "Встреча 1:1")
                .font(.title2.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if draft.isProjectMeeting { projectPicker }
                    Text("Итоги встречи").font(.headline)
                    TraceMarkdownEditor(text: $draft.body, label: "Итоги встречи", minHeight: 72)
                    DisclosureGroup(draft.isProjectMeeting ? "Участники" : "Другие участники", isExpanded: $participantsVisible) {
                        ForEach(model.people.filter {
                            (draft.isProjectMeeting || $0.id != model.person) && $0.archivedAt == nil
                        }) { person in
                            Toggle(person.pickerLabel(in: model.people), isOn: Binding(
                                get: { draft.otherPeople.contains(person.id) },
                                set: { added in
                                    if added { draft.otherPeople.insert(person.id) }
                                    else { draft.otherPeople.remove(person.id) }
                                }
                            ))
                        }
                        if model.peopleCursor != nil {
                            Button("Загрузить ещё людей") { Task { await model.loadPeople(append: true) } }
                                .disabled(model.busy)
                        }
                    }
                    Text("Действия").font(.headline)
                    ForEach($draft.actions) { $action in
                        HStack(alignment: .top) {
                            TraceMarkdownEditor(text: $action.body, label: "Действие", minHeight: 42, compact: true)
                            Picker("Ответственный", selection: $action.ownerId) {
                                Text("Я").tag(UUID?.none)
                                ForEach(model.people.filter { $0.archivedAt == nil }) {
                                    Text($0.pickerLabel(in: model.people)).tag(Optional($0.id))
                                }
                            }
                            Button("Убрать действие", systemImage: "minus.circle") {
                                draft.actions.removeAll { $0.id == action.id }
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                    Button("Добавить действие", systemImage: "plus") { draft.actions.append(MeetingActionDraft()) }
                }
                .padding(.trailing, 5)
            }
            .frame(maxHeight: 410)
            .disabled(saving)
            if let error = model.error { TraceNotice(message: error) }
            if let error = model.formError {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Отмена") { if !saving { editing = false } }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("Сохранить встречу") {
                    guard !saving else { return }
                    saving = true
                    let submitted = draft
                    Task {
                        if await model.create(submitted) { editing = false }
                        saving = false
                    }
                }
                .traceAction(primary: true)
                .disabled(saving || !model.canCreate(draft))
            }
        }
        .padding(21)
        .frame(minWidth: 520, minHeight: 335)
        .interactiveDismissDisabled(saving)
        .task { await model.loadFormOptions(includeProjects: draft.isProjectMeeting) }
    }

    private var projectPicker: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Picker("Проект", selection: $draft.projectId) {
                Text("Выберите проект в работе").tag(UUID?.none)
                ForEach(model.projects) { project in
                    Text(project.pickerLabel(in: model.projects)).tag(Optional(project.id))
                }
            }
            .disabled(model.busy)
            if model.projectsCursor != nil {
                Button("Загрузить ещё проекты") { Task { await model.loadProjects(append: true) } }
                    .disabled(model.busy)
            }
            if let error = model.projectError {
                TraceNotice(message: error)
                Button("Повторить загрузку проектов") {
                    Task { await model.loadProjects(append: model.projectsCursor != nil) }
                }
                    .disabled(model.busy)
            } else if !model.busy && model.projects.isEmpty && model.projectsCursor == nil {
                Text("Нет проектов в работе. Проверьте их состояние в разделе «Проекты».")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
