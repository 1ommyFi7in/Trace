import SwiftUI

struct PlannerConfirmation: View {
    @State var change: PlannerChange
    let zone: TimeZone
    let submit: (PlannerChange) async -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.panel) {
            Text(change.due == nil ? "Завершить поручения" : "Изменить срок")
                .font(.title2.weight(.semibold))
            Text("Выбрано · \(change.tasks.count)").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    ForEach(change.tasks) { task in
                        Text(TraceMarkdown.summary(task.entry.body)).lineLimit(2)
                            .smokeRenderedLabel("planner-confirm-task:" + task.id.uuidString)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(180, CGFloat(change.tasks.count) * 40))
            if let due = Binding($change.due) {
                DatePicker("Новый срок", selection: due, displayedComponents: [.date, .hourAndMinute])
                    .smokeRenderedLabel("planner-date")
                Text(zone.identifier).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Отмена", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction).smokeRenderedLabel("planner-cancel")
                Button(change.due == nil ? "Завершить" : "Перенести") {
                    var confirmed = change
                    if let due = change.due {
                        confirmed.due = Date(timeIntervalSince1970: floor(due.timeIntervalSince1970 / 60) * 60)
                    }
                    dismiss()
                    Task { await submit(confirmed) }
                }
                .keyboardShortcut(.defaultAction)
                .traceAction(primary: true)
                .smokeRenderedLabel("planner-confirm")
            }
        }
        .padding(TraceSpacing.page)
        .frame(width: 440)
        .environment(\.timeZone, zone)
    }
}
