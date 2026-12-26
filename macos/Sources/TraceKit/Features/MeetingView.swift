import SwiftUI

enum MeetingDestination: Equatable {
    case person(TracePerson)
    case project(TraceProject)
    case date(Date)
}

struct MeetingView: View {
    @Bindable var model: MeetingModel
    var destination: Binding<MeetingDestination?>? = nil
    var openPeople: (() -> Void)? = nil
    var openEntry: (TraceEntry) -> Void
    @State private var draft = MeetingDraft()
    @State private var editing = false
    @State private var participantsVisible = false
    @State private var saving = false

    @State private var originalProject: UUID?
    @State private var invitedPerson: TracePerson?
    @State private var initialDate: Date?
    @State private var confirmDiscard = false
    @State private var pendingActionRemoval: UUID?

    private var hasDraft: Bool {
        !draft.body.isEmpty || draft.projectId != originalProject || !draft.otherPeople.isEmpty ||
            !draft.actions.isEmpty || draft.dueAt != initialDate ||
            (initialDate != nil && (invitedPerson != nil || draft.isProjectMeeting))
    }

    private var agendaGroups: [AgendaGroup] {
        AgendaGroup.allCases.filter { !model.groups[$0, default: []].isEmpty }
    }

    private var formPeople: [TracePerson] {
        if let invitedPerson, !model.people.contains(where: { $0.id == invitedPerson.id }) {
            return [invitedPerson] + model.people
        }
        return model.people
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TraceSpacing.section) {
                meetingActions
                Divider()
                agenda
            }
            .frame(maxWidth: 680, alignment: .leading)
            .tracePage()
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .traceSectionBackground(.pink)
        .task { if !editing && destination?.wrappedValue == nil { await reload() } }
        .onChange(of: destination?.wrappedValue, initial: true) { _, _ in openDestination() }
        .sheet(isPresented: $editing, onDismiss: openDestination) { editor }
    }

    private func openDestination() {
        guard !editing, !model.isPrivate, let target = destination?.wrappedValue else { return }
        destination?.wrappedValue = nil
        switch target {
        case .person(let person):
            guard person.archivedAt == nil else { return }
            openForm(projectMeeting: false, person: person)
        case .project(let project):
            openForm(projectMeeting: true, project: project)
        case .date(let day):
            let calendar = Calendar.autoupdatingCurrent
            let now = calendar.dateComponents([.hour, .minute], from: Date())
            let date = calendar.date(bySettingHour: now.hour ?? 0, minute: now.minute ?? 0, second: 0, of: day)
            openForm(projectMeeting: false, date: date ?? day)
        }
    }

    private var meetingActions: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            if model.isPrivate {
                Text("Повестка 1:1").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                Text("Собеседник").font(.headline)
                Picker("Собеседник", selection: Binding(get: { model.person }, set: { id in
                    Task { await model.select(id) }
                })) {
                    Text("Выберите человека").tag(UUID?.none)
                    ForEach(model.people) { person in
                        Text(person.pickerLabel(in: model.people)).tag(Optional(person.id))
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("meeting-person")
                .smokeRenderedLabel("meeting-person")
                .disabled(model.busy)
                if model.peopleCursor != nil {
                    Button("Ещё люди") { Task { await model.loadPeople(append: true) } }
                        .disabled(model.busy)
                }
            }
            TraceChoiceRow {
                if let person = model.people.first(where: { $0.id == model.person }), person.archivedAt == nil {
                    Button(model.isPrivate ? "Личная встреча…" : "Записать встречу…", systemImage: "plus") {
                        openForm(projectMeeting: false)
                    }
                    .traceAction(primary: true)
                    .smokeRenderedLabel("meeting-create")
                }
                if !model.isPrivate {
                    Button("Встреча по проекту…", systemImage: "person.3") { openForm(projectMeeting: true) }
                        .traceAction()
                        .smokeRenderedLabel("meeting-project-create")
                }
            }
            .disabled(model.busy)
        }
    }

    @ViewBuilder private var agenda: some View {
        if let error = model.error {
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                TraceNotice(message: error)
                Button("Повторить") { Task { await reload() } }.disabled(model.busy)
            }
        }
        if model.busy && agendaGroups.isEmpty {
            ProgressView().controlSize(.small)
        } else if model.person == nil && model.error == nil {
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
        } else if agendaGroups.isEmpty && model.cursor == nil && model.error == nil {
            Text("Договорённостей пока нет")
                .foregroundStyle(.secondary)
                .smokeRenderedLabel("meeting-agenda-empty")
        } else {
            ForEach(agendaGroups) { group in
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    Text(group.title).font(.headline).accessibilityAddTraits(.isHeader)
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
                                Spacer(minLength: TraceSpacing.inline)
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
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

    private func reload() async {
        if model.people.isEmpty { await model.loadPeople() }
        if model.person != nil { await model.load() }
    }

    private func openForm(projectMeeting: Bool, project: TraceProject? = nil, person: TracePerson? = nil,
                          date: Date? = nil) {
        draft = MeetingDraft()
        initialDate = date
        draft.dueAt = date
        invitedPerson = person
        pendingActionRemoval = nil
        draft.isProjectMeeting = projectMeeting
        draft.projectId = project?.id
        originalProject = project?.id
        participantsVisible = projectMeeting
        model.prepareForm(project: project)
        editing = true
    }

    private var canSave: Bool {
        !saving && (initialDate == nil || draft.isProjectMeeting || invitedPerson != nil) &&
            model.canCreate(draft, invitedPerson: invitedPerson)
    }

    private var primaryPerson: TracePerson? {
        if draft.isProjectMeeting { return nil }
        if initialDate != nil { return invitedPerson }
        return invitedPerson ?? model.people.first { $0.id == model.person }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(model.isPrivate ? "Личная встреча" : draft.isProjectMeeting ? "Встреча по проекту" : "Общая встреча 1:1")
                .font(.title2.weight(.semibold))
            if initialDate == nil, let person = primaryPerson {
                Text(person.name)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                    .smokeRenderedLabel("meeting-person-name:" + person.name)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let date = Binding($draft.dueAt) { calendarOptions(date) }
                    if draft.isProjectMeeting { projectPicker }
                    TraceMarkdownEditor(text: $draft.body, label: initialDate == nil ? "Итоги встречи" : "Тема и заметки", minHeight: 72,
                                        accessibilityID: "meeting-body")
                    DisclosureGroup(draft.isProjectMeeting ? "Участники" : "Другие участники", isExpanded: $participantsVisible) {
                        ForEach(formPeople.filter {
                            $0.id != primaryPerson?.id && $0.archivedAt == nil
                        }) { person in
                            Toggle(isOn: Binding(
                                get: { draft.otherPeople.contains(person.id) },
                                set: { added in
                                    if added { draft.otherPeople.insert(person.id) }
                                    else { draft.otherPeople.remove(person.id) }
                                }
                            )) {
                                Text(person.pickerLabel(in: formPeople))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if model.peopleCursor != nil {
                            Button("Загрузить ещё людей") { Task { await model.loadPeople(append: true) } }
                                .disabled(model.busy)
                        }
                    }
                    Text("Действия").font(.headline)
                    ForEach($draft.actions) { $action in
                        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                            TraceMarkdownEditor(text: $action.body, label: "Действие", minHeight: 42, compact: true)
                            HStack {
                                Picker("Ответственный", selection: $action.ownerId) {
                                    Text("Я").tag(UUID?.none)
                                    ForEach(formPeople.filter { $0.archivedAt == nil }) {
                                        Text($0.pickerLabel(in: formPeople)).tag(Optional($0.id))
                                    }
                                }
                                Spacer()
                                Button("Убрать действие", systemImage: "minus.circle") {
                                    if action.body.isEmpty && action.ownerId == nil {
                                        removeAction(action.id)
                                    } else {
                                        pendingActionRemoval = action.id
                                    }
                                }
                                .labelStyle(.iconOnly)
                                .help("Убрать действие")
                            }
                        }
                        .tracePanel()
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
                Button("Отмена") {
                    if hasDraft { confirmDiscard = true }
                    else { editing = false }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(saving)
                .smokeRenderedLabel("meeting-cancel")
                Button("Сохранить встречу") {
                    guard !saving else { return }
                    saving = true
                    let submitted = draft
                    let person = invitedPerson
                    Task {
                        if await model.create(submitted, invitedPerson: person) { editing = false }
                        saving = false
                    }
                }
                .traceAction(primary: true)
                .disabled(!canSave)
                .smokeRenderedLabel(canSave ? "meeting-save" : "meeting-save-disabled")
            }
        }
        .padding(21)
        .frame(minWidth: 460, minHeight: 335)
        .interactiveDismissDisabled(saving || hasDraft)
        .confirmationDialog("Удалить черновик встречи?", isPresented: $confirmDiscard) {
            Button("Удалить черновик", role: .destructive) { editing = false }
            Button("Продолжить", role: .cancel) {}
        }
        .alert("Удалить действие из встречи?", isPresented: Binding(
            get: { pendingActionRemoval != nil },
            set: { if !$0 { pendingActionRemoval = nil } }
        ), presenting: pendingActionRemoval) { id in
            Button("Удалить действие", role: .destructive) { removeAction(id) }
            Button("Оставить действие", role: .cancel) {}
        }
        .task(id: draft.isProjectMeeting) { await model.loadFormOptions(includeProjects: draft.isProjectMeeting) }
    }

    private func calendarOptions(_ date: Binding<Date>) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack {
                DatePicker("Дата", selection: date, displayedComponents: .date)
                    .smokeRenderedLabel("meeting-date")
                DatePicker("Время", selection: date, displayedComponents: .hourAndMinute)
                    .smokeRenderedLabel("meeting-time")
            }
            Picker("Формат", selection: Binding(get: { draft.isProjectMeeting }, set: { project in
                draft.isProjectMeeting = project
                draft.projectId = nil
                invitedPerson = nil
                participantsVisible = project
            })) {
                Text("1:1").tag(false)
                Text("По проекту").tag(true)
            }
            .pickerStyle(.segmented)
            .smokeRenderedLabel("meeting-kind")
            if !draft.isProjectMeeting {
                Picker("Собеседник", selection: Binding(get: { invitedPerson?.id }, set: { id in
                    invitedPerson = model.people.first { $0.id == id }
                    if let id { draft.otherPeople.remove(id) }
                })) {
                    Text("Выберите человека").tag(UUID?.none)
                    ForEach(model.people.filter { $0.archivedAt == nil }) { person in
                        Text(person.pickerLabel(in: formPeople)).tag(Optional(person.id))
                    }
                }
                .smokeRenderedLabel(model.people.isEmpty || model.busy ? "meeting-calendar-loading" : "meeting-calendar-person")
                if model.peopleCursor != nil {
                    Button("Загрузить ещё людей") { Task { await model.loadPeople(append: true) } }
                        .disabled(model.busy)
                } else if !model.busy && model.people.allSatisfy({ $0.archivedAt != nil }) {
                    Text("Добавьте участника в разделе «Люди».").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func removeAction(_ id: UUID) {
        draft.actions.removeAll { $0.id == id }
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
