import SwiftUI

struct FocusInspector: View {
    let entry: TraceEntry
    let model: FocusModel
    let editDates: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(TraceMarkdown.summary(entry.body))
                .font(.system(size: 17, weight: .semibold)).lineLimit(3)
                .accessibilityAddTraits(.isHeader)
            field("Срок", value: date(entry.dueAt) ?? "Без срока")
            if let id = entry.ownerId, let person = model.people.first(where: { $0.id == id }) {
                field("Ответственный", value: person.name)
            }
            if let id = entry.projectId, let project = model.projects.first(where: { $0.id == id }) {
                field("Проект", value: project.title)
            }
            if let followUp = date(entry.followUpAt) { field("Напоминание", value: followUp) }
            Button("Изменить срок", action: editDates)
                .traceAction()
                .disabled(model.busy)
        }
        .padding(17)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TraceTheme.soft, in: RoundedRectangle(cornerRadius: TraceRadius.editor))
    }

    private func field(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(TraceTheme.muted)
            Text(value).font(.system(size: 13, weight: .medium)).lineLimit(2)
                .padding(.horizontal, 10).padding(.vertical, 7)
        }
    }

    private func date(_ raw: String?) -> String? {
        var format = Date.FormatStyle.dateTime.day().month(.wide).hour().minute().locale(Locale(identifier: "ru_RU"))
        format.timeZone = model.calendarZone
        return focusDate(raw)?.formatted(format)
    }
}
