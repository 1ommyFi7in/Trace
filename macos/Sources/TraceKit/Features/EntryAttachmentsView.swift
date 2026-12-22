import AppKit
import SwiftUI

struct EntryAttachmentsView: View {
    let resources: EntryResources
    let entry: TraceEntry
    @State private var removal: TraceAttachment?
    @State private var confirmRemove = false

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack {
                Text("Вложения").font(.headline).accessibilityAddTraits(.isHeader).smokeRenderedLabel("Вложения")
                Spacer()
                ViewThatFits(in: .horizontal) {
                    addButton.fixedSize()
                    addButton.labelStyle(.iconOnly)
                }
            }
            ForEach(resources.attachments) { file in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(file.filename)
                            .lineLimit(2)
                            .help(file.filename)
                            .smokeRenderedLabel(file.filename)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .layoutPriority(1)
                    Spacer()
                    Button("Сохранить файл…", systemImage: "arrow.down.to.line") { selectDestination(file) }
                        .labelStyle(.iconOnly)
                        .help("Сохранить файл…")
                    Button("Удалить вложение", systemImage: "trash") {
                        removal = file
                        confirmRemove = true
                    }
                    .labelStyle(.iconOnly)
                    .help("Удалить вложение")
                }
                .disabled(resources.busy)
            }
            if resources.attachmentCursor != nil {
                Button("Показать ещё") { Task { await resources.loadAttachments(for: entry, append: true) } }
                    .disabled(resources.busy)
            }
            if let url = resources.savedFile {
                Button("Открыть сохранённый файл") { NSWorkspace.shared.open(url) }
            }
            if let error = resources.error {
                TraceNotice(message: error)
                Button("Обновить вложения") { Task { await resources.loadAttachments(for: entry) } }
                    .disabled(resources.busy)
            }
        }
        .task(id: AttachmentScope(id: entry.id, isPrivate: entry.isPrivate)) {
            await resources.loadAttachments(for: entry)
        }
        .confirmationDialog("Удалить вложение из записи?", isPresented: $confirmRemove) {
            if let removal {
                Button("Удалить вложение", role: .destructive) { Task { await resources.remove(removal, from: entry) } }
            }
        }
    }

    private var addButton: some View {
        Button("Добавить файл…", systemImage: "paperclip", action: selectSource)
            .traceAction()
            .help("Добавить файл…")
            .accessibilityLabel("Добавить файл")
            .disabled(resources.busy)
    }

    private struct AttachmentScope: Equatable {
        let id: UUID
        let isPrivate: Bool
    }

    private func selectSource() {
        let panel = NSOpenPanel()
        panel.title = "Добавить вложение"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.begin { answer in
            if answer == .OK, let url = panel.url { Task { await resources.add(url, for: entry) } }
        }
    }

    private func selectDestination(_ item: TraceAttachment) {
        let panel = NSSavePanel()
        panel.title = "Сохранить вложение"
        panel.nameFieldStringValue = item.filename.contains("/") || item.filename.contains("\\") ? "Вложение" : item.filename
        panel.canCreateDirectories = true
        panel.begin { answer in
            if answer == .OK, let url = panel.url { Task { await resources.save(item, to: url, for: entry) } }
        }
    }
}
