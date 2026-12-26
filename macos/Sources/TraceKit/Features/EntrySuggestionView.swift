import SwiftUI

struct EntrySuggestionView: View {
    let suggestion: EntrySuggestion
    let isPrivate: Bool
    let applied: EntrySelection?
    let timeZone: String
    let apply: (EntrySelection) -> Void
    let clear: () -> Void
    @State private var expanded = false
    @State private var choice: EntrySelection?

    private var proposed: EntrySelection { suggestion.selection(isPrivate: isPrivate) }
    private var warnings: [String] {
        var messages = suggestion.warnings
        if suggestion.kind != "inbox" && proposed.kind == "inbox" && !messages.contains(requirement) {
            messages.append(requirement)
        }
        return messages
    }

    private var summary: String {
        let selected = applied ?? proposed
        var labels = [EntryPresentation.presentation(selected.kind).title]
        if let project = selected.project { labels.append(project.name) }
        labels += selected.people.map(\.name)
        if let owner = selected.owner { labels.append("Ответственный: " + owner.name) }
        if applied == nil || selected.dueAt != nil { labels.append(suggestion.dateTime) }
        if applied == nil {
            if let epic = suggestion.epic { labels.append("Эпик: " + epic) }
            if let feature = suggestion.feature { labels.append("Фича: " + feature) }
        }
        return labels.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: TraceSpacing.inline) {
            if applied != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            if let first = warnings.first {
                let explanation = warnings.joined(separator: "\n")
                Label(first, systemImage: "exclamationmark.triangle.fill")
                    .lineLimit(1)
                    .layoutPriority(1)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Предупреждение: \(explanation)")
                    .help(explanation)
            }
            Text(verbatim: summary)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(applied == nil ? .secondary : .primary)
                .accessibilityIdentifier("quick-entry-suggestion")
                .smokeRenderedLabel("quick-entry-suggestion")
            Spacer(minLength: 0)
            Button("Подробнее") {
                choice = applied ?? proposed
                expanded = true
            }
            .accessibilityIdentifier("quick-entry-details")
            .popover(isPresented: $expanded) {
                if let selection = Binding($choice) { details(selection) }
            }
            if applied != nil {
                Button("Снять", action: clear)
                    .accessibilityIdentifier("quick-entry-clear")
                    .smokeRenderedLabel("quick-entry-clear")
            } else if !proposed.isEmpty {
                Button("Применить") { apply(proposed) }
                    .accessibilityIdentifier("quick-entry-apply")
                    .smokeRenderedLabel("quick-entry-apply")
            }
        }
        .font(.callout)
        .controlSize(.small)
    }

    private func details(_ selected: Binding<EntrySelection>) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            ScrollView {
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    Text(verbatim: suggestion.title).font(.headline)
                    if let feature = suggestion.feature { Text("Фича: \(feature)") }
                    if let epic = suggestion.epic { Text("Эпик: \(epic)") }
                    if suggestion.kind != "inbox" {
                        Toggle(EntryPresentation.presentation(suggestion.kind).title, isOn: Binding(
                            get: { selected.wrappedValue.kind == suggestion.kind },
                            set: { selected.wrappedValue.kind = $0 ? suggestion.kind : "inbox" }
                        ))
                        .disabled(proposed.kind == "inbox")
                        if proposed.kind == "inbox" {
                            Text(requirement).foregroundStyle(.secondary)
                        }
                    }
                    if let project = suggestion.project {
                        Toggle("Проект: \(project.name)", isOn: Binding(
                            get: { selected.wrappedValue.project != nil },
                            set: { selected.wrappedValue.project = $0 ? project : nil }
                        ))
                    }
                    if let owner = suggestion.owner {
                        Toggle("Ответственный: \(owner.name)", isOn: Binding(
                            get: { selected.wrappedValue.owner != nil },
                            set: { enabled in
                                selected.wrappedValue.owner = enabled ? owner : nil
                                if !enabled && selected.wrappedValue.kind == "waiting" {
                                    selected.wrappedValue.kind = "inbox"
                                }
                            }
                        ))
                    }
                    ForEach(suggestion.people) { person in
                        Toggle("Участник: \(person.name)", isOn: Binding(
                            get: { selected.wrappedValue.people.contains(person) },
                            set: { enabled in
                                if enabled { selected.wrappedValue.people.append(person) }
                                else {
                                    selected.wrappedValue.people.removeAll { $0 == person }
                                    if selected.wrappedValue.kind == "meeting" && selected.wrappedValue.people.isEmpty {
                                        selected.wrappedValue.kind = "inbox"
                                    }
                                }
                            }
                        ))
                    }
                    if let date = suggestion.dueAt {
                        Toggle("\(suggestion.dateTime) · \(timeZone)", isOn: Binding(
                            get: { selected.wrappedValue.dueAt != nil },
                            set: { selected.wrappedValue.dueAt = $0 ? date : nil }
                        ))
                    } else if !suggestion.dateTime.isEmpty {
                        Text("\(suggestion.dateTime) · Для срока нужны дата и время.")
                    }
                    ForEach(suggestion.warnings.indices, id: \.self) { index in
                        Text(verbatim: suggestion.warnings[index]).foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)
            HStack {
                Spacer()
                Button("Закрыть") { expanded = false }
                Button("Применить") {
                    if selected.wrappedValue.isEmpty { clear() }
                    else { apply(selected.wrappedValue) }
                    expanded = false
                }
                .disabled(selected.wrappedValue.isEmpty && applied == nil ||
                          !selected.wrappedValue.isValid(isPrivate: isPrivate))
            }
        }
        .padding(TraceSpacing.section)
        .frame(width: 340)
    }

    private var requirement: String {
        switch suggestion.kind {
        case "goal": "Для цели включите приватность."
        case "meeting": "Для встречи нужен хотя бы один участник."
        default: "Для ожидания нужен ответственный."
        }
    }
}
