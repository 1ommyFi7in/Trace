import SwiftUI

struct PersonalView: View {
    @Bindable var notes: PersonalModel
    let meetings: MeetingModel
    let quarter: QuarterModel
    let close: () -> Void
    @State private var tab = PersonalTab.notes

    private enum PersonalTab: String, CaseIterable, Identifiable {
        case notes, agenda, quarter

        var id: Self { self }
        var title: String {
            switch self {
            case .notes: "Заметки и цели"
            case .agenda: "Личные 1:1"
            case .quarter: "Итоги квартала"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            TraceChoiceRow {
                Picker("Личный раздел", selection: $tab) {
                    ForEach(PersonalTab.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 430)
                Button("Закрыть личный раздел", systemImage: "lock", action: close).traceAction(primary: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(TraceSpacing.related)
            .background(TraceTheme.paper)
            Divider()
            switch tab {
            case .notes:
                PersonalNotesView(model: notes)
            case .agenda:
                MeetingView(model: meetings) { entry in
                    notes.select(entry)
                    tab = .notes
                }
            case .quarter:
                QuarterView(model: quarter)
            }
        }
        .traceSectionBackground(.purple)
    }
}

private struct PersonalNotesView: View {
    @Bindable var model: PersonalModel
    @State private var draft = PersonalDraft()
    @State private var editingEntry: TraceEntry?
    @State private var creationKind = PersonalNoteKind.feedback
    @State private var editing = false
    @State private var saving = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Человек", selection: Binding(get: { model.person }, set: { id in
                    Task { await model.filter(id) }
                })) {
                    Text("Все личные записи").tag(UUID?.none)
                    ForEach(model.people) { person in
                        Text(person.pickerLabel(in: model.people)).tag(Optional(person.id))
                    }
                }
                .disabled(model.busy)
                if model.peopleCursor != nil {
                    Button("Ещё люди") { Task { await model.loadPeople(append: true) } }.disabled(model.busy)
                }
                Spacer()
                if let person = model.people.first(where: { $0.id == model.person }), person.archivedAt == nil {
                    Menu {
                        Button("Новая заметка обратной связи") { create(.feedback) }
                        Button("Новая цель") { create(.goal) }
                    } label: {
                        Label("Добавить", systemImage: "plus")
                    }
                    .disabled(model.busy)
                }
            }
            .padding(13)

            if let error = model.error {
                HStack {
                    TraceNotice(message: error)
                    Button("Повторить") { Task { await reload() } }
                }
                .padding(8)
            }
            TraceRecordSplit {
                VStack {
                    if model.rows.isEmpty && !model.busy && model.error == nil {
                        ContentUnavailableView("Личных записей пока нет", systemImage: "lock",
                                               description: Text(model.people.isEmpty
                                                 ? "Сначала добавьте человека в разделе «Люди»."
                                                 : "Выберите человека выше, затем нажмите «Добавить»."))
                    } else {
                        List(selection: Binding(get: { model.selection?.id }, set: { id in
                            model.select(model.rows.first { $0.id == id })
                        })) {
                            ForEach(model.rows) { entry in
                                HStack(spacing: TraceSpacing.related) {
                                    TraceGlyph(symbol: entry.kind == "goal" ? "target" : "lock.doc", tint: .purple)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(TraceMarkdown.summary(entry.body)).font(.body.weight(.medium)).lineLimit(2)
                                        Text(label(entry)).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 4)
                                .tag(entry.id)
                            }
                        }
                        .listStyle(.inset)
                        .scrollContentBackground(.hidden)
                    }
                    if model.nextCursor != nil {
                        Button("Показать ещё") { Task { await model.load(append: true) } }
                            .disabled(model.busy)
                    }
                }
                .background(TraceTheme.paper)
            } detail: {
                if let entry = model.selection {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 11) {
                            TraceSectionHeading(label(entry), symbol: "lock.doc", tint: .purple)
                            Button("Изменить", systemImage: "square.and.pencil") { edit(entry) }
                                .traceAction()
                                .help("Изменить личную запись")
                                .disabled(model.busy)
                            Text(TraceMarkdown.summary(entry.body)).font(.system(size: 15)).lineSpacing(4)
                                .textSelection(.enabled).smokeRenderedLabel(entry.body)
                                .tracePanel()
                            if entry.kind == "goal" {
                                Divider()
                                Text("Результат").font(.headline)
                                if let result = entry.goalResult {
                                    Text(TraceMarkdown.summary(result)).textSelection(.enabled)
                                } else {
                                    Text("Результат пока не записан").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                    }
                } else {
                    ContentUnavailableView("Выберите запись", systemImage: "doc.text")
                }
            }
        }
        .task { await reload() }
        .sheet(isPresented: $editing) { editor }
    }

    private func reload() async {
        if model.people.isEmpty { await model.loadPeople() }
        await model.load()
    }

    private func label(_ entry: TraceEntry) -> String {
        switch entry.kind {
        case "goal": "Цель"
        case "feedback": "Обратная связь"
        case "meeting": "Встреча"
        default: "Личная запись"
        }
    }

    private func create(_ kind: PersonalNoteKind) {
        editingEntry = nil
        creationKind = kind
        draft = PersonalDraft()
        editing = true
    }

    private func edit(_ entry: TraceEntry) {
        editingEntry = entry
        draft = PersonalDraft(entry: entry)
        editing = true
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editingEntry.map(label) ?? creationKind.title).font(.title2.weight(.semibold))
            TraceMarkdownEditor(text: $draft.body, label: "Текст личной записи", minHeight: 92)
                .disabled(saving)
            if editingEntry?.kind == "goal" {
                Text("Результат").font(.headline)
                TraceMarkdownEditor(text: $draft.goalResult, label: "Результат цели", minHeight: 70)
                    .disabled(saving)
            }
            if let error = model.formError {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Отмена") { if !saving { editing = false } }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("Сохранить") {
                    guard !saving, !model.busy else { return }
                    saving = true
                    let submitted = draft
                    let entry = editingEntry
                    let kind = creationKind
                    let person = model.person
                    Task {
                        defer { saving = false }
                        if let entry {
                            if await model.update(entry, draft: submitted) { editing = false }
                        } else if let person, await model.create(submitted, kind: kind, person: person) {
                            editing = false
                        }
                    }
                }
                .traceAction(primary: true)
                .disabled(saving || model.busy || TraceMarkdown.canonicalSource(draft.body).isEmpty)
            }
        }
        .padding(18)
        .frame(minWidth: 420)
        .interactiveDismissDisabled(saving)
    }
}
