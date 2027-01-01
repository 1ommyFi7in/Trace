import SwiftUI

struct GrowthEditor: View {
    @Bindable var model: GrowthModel
    @Bindable var editing: GrowthDraft
    private var original: GrowthRequest { editing.original }
    private var draft: GrowthRequest { editing.draft }
    @State private var discard = false
    @State private var attemptedSave = false

    var body: some View {
        Group {
            if model.authenticated && model.editor === editing {
                form
            } else if model.editor === editing {
                VStack {
                    GrowthAccess(model: model)
                    Button("Закрыть форму") { close() }
                        .disabled(model.checking)
                }
            }
        }
        .padding(TraceSpacing.section)
        .frame(width: 660, height: 692)
        .interactiveDismissDisabled(model.busy || draft != original)
        .confirmationDialog("Закрыть без сохранения изменений?", isPresented: $discard) {
            Button("Закрыть без сохранения", role: .destructive) { model.editor = nil }
            Button("Продолжить редактирование", role: .cancel) {}
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack {
                Text(original.revision == 0 ? "Новая заявка на Т-Рост" : "Заявка на Т-Рост")
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("Статус", selection: $editing.draft.status) {
                    ForEach(GrowthStatus.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                .labelsHidden()
                .frame(width: 184)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Сотрудник")
                    Picker("Сотрудник", selection: selectedPerson) {
                        Text("Выберите сотрудника").tag(UUID?.none)
                        ForEach(model.people.filter { $0.archivedAt == nil || $0.id == original.personId }) { person in
                            Text(person.pickerLabel(in: model.people)).tag(Optional(person.id))
                        }
                    }
                    .labelsHidden()
                }
            }
            transition
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Ссылка")
                    HStack {
                        TextField("https://", text: $editing.draft.link)
                            .accessibilityLabel("Ссылка на заявку")
                        if let url = draft.url {
                            Link("Открыть", destination: url)
                        }
                    }
                }
            }
            HStack {
                Text("Обоснование повышения").font(.headline)
                Spacer()
                Button("Вставить шаблон", systemImage: "doc.badge.plus") {
                    editing.draft.materials += (draft.materials.isEmpty ? "" : "\n\n") + GrowthRequest.template
                }
                .traceAction()
                .disabled(draft.materials.contains(GrowthRequest.template))
                .smokeRenderedLabel("growth-template")
            }
            TraceMarkdownEditor(text: $editing.draft.materials, label: "Обоснование повышения", minHeight: 105,
                                compact: true, accessibilityID: "growth-materials",
                                placeholder: "Опишите результаты сотрудника или вставьте шаблон.")
            Text("Заметки").font(.headline)
            TextEditor(text: $editing.draft.notes).font(.body)
                .traceEditor().frame(height: 65).accessibilityLabel("Заметки")
            if let message = visibleValidation ?? model.saveError ?? model.error {
                TraceNotice(message: message)
                    .smokeRenderedLabel(draft.missingGrades && visibleValidation != nil ? "growth-invalid-grades" : nil)
            }
            HStack {
                if model.error != nil {
                    Button("Повторить загрузку") { Task { await model.load() } }
                        .traceAction()
                }
                Spacer()
                Button("Отмена", action: close)
                .keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    attemptedSave = true
                    guard draft.validation == nil else { return }
                    Task { await model.save(draft) }
                }
                    .traceAction(primary: true)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(draft.personId == nil || model.error != nil)
                    .smokeRenderedLabel("growth-save")
            }
        }
        .disabled(model.busy)
    }

    private var selectedPerson: Binding<UUID?> {
        Binding(
            get: { editing.draft.personId },
            set: { id in editing.selectPerson(model.people.first { $0.id == id }) }
        )
    }

    private var visibleValidation: String? {
        if draft.missingGrades && !attemptedSave && draft.gradeFrom.isEmpty && draft.gradeTo.isEmpty {
            return nil
        }
        return draft.validation
    }

    private var transition: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                Text("Переход").font(.headline)
                Text("С").font(.callout.weight(.medium))
                Color.clear.frame(width: 14, height: 1)
                Text("На").font(.callout.weight(.medium))
            }
            GridRow {
                Text("Грейд")
                transitionField("Текущий грейд", text: $editing.draft.gradeFrom, id: "growth-grade-from")
                Image(systemName: "arrow.right").foregroundStyle(TraceTheme.muted).accessibilityHidden(true)
                transitionField("Целевой грейд", text: $editing.draft.gradeTo, id: "growth-grade-to")
            }
            GridRow {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Профессия")
                    Text("Необязательно").font(.caption).foregroundStyle(TraceTheme.muted)
                }
                transitionField("Текущая профессия", text: $editing.draft.professionFrom, id: "growth-profession-from")
                Image(systemName: "arrow.right").foregroundStyle(TraceTheme.muted).accessibilityHidden(true)
                transitionField("Целевая профессия", text: $editing.draft.professionTo, id: "growth-profession-to")
            }
        }
        .padding(TraceSpacing.related)
        .traceSurface()
    }

    private func transitionField(_ label: String, text: Binding<String>, id: String) -> some View {
        TextField(label, text: text)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel(label)
            .accessibilityIdentifier(id)
            .smokeRenderedLabel(id)
    }

    private func close() {
        if draft == original { model.editor = nil } else { discard = true }
    }
}
