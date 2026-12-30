import SwiftUI

struct CommitmentTimeline: View {
    let model: CommitmentModel
    let snapshot: CommitmentSnapshot
    let client: CoreClient
    @Environment(\.timeZone) private var zone

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.panel) {
            Label("История", systemImage: "clock.arrow.circlepath")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .smokeRenderedLabel("commitment-history")
            if model.events.isEmpty && model.error == nil {
                Text("Для этой записи пока нет истории изменений.")
                    .foregroundStyle(TraceTheme.muted)
            }
            ForEach(model.events) { event in
                HStack(alignment: .top, spacing: TraceSpacing.related) {
                    TraceGlyph(symbol: symbol(event), tint: event.event == "completed" ? TraceTheme.ocean : TraceTheme.accent)
                    VStack(alignment: .leading, spacing: 5) {
                        TraceChoiceRow {
                            Text(title(event)).font(.body.weight(.semibold))
                            Text(date(event.at)).font(.caption).foregroundStyle(TraceTheme.muted)
                        }
                        if event.fromDueAt != event.dueAt {
                            Text("Срок  \(change(event.fromDueAt, event.dueAt))")
                        }
                        if event.fromFollowUpAt != event.followUpAt {
                            Text("Повторный контакт  \(change(event.fromFollowUpAt, event.followUpAt))")
                        }
                        if event.fromOwnerId != event.ownerId {
                            let old = event.event == "created" ? "" : snapshot.owner(event.fromOwnerId) + " → "
                            Text("Ответственный  \(old)\(snapshot.owner(event.ownerId))")
                        }
                        if let result = event.result {
                            TraceMarkdownPreview(source: result)
                                .textSelection(.enabled)
                                .smokeRenderedLabel("commitment-outcome")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .smokeRenderedLabel("commitment-event:\(event.revision)")
            }
            if model.cursor != nil {
                Button("Показать ещё") { Task { await model.load(client, more: true) } }
                    .traceAction()
                    .disabled(model.busy)
            }
        }
        .tracePanel()
    }

    private func title(_ event: CommitmentEvent) -> String {
        switch event.event {
        case "created": "Создано"
        case "completed": "Выполнено"
        case "reopened": "Открыто заново"
        case "changed" where event.fromDueAt != nil && event.dueAt != nil && event.fromDueAt != event.dueAt:
            "Срок перенесён"
        default: "Изменено"
        }
    }

    private func symbol(_ event: CommitmentEvent) -> String {
        switch event.event {
        case "created": "plus"
        case "completed": "checkmark"
        case "reopened": "arrow.uturn.backward"
        default: "pencil"
        }
    }

    private func date(_ raw: String) -> String {
        focusDate(raw).map { commitmentDate($0, zone) } ?? raw
    }

    private func change(_ old: String?, _ new: String?) -> String {
        let before = old.map { date($0) + " → " } ?? ""
        return before + (new.map(date) ?? "снято")
    }
}

struct CommitmentCompletionSheet: View {
    @Bindable var model: CommitmentModel
    let focus: FocusModel
    @Environment(\.dismiss) private var dismiss
    @State private var focused = true

    var body: some View {
        let text = TraceMarkdown.canonicalSource(model.result)
        let count = text.unicodeScalars.count
        let valid = count <= CommitmentCompletion.limit && !text.utf8.contains(0)
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Text("Завершить договорённость")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let item = model.selected {
                Text(TraceMarkdown.plainTitle(item.entry.body, limit: 150) ?? "Договорённость")
                    .lineLimit(2)
                    .foregroundStyle(TraceTheme.muted)
            }
            TraceMarkdownEditor(text: $model.result, label: "Результат", minHeight: 140,
                                focus: $focused, accessibilityID: "commitment-result",
                                placeholder: "Что получилось? Можно оставить пустым.")
                .frame(height: 200)
                .disabled(model.saving)
            HStack {
                Text("Результат сохранится в истории общей записи.")
                Spacer()
                Text("\(count) / 2000").monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(valid ? TraceTheme.muted : TraceTheme.danger)
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(TraceTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Отмена") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .traceAction()
                Button("Завершить") {
                    Task { if await model.changeStatus(focus) { dismiss() } }
                }
                .keyboardShortcut(.defaultAction)
                .traceAction(primary: true)
                .disabled(!valid || model.busy)
                .smokeRenderedLabel("commitment-confirm-finish")
            }
            .disabled(model.saving)
        }
        .padding(TraceSpacing.section)
        .frame(width: 460)
        .interactiveDismissDisabled(model.saving)
    }
}
