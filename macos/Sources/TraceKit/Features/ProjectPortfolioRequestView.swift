import AppKit
import SwiftUI

struct ProjectPortfolioRequestView: View {
    @Binding var draft: ProjectPortfolioRequest
    let isCurrent: () -> Bool
    let back: () -> Void
    @State private var replacement: ProjectPortfolioRequest?
    @State private var confirmChange = false
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            HStack {
                Button("К портфелю", systemImage: "chevron.left") { change(to: nil) }
                    .keyboardShortcut(.cancelAction)
                    .smokeRenderedLabel("portfolio-back")
                Text("Запросить статус")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(draft.row.title).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
            }
            HStack(spacing: TraceSpacing.related) {
                Text("Ответственный").font(.headline)
                ScrollView(.horizontal) {
                    HStack(spacing: TraceSpacing.inline) {
                        ForEach(draft.owners) { owner in
                            let selected = owner.id == draft.owner.id
                            Button(owner.label) {
                                guard !selected else { return }
                                var next = draft
                                next.selectOwner(owner.id)
                                change(to: next)
                            }
                            .traceAction(primary: selected)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .smokeRenderedLabel("portfolio-owner:" + owner.id.uuidString)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .scrollIndicators(.automatic)
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: TraceSpacing.panel) {
                tasks
                    .frame(minWidth: 240, maxWidth: 340)
                editor
                    .frame(maxWidth: .infinity)
            }
            Divider()
            HStack {
                Text(isCurrent() ? notice ?? "Скопируйте текст и отправьте его самостоятельно."
                     : "Проверьте подключение (⌘R). Черновик сохранён в памяти.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Скопировать", systemImage: "doc.on.doc", action: copy)
                    .traceAction(primary: true)
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .help("Скопировать сообщение (⇧⌘C)")
                    .disabled(!draft.canCopy || !isCurrent())
                    .smokeRenderedLabel("portfolio-copy")
            }
        }
        .onChange(of: draft.text) { notice = nil }
        .alert(replacement == nil ? "Вернуться без сохранения правок?" : "Заменить отредактированный текст?",
               isPresented: $confirmChange) {
            Button(replacement == nil ? "Вернуться" : "Заменить", role: .destructive) {
                apply(replacement)
                replacement = nil
            }
            Button("Оставить текст", role: .cancel) { replacement = nil }
        }
    }

    private var tasks: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Text("Выбрано \(draft.selected.count) из \(draft.owner.tasks.count)")
                .font(.headline)
                .smokeRenderedLabel("portfolio-selected:\(draft.selected.count)")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(draft.owner.tasks) { task in
                        if task.id != draft.owner.tasks.first?.id { Divider() }
                        Toggle(isOn: Binding(
                            get: { draft.selected.contains(task.id) },
                            set: { _ in
                                var next = draft
                                next.toggle(task.id)
                                change(to: next)
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(TraceMarkdown.summary(task.entry.body)).lineLimit(2)
                                Text(draft.deadline(task))
                                    .font(.callout)
                                    .foregroundStyle(draft.owner.overdue.contains(task.id) ? Color.red : Color.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, TraceSpacing.inline)
                            .contentShape(Rectangle())
                        }
                        .toggleStyle(.checkbox)
                        .smokeRenderedLabel("portfolio-task:" + task.id.uuidString)
                    }
                }
                .padding(.horizontal, TraceSpacing.related)
            }
            .id(draft.owner.id)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: TraceRadius.row))
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Text(draft.selected.isEmpty ? "Выберите поручения" : "Текст сообщения")
                .font(.headline)
            TextEditor(text: $draft.text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(TraceSpacing.inline)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: TraceRadius.row))
                .disabled(draft.selected.isEmpty)
                .accessibilityLabel("Текст сообщения")
                .smokeRenderedLabel("portfolio-editor")
        }
    }

    private func change(to next: ProjectPortfolioRequest?) {
        if draft.hasUnsavedEdits {
            replacement = next
            confirmChange = true
        } else {
            apply(next)
        }
    }

    private func apply(_ next: ProjectPortfolioRequest?) {
        notice = nil
        if let next { draft = next }
        else { back() }
    }

    private func copy() {
        guard isCurrent(), draft.canCopy else { return }
        #if TRACE_RELEASE_SMOKE
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("portfolio-request.txt")
        do {
            try draft.text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            notice = "Ошибка копирования"
            return
        }
        #else
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(draft.text, forType: .string) else {
            notice = "Ошибка копирования"
            return
        }
        #endif
        draft.markCopied()
        notice = "Скопировано"
    }
}
