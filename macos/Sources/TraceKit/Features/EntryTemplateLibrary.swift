import SwiftUI

struct EntryTemplateLibrary: View {
    let scope: SharedSearchScope
    let zone: TimeZone
    let isCurrent: () -> Bool
    let insert: (EntryTemplate, Date) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var custom: [EntryTemplate] = []
    @State private var selected = EntryTemplate.builtIn[0].id
    @State private var editing: EntryTemplate?
    @State private var confirmDelete = false
    @State private var error: String?
    @State private var canEdit = false
    @State private var previewTime = Date()

    private var current: EntryTemplate {
        (EntryTemplate.builtIn + custom).first { $0.id == selected } ?? EntryTemplate.builtIn[0]
    }

    private var store: EntryTemplateStore? {
        #if TRACE_RELEASE_SMOKE
        nil
        #else
        EntryTemplateStore(scope: scope)
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            TraceSectionHeading("Шаблоны", symbol: "doc.on.doc", tint: .indigo)
            if let error { TraceNotice(message: error) }
            if let draft = Binding($editing) {
                editor(draft)
            } else {
                library
            }
        }
        .padding(TraceSpacing.section)
        .frame(width: 480)
        .onAppear {
            guard isCurrent() else { return }
            do {
                custom = try store?.load() ?? []
                canEdit = true
            } catch {
                self.error = "Не удалось прочитать свои шаблоны. Доступны готовые."
            }
        }
        .confirmationDialog("Удалить шаблон «\(current.title)»?", isPresented: $confirmDelete) {
            Button("Удалить", role: .destructive) {
                if persist(custom.filter { $0.id != selected }) {
                    selected = EntryTemplate.builtIn[0].id
                }
            }
            Button("Отмена", role: .cancel) {}
        }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            HStack {
                Picker("Шаблон", selection: $selected) {
                    ForEach(EntryTemplate.builtIn) { item in
                        Text(item.title).tag(item.id)
                    }
                    if !custom.isEmpty {
                        Divider()
                        ForEach(custom) { item in
                            Text(item.title).tag(item.id)
                        }
                    }
                }
                .labelsHidden()
                .onChange(of: selected) { _, _ in
                    previewTime = Date()
                    error = nil
                }
                Spacer()
                Button("Новый", systemImage: "plus") {
                    editing = EntryTemplate(title: "", body: "")
                    error = nil
                }
                .disabled(!canEdit || !isCurrent())
                .smokeRenderedLabel("quick-entry-template-new")
                if custom.contains(where: { $0.id == selected }) {
                    Button("Изменить", systemImage: "pencil") { editing = current }
                        .labelStyle(.iconOnly)
                        .help("Изменить шаблон")
                    Button("Удалить", systemImage: "trash") { confirmDelete = true }
                        .labelStyle(.iconOnly)
                        .help("Удалить шаблон")
                }
            }
            ScrollView {
                TraceMarkdownPreview(source: current.expanded(at: previewTime, zone: zone))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(TraceSpacing.related)
            }
            .frame(height: 190)
            .traceEditor(focused: false)
            HStack {
                Text("Добавится в конец черновика").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Вставить") {
                    guard isCurrent() else { return }
                    if insert(current, previewTime) {
                        dismiss()
                    } else {
                        error = "Запись с шаблоном превысит 16 КиБ. Сократите текст."
                    }
                }
                .traceAction(primary: true)
                .keyboardShortcut(.defaultAction)
                .disabled(!isCurrent())
                .smokeRenderedLabel("quick-entry-template-insert")
            }
        }
    }

    private func editor(_ draft: Binding<EntryTemplate>) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            TextField("Название шаблона", text: draft.title)
                .textFieldStyle(.roundedBorder)
            TraceMarkdownEditor(text: draft.body, label: "Текст шаблона", minHeight: 160)
                .frame(height: 200)
            Text("{{date}} — сегодня, {{tomorrow}} — завтра, {{time}} — время")
                .font(.callout).foregroundStyle(.secondary)
            Text("Свои шаблоны сохраняются на этом Mac для текущей базы.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Отмена") {
                    editing = nil
                    error = nil
                }
                .keyboardShortcut(.cancelAction)
                Button("Сохранить шаблон") {
                    var item = draft.wrappedValue
                    item.title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard item.isValid else {
                        error = "Укажите название до 80 символов и текст до 16 КиБ."
                        return
                    }
                    var updated = custom
                    if let index = updated.firstIndex(where: { $0.id == item.id }) {
                        updated[index] = item
                    } else {
                        updated.append(item)
                    }
                    if persist(updated) {
                        selected = item.id
                        editing = nil
                        previewTime = Date()
                    }
                }
                .traceAction(primary: true)
                .disabled(!isCurrent())
            }
        }
    }

    private func persist(_ updated: [EntryTemplate]) -> Bool {
        guard isCurrent() else { return false }
        do {
            try store?.save(updated, replacing: custom)
            custom = updated
            error = nil
            return true
        } catch {
            self.error = "Не удалось сохранить шаблоны. Проверьте права доступа или откройте библиотеку заново."
            return false
        }
    }
}
