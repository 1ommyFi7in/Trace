import SwiftUI

enum FocusCreationKind: String, CaseIterable, Identifiable, Sendable {
    case action, waiting
    var id: Self { self }
    var title: String { self == .action ? "Действие" : "Ожидание" }
}

struct FocusCreationDraft: Identifiable, Equatable {
    let id = UUID()
    var kind: FocusCreationKind
    var body = ""
    var projectId: UUID?
    var ownerId: UUID?
    var estimateText = ""
    var hasDue = false
    var due = Date()
    var hasFollowUp = false
    var followUp = Date()
    var editedProject = false
    var editedOwner = false
    var editedDue = false
    var applied: FocusSuggestion?

    var valid: Bool {
        CaptureDraft(body: body).isValid && (kind != .waiting || ownerId != nil) &&
            MeetingTiming.validInput(estimateText)
    }

    var submission: LinkedEntryCreation {
        LinkedEntryCreation(id: id, kind: kind.rawValue, body: body, projectId: projectId, ownerId: ownerId,
                            dueAt: LinkedEntryCreation.dateString(hasDue ? due : nil),
                            followUpAt: LinkedEntryCreation.dateString(hasFollowUp ? followUp : nil),
                            durationMinutes: Int(estimateText))
    }

    func proposedFields(_ suggestion: EntrySuggestion) -> FocusSuggestion {
        FocusSuggestion(project: projectId == nil && !editedProject ? suggestion.project : nil,
                        owner: ownerId == nil && !editedOwner ? suggestion.owner : nil,
                        due: !hasDue && !editedDue ? focusDate(suggestion.dueAt) : nil)
    }

    mutating func apply(_ fields: FocusSuggestion) {
        clearAutomatic()
        applied = fields
        if let project = fields.project, projectId == nil, !editedProject { projectId = project.id }
        if let owner = fields.owner, ownerId == nil, !editedOwner { ownerId = owner.id }
        if let date = fields.due, !hasDue, !editedDue {
            due = date
            hasDue = true
        }
    }

    mutating func clearAutomatic() {
        guard let applied else { return }
        if !editedProject && projectId == applied.project?.id { projectId = nil }
        if !editedOwner && ownerId == applied.owner?.id { ownerId = nil }
        if !editedDue && due == applied.due { hasDue = false }
        self.applied = nil
    }
}

struct FocusSuggestion: Equatable {
    let project: EntrySuggestion.Match?
    let owner: EntrySuggestion.Match?
    let due: Date?
}

private extension FocusCreationDraft {
    var hasInput: Bool {
        !body.isEmpty || projectId != nil || ownerId != nil || hasDue || hasFollowUp || !estimateText.isEmpty
    }
}

struct EntryEstimateField: View {
    @Binding var text: String
    let marker: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: TraceSpacing.inline) {
                Text("Оценка, мин")
                TextField("Оценка в минутах", text: $text, prompt: Text("Не указана"))
                    .frame(width: 100)
                    .accessibilityIdentifier(marker)
                    .smokeRenderedLabel(marker)
            }
            if !MeetingTiming.validInput(text) {
                Text("Введите от 1 до 10 080 минут или оставьте поле пустым.")
                    .foregroundStyle(TraceTheme.danger)
                    .smokeRenderedLabel(marker + "-invalid")
            }
        }
    }
}

struct FocusEditor: View {
    @Environment(\.dismiss) private var dismiss
    let model: FocusModel
    let scope: SharedSearchScope?
    @State var draft: FocusCreationDraft
    @State private var additionalVisible = false
    @State private var applying = false
    @State private var saving = false
    @State private var focusDescription = true
    @State private var confirmDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            TraceSectionHeading(draft.kind.title, symbol: draft.kind == .action ? "checkmark.circle" : "clock",
                                tint: draft.kind == .action ? .indigo : .orange)
            ScrollView {
                VStack(alignment: .leading, spacing: TraceSpacing.related) {
                    TraceMarkdownEditor(text: $draft.body, label: "Описание", minHeight: 100,
                                        focus: $focusDescription, accessibilityID: "focus-create-description")
                        .smokeRenderedLabel("focus-create-description")
                    if let suggestion = model.parser.suggestion { suggestionRow(suggestion) }
                    if draft.kind == .waiting { ownerPicker }
                    Button("Дополнительно", systemImage: additionalVisible ? "chevron.down" : "chevron.right") {
                        additionalVisible.toggle()
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("focus-create-more")
                    .smokeRenderedLabel("focus-create-more")
                    if additionalVisible || draft.projectId != nil { projectPicker }
                    if draft.kind == .action && (additionalVisible || draft.ownerId != nil) { ownerPicker }
                    if additionalVisible || draft.hasDue { duePicker }
                    if additionalVisible || !draft.estimateText.isEmpty {
                        EntryEstimateField(text: $draft.estimateText, marker: "focus-create-estimate")
                    }
                    if additionalVisible || draft.hasFollowUp {
                        Toggle("Назначить повторный контакт", isOn: $draft.hasFollowUp)
                        if draft.hasFollowUp {
                            DatePicker("Повторный контакт", selection: $draft.followUp)
                                .smokeRenderedLabel("focus-create-follow-up")
                        }
                    }
                    if let error = model.optionsError {
                        TraceNotice(message: error)
                        Button("Повторить загрузку справочников") { Task { await model.loadFilterOptions() } }
                            .disabled(model.busy)
                    }
                }
                .padding(.vertical, 2)
                .disabled(saving || applying)
            }
            if let error = model.editError { TraceNotice(message: error) }
            HStack {
                Button("Отмена", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Создать") {
                    guard !saving else { return }
                    saving = true
                    let submission = draft.submission
                    Task {
                        let success = await model.create(submission)
                        saving = false
                        if success { dismiss() }
                    }
                }
                .traceAction(primary: true)
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.valid || saving || model.busy)
                .smokeRenderedLabel("focus-create-save")
            }
        }
        .environment(\.timeZone, model.calendarZone)
        .padding(TraceSpacing.section)
        .frame(width: 525, height: 475)
        .interactiveDismissDisabled(saving || draft.hasInput)
        .confirmationDialog("Удалить черновик?", isPresented: $confirmDiscard) {
            Button("Удалить черновик", role: .destructive) { dismiss() }
            Button("Продолжить ввод", role: .cancel) {}
        }
        .task { await model.prepareCreationOptions() }
        .onChange(of: draft.body, initial: true) { updateParser() }
        .onChange(of: scope) { updateParser() }
        .onChange(of: model.calendarZone.identifier) { updateParser() }
        .onChange(of: model.parser.generation) { draft.clearAutomatic() }
        .task(id: model.parser.generation) { await model.parser.parse() }
        .onDisappear { model.parser.update(.init(), scope: nil, timeZone: model.calendarZone.identifier) }
    }

    private func updateParser() {
        model.parser.update(CaptureDraft(body: draft.body), scope: scope, timeZone: model.calendarZone.identifier)
    }

    @ViewBuilder private func suggestionRow(_ suggestion: EntrySuggestion) -> some View {
        let choice = draft.proposedFields(suggestion)
        let labels = [choice.project?.name, choice.owner?.name, choice.due == nil ? nil : suggestion.dateTime]
        let summary = labels.compactMap { $0 }.joined(separator: " · ")
        if !summary.isEmpty {
            HStack {
                Text(verbatim: summary).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Применить") {
                    applying = true
                    Task {
                        defer { applying = false }
                        guard await model.resolve(choice), model.parser.suggestion == suggestion else { return }
                        draft.apply(choice)
                    }
                }
                .accessibilityIdentifier("focus-create-apply")
                .smokeRenderedLabel("focus-create-apply")
                .disabled(model.busy)
            }
            .font(.callout)
        }
        ForEach(suggestion.warnings.indices, id: \.self) { index in
            Text(verbatim: suggestion.warnings[index]).font(.caption).foregroundStyle(.orange)
        }
    }

    private var projectPicker: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Picker("Проект", selection: Binding(get: { draft.projectId }, set: {
                draft.projectId = $0
                draft.editedProject = true
            })) {
                Text("Без проекта").tag(UUID?.none)
                ForEach(model.projects.filter { $0.archivedAt == nil }) { project in
                    Text(project.pickerLabel(in: model.projects))
                        .tag(Optional(project.id))
                        .smokeRenderedLabel("focus-create-project-option:" + project.title)
                }
            }
            .pickerStyle(.menu)
            .smokeRenderedLabel("focus-create-project")
            if model.projectCursor != nil {
                Button("Ещё проекты") { Task { await model.loadFilterOptions(projectsOnly: true) } }
                    .disabled(model.busy)
            }
        }
    }

    private var ownerPicker: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Picker("Ответственный", selection: Binding(get: { draft.ownerId }, set: {
                draft.ownerId = $0
                draft.editedOwner = true
            })) {
                Text(draft.kind == .waiting ? "Выберите ответственного" : "Я").tag(UUID?.none)
                ForEach(model.people.filter { $0.archivedAt == nil }) { person in
                    Text(person.pickerLabel(in: model.people))
                        .tag(Optional(person.id))
                        .smokeRenderedLabel("focus-create-owner-option:" + person.name)
                }
            }
            .pickerStyle(.menu)
            .smokeRenderedLabel("focus-create-owner")
            if model.personCursor != nil {
                Button("Ещё люди") { Task { await model.loadFilterOptions(projectsOnly: false) } }
                    .disabled(model.busy)
            }
        }
    }

    @ViewBuilder private var duePicker: some View {
        Toggle("Назначить срок", isOn: Binding(get: { draft.hasDue }, set: {
            draft.hasDue = $0
            draft.editedDue = true
        }))
        if draft.hasDue {
            DatePicker("Срок", selection: Binding(get: { draft.due }, set: {
                draft.due = $0
                draft.editedDue = true
            }))
                .smokeRenderedLabel("focus-create-due")
        }
    }

    private func cancel() {
        guard !saving else { return }
        if draft.hasInput { confirmDiscard = true } else { dismiss() }
    }
}
