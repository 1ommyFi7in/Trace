import SwiftUI

enum MeetingDestination: Equatable {
    case person(TracePerson)
    case prepare(TracePerson)
    case project(TraceProject)
    case prepared(TraceProject, String)
    case date(Date)
    case slot(Date, SharedSearchScope, Int)
}

extension MeetingDraft {
    mutating func setScheduled(_ enabled: Bool, proposed: Date) {
        dueAt = enabled ? (dueAt ?? proposed) : nil
    }
}

struct MeetingView: View {
    @Environment(\.traceControlInk) private var controlInk
    @Bindable var model: MeetingModel
    var workspace: WorkspaceModel? = nil
    var destination: Binding<MeetingDestination?>? = nil
    var openPeople: (() -> Void)? = nil
    var openEntry: (TraceEntry) -> Void
    @State private var form: MeetingForm?

    private var scope: SharedSearchScope? { workspace?.sharedSearchScope }

    private var agendaGroups: [AgendaGroup] {
        AgendaGroup.allCases.filter { !model.groups[$0, default: []].isEmpty }
    }

    var body: some View {
        Group {
            if !model.isPrivate, let workspace, let preparation = model.preparation,
               preparation.scope == scope {
                OneOnOnePreparationView(workspace: workspace, preparation: preparation,
                                        openEntry: openEntry, back: closePreparation) { person, markdown in
                    guard model.preparation == preparation, preparation.scope == scope,
                          person.id == preparation.person.id, person.archivedAt == nil else { return }
                    openForm(projectMeeting: false, person: person, body: markdown, slotScope: preparation.scope,
                             type: .oneOnOne)
                }
                .id(preparation.person.id)
            } else if case .prepare? = destination?.wrappedValue {
                TraceSkeleton(label: "Готовим повестку", rows: 3)
                    .tracePanel()
                    .padding(TraceSpacing.section)
            } else {
                meetings
            }
        }
        .traceSectionBackground()
        .task {
            if form == nil && model.preparation == nil && destination?.wrappedValue == nil { await reload() }
        }
        .onChange(of: destination?.wrappedValue, initial: true) { _, _ in openDestination() }
        .sheet(item: $form, onDismiss: openDestination) { form in
            if scope == nil || form.slotScope == nil || form.slotScope == scope {
                MeetingEditor(model: model, form: form, workspace: workspace)
            }
        }
        .onChange(of: scope) { _, newScope in
            if let newScope, let origin = form?.slotScope, origin != newScope { form = nil }
        }
    }

    private var meetings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TraceSpacing.section) {
                if !model.isPrivate {
                    TracePageHeader(title: "Встречи и договорённости",
                                    subtitle: "Общие встречи и поручения по собеседникам", eyebrow: "Контекст") {
                        if let workspace, !workspace.isDevelopment {
                            Button("Импорт саммари") { workspace.presentDataAction(.summary) }
                                .traceAction(primary: true)
                                .disabled(!workspace.canExport || !workspace.canSwitchDatabase)
                        }
                    }
                }
                meetingActions
                if !model.isPrivate, let workspace, model.person == nil, let scope {
                    MeetingHistoryView(workspace: workspace, scope: scope, openEntry: openEntry)
                } else {
                    agenda
                }
            }
            .padding(TraceSpacing.section)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private func prepare(_ person: TracePerson) {
        guard !model.isPrivate, model.active, person.archivedAt == nil, let scope else { return }
        model.preparation = OneOnOnePreparation(person: person, scope: scope)
    }

    private func closePreparation() {
        model.preparation = nil
        Task { await reload() }
    }

    private func openDestination() {
        guard form == nil, !model.isPrivate, let target = destination?.wrappedValue else { return }
        destination?.wrappedValue = nil
        model.preparation = nil
        switch target {
        case .prepare(let person):
            prepare(person)
        case .person(let person):
            guard person.archivedAt == nil else { return }
            openForm(projectMeeting: false, person: person)
        case .project(let project):
            openForm(projectMeeting: true, project: project)
        case .prepared(let project, let text):
            guard project.archivedAt == nil, project.state == ProjectState.active.rawValue else { return }
            openForm(projectMeeting: true, project: project, body: text)
        case .date(let day):
            let calendar = Calendar.autoupdatingCurrent
            let now = calendar.dateComponents([.hour, .minute], from: Date())
            let date = calendar.date(bySettingHour: now.hour ?? 0, minute: now.minute ?? 0, second: 0, of: day)
            openForm(projectMeeting: false, date: date ?? day)
        case .slot(let date, let origin, let minutes):
            guard origin == scope else { return }
            openForm(projectMeeting: false, date: date, slotScope: origin, durationMinutes: minutes)
        }
    }

    private var meetingActions: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            if model.isPrivate {
                Text("Повестка 1:1").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: TraceSpacing.inline) {
                    personPicker.frame(width: 245)
                    meetingButtons
                }
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    personPicker
                    meetingButtons
                }
            }
            .disabled(model.busy)
        }
    }

    private var personPicker: some View {
        HStack {
            Picker("Собеседник", selection: Binding(get: { model.person }, set: { id in
                Task { await model.select(id) }
            })) {
                Text(model.isPrivate ? "Выберите человека" : "Все встречи").tag(UUID?.none)
                ForEach(model.people) { person in
                    Text(person.pickerLabel(in: model.people)).tag(Optional(person.id))
                }
            }
            .labelsHidden()
            .accessibilityIdentifier("meeting-person")
            .smokeRenderedLabel("meeting-person")
            if model.peopleCursor != nil {
                Button("Ещё люди") { Task { await model.loadPeople(append: true) } }
            }
        }
    }

    private var meetingButtons: some View {
        TraceChoiceRow {
            if let person = model.people.first(where: { $0.id == model.person }), person.archivedAt == nil {
                Button(model.isPrivate ? "Личная встреча…" : "Записать встречу…", systemImage: "plus") {
                    openForm(projectMeeting: false)
                }
                .traceAction(primary: true)
                .smokeRenderedLabel("meeting-create")
                if !model.isPrivate, scope != nil {
                    Button("Подготовить 1:1", systemImage: "list.bullet.clipboard") { prepare(person) }
                        .traceAction()
                        .smokeRenderedLabel("meeting-prepare")
                }
            }
            if !model.isPrivate {
                Button("Встреча по проекту…", systemImage: "person.3") { openForm(projectMeeting: true) }
                    .traceAction()
                    .smokeRenderedLabel("meeting-project-create")
            }
        }
    }

    @ViewBuilder private var agenda: some View {
        if let error = model.error {
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                TraceNotice(message: error)
                Button("Повторить") { Task { await reload() } }.disabled(model.busy)
            }
        }
        if model.busy && agendaGroups.isEmpty && form == nil {
            TraceSkeleton(label: "Загружаем договорённости", rows: 3).tracePanel()
        } else if model.busy && agendaGroups.isEmpty {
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
                                    .foregroundStyle(entry.doneAt == nil ? controlInk : Color.green)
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
                        .buttonStyle(OverviewHoverStyle(tint: controlInk))
                        if entry.id != model.groups[group]?.last?.id { Divider() }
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
                          date: Date? = nil, body: String = "", slotScope: SharedSearchScope? = nil,
                          durationMinutes: Int? = nil, type: MeetingType? = nil) {
        var draft = MeetingDraft()
        draft.body = body
        draft.meetingType = type?.rawValue
        draft.dueAt = date
        draft.durationMinutes = durationMinutes
        draft.isProjectMeeting = projectMeeting
        draft.projectId = project?.id
        model.prepareForm(project: project)
        form = MeetingForm(draft: draft, person: person, slotScope: slotScope)
    }
}

private struct MeetingForm: Identifiable {
    let draft: MeetingDraft
    let person: TracePerson?
    let slotScope: SharedSearchScope?
    var id: UUID { draft.id }
}

private struct MeetingEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.timeZone) private var timeZone
    @Bindable var model: MeetingModel
    let workspace: WorkspaceModel?
    @State private var draft: MeetingDraft
    @State private var durationText: String
    @State private var focusBody = true
    @State private var participantsVisible: Bool
    @State private var invitedPerson: TracePerson?
    private let originalProject: UUID?
    private let initialDate: Date?
    private let slotScope: SharedSearchScope?
    @State private var saving = false
    @State private var confirmDiscard = false
    @State private var pendingActionRemoval: UUID?
    @State private var applying = false
    @State private var automatic: MeetingSuggestion

    init(model: MeetingModel, form: MeetingForm, workspace: WorkspaceModel?) {
        self.model = model
        self.workspace = workspace
        _draft = State(initialValue: form.draft)
        _durationText = State(initialValue: form.draft.durationMinutes.map(String.init) ?? "")
        _participantsVisible = State(initialValue: form.draft.isProjectMeeting)
        _invitedPerson = State(initialValue: form.person)
        originalProject = form.draft.projectId
        initialDate = form.draft.dueAt
        slotScope = form.slotScope
        var suggestion = MeetingSuggestion()
        suggestion.editedDate = slotScope != nil
        _automatic = State(initialValue: suggestion)
    }

    private var hasDraft: Bool {
        !draft.body.isEmpty || draft.projectId != originalProject || !draft.otherPeople.isEmpty ||
            draft.meetingType != nil || durationText != (draft.durationMinutes.map(String.init) ?? "") ||
            !draft.actions.isEmpty || draft.dueAt != initialDate ||
            (initialDate != nil && (invitedPerson != nil || draft.isProjectMeeting))
    }

    private var formPeople: [TracePerson] {
        if let invitedPerson, !model.people.contains(where: { $0.id == invitedPerson.id }) {
            return [invitedPerson] + model.people
        }
        return model.people
    }

    private var scope: SharedSearchScope? { workspace?.sharedSearchScope }

    private var slotAvailable: Bool {
        guard let slotScope else { return true }
        return scope == slotScope && workspace?.transfer.busy == false && workspace?.importBusy == false
    }

    private var submitted: MeetingDraft {
        var result = draft
        result.durationMinutes = Int(durationText)
        return result
    }

    private var validDuration: Bool {
        MeetingTiming.validInput(durationText)
    }

    private var canSave: Bool {
        !saving && slotAvailable && validDuration && (initialDate == nil || draft.isProjectMeeting || invitedPerson != nil) &&
            model.canCreate(submitted, invitedPerson: invitedPerson)
    }

    private var primaryPerson: TracePerson? {
        if draft.isProjectMeeting { return nil }
        if initialDate != nil { return invitedPerson }
        return invitedPerson ?? model.people.first { $0.id == model.person }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(model.isPrivate ? "Личная встреча" : draft.isProjectMeeting ? "Встреча по проекту" : "Общая встреча 1:1")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if initialDate == nil, let person = primaryPerson {
                Text(person.name)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                    .smokeRenderedLabel("meeting-person-name:" + person.name)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if initialDate != nil, let date = Binding($draft.dueAt) {
                        calendarOptions(date)
                    } else if draft.isProjectMeeting {
                        Toggle("Запланировать", isOn: Binding(
                            get: { draft.dueAt != nil },
                            set: { draft.setScheduled($0, proposed: Date().addingTimeInterval(3600)) }
                        ))
                        .toggleStyle(.checkbox)
                        .smokeRenderedLabel("meeting-schedule")
                        if let date = Binding($draft.dueAt) { dateAndTime(date) }
                    }
                    if draft.isProjectMeeting { projectPicker }
                    meetingOptions
                    TraceMarkdownEditor(text: $draft.body, label: initialDate == nil ? "Итоги встречи" : "Тема и заметки", minHeight: 72,
                                        focus: $focusBody, accessibilityID: "meeting-body")
                    if initialDate != nil, slotAvailable, let suggestion = model.parser.suggestion {
                        suggestionRow(suggestion)
                    }
                    DisclosureGroup(draft.isProjectMeeting ? "Участники" : "Другие участники", isExpanded: $participantsVisible) {
                        ForEach(formPeople.filter {
                            $0.id != primaryPerson?.id && $0.archivedAt == nil
                        }) { person in
                            Toggle(isOn: Binding(
                                get: { draft.otherPeople.contains(person.id) },
                                set: { added in
                                    automatic.editedPeople.insert(person.id)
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
                                    if action.isEmpty {
                                        removeAction(action.id)
                                    } else {
                                        pendingActionRemoval = action.id
                                    }
                                }
                                .labelStyle(.iconOnly)
                                .help("Убрать действие")
                            }
                            EntryEstimateField(text: $action.estimateText,
                                               marker: "meeting-action-estimate:" + action.id.uuidString)
                        }
                        .tracePanel()
                    }
                    Button("Добавить действие", systemImage: "plus") { draft.actions.append(MeetingActionDraft()) }
                        .smokeRenderedLabel("meeting-add-action")
                }
                .padding(.trailing, 5)
            }
            .frame(maxHeight: 410)
            .disabled(saving || applying)
            if !slotAvailable {
                TraceNotice(message: "Хранилище временно недоступно. Черновик сохранён в форме.")
            }
            if let error = model.error { TraceNotice(message: error) }
            if let error = model.formError {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            Divider()
            HStack {
                Button("Отмена") {
                    if hasDraft { confirmDiscard = true }
                    else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(saving)
                .smokeRenderedLabel("meeting-cancel")
                Spacer()
                Button("Сохранить встречу") {
                    guard canSave else { return }
                    saving = true
                    let submitted = self.submitted
                    let person = invitedPerson
                    Task {
                        if await model.create(submitted, invitedPerson: person) { dismiss() }
                        saving = false
                    }
                }
                .traceAction(primary: true)
                .disabled(!canSave)
                .smokeRenderedLabel(canSave ? "meeting-save" : "meeting-save-disabled")
            }
        }
        .padding(TraceSpacing.section)
        .frame(minWidth: 460, minHeight: 335)
        .interactiveDismissDisabled(saving || hasDraft)
        .confirmationDialog("Удалить черновик встречи?", isPresented: $confirmDiscard) {
            Button("Удалить черновик", role: .destructive) { dismiss() }
            Button("Продолжить", role: .cancel) {}
        }
        .alert("Удалить действие из встречи?", isPresented: Binding(
            get: { pendingActionRemoval != nil },
            set: { if !$0 { pendingActionRemoval = nil } }
        ), presenting: pendingActionRemoval) { id in
            Button("Удалить действие", role: .destructive) { removeAction(id) }
            Button("Оставить действие", role: .cancel) {}
        }
        .task(id: slotAvailable ? draft.isProjectMeeting : nil) {
            if slotAvailable { await model.loadFormOptions(includeProjects: draft.isProjectMeeting) }
        }
        .onChange(of: draft.body, initial: true) { updateParser() }
        .onChange(of: scope) { updateParser() }
        .onChange(of: timeZone.identifier) { updateParser() }
        .onChange(of: model.parser.generation) {
            automatic.clear(draft: &draft, invited: &invitedPerson)
        }
        .onDisappear { model.parser.update(.init(), scope: nil, timeZone: timeZone.identifier) }
        .task(id: model.parser.generation) {
            if initialDate != nil { await model.parser.parse() }
        }
    }

    private func updateParser() {
        guard initialDate != nil, slotScope == nil || scope == slotScope else { return }
        model.parser.update(CaptureDraft(body: draft.body), scope: scope, timeZone: timeZone.identifier)
    }

    @ViewBuilder private func suggestionRow(_ suggestion: EntrySuggestion) -> some View {
        let labels = [suggestion.project?.name, suggestion.dateTime] + suggestion.people.map(\.name)
        let content = labels.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        if !content.isEmpty {
            HStack {
                Text(verbatim: content)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Применить") {
                    applying = true
                    Task {
                        defer { applying = false }
                        await apply(suggestion)
                    }
                }
                .disabled(model.busy || (suggestion.dueAt == nil && suggestion.project == nil && suggestion.people.isEmpty))
                .accessibilityIdentifier("meeting-apply")
                .smokeRenderedLabel("meeting-apply")
            }
            .font(.callout)
        }
        ForEach(suggestion.warnings.indices, id: \.self) { index in
            Text(verbatim: suggestion.warnings[index]).font(.caption).foregroundStyle(.orange)
        }
    }

    private func apply(_ suggestion: EntrySuggestion) async {
        guard let people = await model.resolve(suggestion), slotAvailable, model.parser.suggestion == suggestion else { return }
        automatic.apply(suggestion, people: people, draft: &draft, invited: &invitedPerson)
        participantsVisible = draft.isProjectMeeting || !draft.otherPeople.isEmpty
    }

    private var meetingOptions: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            TraceChoiceRow(spacing: TraceSpacing.related) {
                Picker("Тип встречи", selection: $draft.meetingType) {
                    Text("Не указан").tag(String?.none)
                    ForEach(MeetingType.allCases) { type in
                        Text(type.title).tag(Optional(type.rawValue))
                    }
                }
                .smokeRenderedLabel("meeting-type")
                HStack(spacing: TraceSpacing.inline) {
                    Text("Минуты")
                    TextField("Длительность, мин", text: $durationText, prompt: Text("Не задана"))
                        .frame(width: 92)
                        .smokeRenderedLabel("meeting-duration")
                }
            }
            if !validDuration {
                Text("Введите от 1 до 10 080 минут или оставьте поле пустым.")
                    .foregroundStyle(TraceTheme.danger)
                    .smokeRenderedLabel("meeting-duration-invalid")
            } else if let date = draft.dueAt, let minutes = Int(durationText) {
                Text(MeetingTiming.label(start: date, minutes: minutes, zone: timeZone))
                    .foregroundStyle(TraceTheme.muted)
                    .smokeRenderedLabel("meeting-time-range")
            }
        }
    }

    private func dateAndTime(_ date: Binding<Date>) -> some View {
        let selection = Binding(get: { date.wrappedValue }, set: {
            date.wrappedValue = $0
            automatic.editedDate = true
        })
        return HStack {
            DatePicker("Дата", selection: selection, displayedComponents: .date)
                .smokeRenderedLabel("meeting-date")
            let time = DatePicker("Время", selection: selection, displayedComponents: .hourAndMinute)
                .smokeRenderedLabel("meeting-time")
            if slotScope != nil {
                time.smokeRenderedLabel("meeting-slot:" + slotLabel(date.wrappedValue))
            } else {
                time
            }
        }
    }

    private func slotLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private func calendarOptions(_ date: Binding<Date>) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            dateAndTime(date)
            LabeledContent("Состав") {
                TraceSegments("Состав", selection: Binding(get: { draft.isProjectMeeting }, set: { project in
                    automatic.editedFormat = true
                    draft.isProjectMeeting = project
                    draft.projectId = nil
                    invitedPerson = nil
                    participantsVisible = project
                }), values: [false, true]) { $0 ? "По проекту" : "1:1" }
                    .smokeRenderedLabel("meeting-kind")
            }
            if !draft.isProjectMeeting {
                Picker("Собеседник", selection: Binding(get: { invitedPerson?.id }, set: { id in
                    automatic.editedFormat = true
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
            Picker("Проект", selection: Binding(get: { draft.projectId }, set: {
                draft.projectId = $0
                automatic.editedFormat = true
            })) {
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
