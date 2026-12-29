import SwiftUI

struct EntryLinksEditor: View {
    let inbox: InboxModel
    let entry: TraceEntry
    var expansionRequest = 0
    @State private var showPeople = false

    private var resources: EntryResources { inbox.resources }

    private func durations(_ selected: Int?) -> [Int] {
        var values = [15, 30, 45, 60, 90, 120, 180, 240, 300, 360, 420, 480]
        if let selected, !values.contains(selected) { values.append(selected) }
        return values.sorted()
    }

    var body: some View {
        DisclosureGroup("Тип записи и связи", isExpanded: $showPeople) {
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                Picker("Тип", selection: Binding(get: { inbox.links?.kind ?? entry.kind },
                                                 set: { inbox.links?.changeKind($0) })) {
                    ForEach(kinds, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                }
                if let links = inbox.links, links.supportsDuration {
                    if links.kind == "meeting" {
                        Picker("Формат", selection: Binding(get: { inbox.links?.meetingType },
                                                          set: { inbox.links?.meetingType = $0 })) {
                            Text("Не указан").tag(String?.none)
                            ForEach(MeetingType.allCases) { Text($0.title).tag(Optional($0.rawValue)) }
                        }
                    }
                    Picker(links.kind == "meeting" ? "Длительность" : "Оценка",
                           selection: Binding(get: { inbox.links?.durationMinutes },
                                              set: { inbox.links?.durationMinutes = $0 })) {
                        Text("Не указана").tag(Int?.none)
                        ForEach(durations(links.durationMinutes), id: \.self) { value in
                            Text(value.isMultiple(of: 60) ? "\(value / 60) ч" : "\(value) мин").tag(Optional(value))
                        }
                    }
                    .smokeRenderedLabel("entry-duration")
                }
                Picker("Проект", selection: Binding(get: { inbox.links?.projectID }, set: { inbox.links?.projectID = $0 })) {
                    Text("Без проекта").tag(UUID?.none)
                    ForEach(resources.projects.filter { $0.archivedAt == nil || $0.id == entry.projectId }) {
                        Text($0.title + ($0.archivedAt == nil ? "" : " · архив")).tag(Optional($0.id))
                    }
                    if let id = inbox.links?.projectID, !resources.projects.contains(where: { $0.id == id }) {
                        Text("Текущая связь").tag(Optional(id))
                    }
                }
                Picker("Ответственный", selection: Binding(get: { inbox.links?.ownerID }, set: { inbox.links?.ownerID = $0 })) {
                    Text("Без ответственного").tag(UUID?.none)
                    ForEach(resources.people.filter { $0.archivedAt == nil || $0.id == entry.ownerId }) {
                        Text(personLabel($0)).tag(Optional($0.id))
                    }
                    if let id = inbox.links?.ownerID, !resources.people.contains(where: { $0.id == id }) {
                        Text("Текущий ответственный").tag(Optional(id))
                    }
                }
                Picker("Родительская запись", selection: Binding(get: { inbox.links?.parentID }, set: { inbox.links?.parentID = $0 })) {
                    Text("Без родителя").tag(UUID?.none)
                    ForEach(resources.parents.filter { $0.id != entry.id }) { parent in
                        Text(verbatim: TraceMarkdown.plainTitle(parent.body, limit: 70) ?? "Запись").tag(Optional(parent.id))
                    }
                    if let id = inbox.links?.parentID, !resources.parents.contains(where: { $0.id == id }) {
                        Text("Текущая связь").tag(Optional(id))
                    }
                }
                DisclosureGroup("Участники") {
                    if resources.people.isEmpty {
                        Text("Нет людей для выбора").foregroundStyle(.secondary)
                    }
                    ForEach(resources.people.filter { $0.archivedAt == nil || entry.participants.contains($0.id) }) { person in
                        Toggle(personLabel(person), isOn: Binding(
                            get: { inbox.links?.participantIDs.contains(person.id) == true },
                            set: { added in
                                if added { inbox.links?.participantIDs.insert(person.id) }
                                else { inbox.links?.participantIDs.remove(person.id) }
                            }
                        ))
                    }
                }
                TraceChoiceRow {
                    if resources.peopleCursor != nil {
                        Button("Ещё люди") { Task { await resources.more(.people) } }
                    }
                    if resources.projectCursor != nil {
                        Button("Ещё проекты") { Task { await resources.more(.projects) } }
                    }
                    if resources.parentCursor != nil {
                        Button("Ещё записи") { Task { await resources.more(.parents) } }
                    }
                }
                .buttonStyle(.link)
                if let error = resources.catalogError {
                    Text(error).foregroundStyle(.orange)
                    Button("Повторить загрузку") { Task { await resources.loadCatalog() } }
                }
            }
            .padding(.top, TraceSpacing.inline)
        }
        .onChange(of: showPeople) { _, opened in
            if opened { Task { await resources.loadCatalog() } }
        }
        .onChange(of: expansionRequest) { _, _ in showPeople = true }
        .disabled(inbox.busy || resources.busy)
    }

    private func personLabel(_ person: TracePerson) -> String {
        person.pickerLabel(in: resources.people)
    }

    private var kinds: [(rawValue: String, label: String)] {
        let editable = [("inbox", "Входящая"), ("action", "Действие"), ("waiting", "Ожидание"),
                        ("risk", "Риск"), ("decision", "Решение")]
        if editable.contains(where: { $0.0 == entry.kind }) { return editable }
        let label: String
        switch entry.kind {
        case "meeting": label = "Встреча"
        case "feedback": label = "Обратная связь"
        case "goal": label = "Цель"
        default: label = entry.kind
        }
        return editable + [(entry.kind, label)]
    }
}
