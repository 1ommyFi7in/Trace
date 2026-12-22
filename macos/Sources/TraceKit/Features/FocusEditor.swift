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
    var hasDue = false
    var due = Date()
    var hasFollowUp = false
    var followUp = Date()

    var valid: Bool {
        CaptureDraft(body: body).isValid && (kind != .waiting || ownerId != nil)
    }

    var submission: LinkedEntryCreation {
        LinkedEntryCreation(id: id, kind: kind.rawValue, body: body, projectId: projectId, ownerId: ownerId,
                            dueAt: LinkedEntryCreation.dateString(hasDue ? due : nil),
                            followUpAt: LinkedEntryCreation.dateString(hasFollowUp ? followUp : nil))
    }
}

private extension FocusCreationDraft {
    var hasInput: Bool {
        !body.isEmpty || projectId != nil || ownerId != nil || hasDue || hasFollowUp
    }
}

struct FocusEditor: View {
    @Environment(\.dismiss) private var dismiss
    let model: FocusModel
    @State var draft: FocusCreationDraft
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
                    relationships
                    VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                        Toggle("Назначить срок", isOn: $draft.hasDue)
                        if draft.hasDue {
                            DatePicker("Срок", selection: $draft.due)
                            .smokeRenderedLabel("focus-create-due")
                        }
                        Toggle("Назначить повторный контакт", isOn: $draft.hasFollowUp)
                        if draft.hasFollowUp {
                            DatePicker("Повторный контакт", selection: $draft.followUp)
                                .smokeRenderedLabel("focus-create-follow-up")
                        }
                    }
                    .tracePanel()
                }
                .padding(.vertical, 2)
                .disabled(saving)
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
    }

    private var relationships: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Picker("Проект", selection: $draft.projectId) {
                Text("Без проекта").tag(UUID?.none)
                ForEach(model.projects.filter { $0.archivedAt == nil }) { project in
                    Text(project.pickerLabel(in: model.projects))
                        .tag(Optional(project.id))
                        .smokeRenderedLabel("focus-create-project-option:" + project.title)
                }
            }
            .pickerStyle(.menu)
            .smokeRenderedLabel("focus-create-project")
            Picker("Ответственный", selection: $draft.ownerId) {
                Text(draft.kind == .waiting ? "Выберите ответственного" : "Я").tag(UUID?.none)
                ForEach(model.people.filter { $0.archivedAt == nil }) { person in
                    Text(person.pickerLabel(in: model.people))
                        .tag(Optional(person.id))
                        .smokeRenderedLabel("focus-create-owner-option:" + person.name)
                }
            }
            .pickerStyle(.menu)
            .smokeRenderedLabel("focus-create-owner")
            if model.projectCursor != nil {
                Button("Ещё проекты") { Task { await model.loadFilterOptions(projectsOnly: true) } }
                    .disabled(model.busy)
            }
            if model.personCursor != nil {
                Button("Ещё люди") { Task { await model.loadFilterOptions(projectsOnly: false) } }
                    .disabled(model.busy)
            }
            if let error = model.optionsError {
                TraceNotice(message: error)
                Button("Повторить загрузку справочников") { Task { await model.loadFilterOptions() } }
                    .disabled(model.busy)
            }
        }
        .tracePanel()
    }

    private func cancel() {
        guard !saving else { return }
        if draft.hasInput { confirmDiscard = true } else { dismiss() }
    }
}
