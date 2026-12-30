import SwiftUI

extension OverviewMeeting {
    static func upcomingBrief(in meetings: [Self], at now: Date) -> Self? {
        meetings.filter {
            $0.meeting.scheduled && !$0.meeting.completed && $0.meeting.meetingType == "oneOnOne"
                && (0...900).contains($0.date.timeIntervalSince(now))
        }.min { $0.date < $1.date }
    }
}

private struct BriefRequest: Equatable {
    let scope: SharedSearchScope
    let id: UUID
    let date: Date
    let changes: Int
}

private struct PreparedConversation: Identifiable {
    let request: BriefRequest
    let person: TracePerson
    let meeting: TraceEntry
    let draft: String
    var id: UUID { meeting.id }
}

struct UpcomingBriefView: View {
    let workspace: WorkspaceModel
    let now: Date
    let zone: TimeZone
    @State private var ready: PreparedConversation?
    @State private var editing: PreparedConversation?
    @State private var failed: BriefRequest?
    @State private var retry = 0

    private var request: BriefRequest? {
        guard let scope = workspace.sharedSearchScope,
              let next = OverviewMeeting.upcomingBrief(in: workspace.overview.meetings.items, at: now) else { return nil }
        return BriefRequest(scope: scope, id: next.id, date: next.date, changes: workspace.entryChange)
    }

    var body: some View {
        let target = request
        VStack(alignment: .leading, spacing: 0) {
            if let target, let ready, ready.request == target {
                TraceChoiceRow {
                    Label("1:1 · " + ready.person.name, systemImage: "person.2")
                        .font(.headline).lineLimit(2)
                    Spacer(minLength: 0)
                    if workspace.inbox.hasChanges && workspace.inbox.selection == ready.id {
                        Text("Сначала сохраните правки этой встречи во «Входящих».")
                            .font(.callout).foregroundStyle(TraceTheme.muted)
                    } else {
                        Button("Посмотреть повестку") { editing = ready }
                            .traceAction(primary: true)
                            .disabled(!workspace.canPrepareMeeting(ready.id))
                            .smokeRenderedLabel("overview-brief")
                    }
                }
                .tracePanel()
            } else if let target, failed == target {
                Button("Подготовить 1:1 повторно", systemImage: "arrow.clockwise") { retry += 1 }
                    .traceAction()
            }
        }
        .task(id: target) { await prepare(target) }
        .onChange(of: retry) { _, _ in Task { await prepare(target) } }
        .sheet(item: $editing) { snapshot in
            ScheduledConversationEditor(snapshot: snapshot, workspace: workspace)
        }
        .onChange(of: workspace.lastKnownScope) { _, scope in
            if let scope, editing?.request.scope != scope { editing = nil }
        }
    }

    private func prepare(_ target: BriefRequest?) async {
        ready = nil
        failed = nil
        guard let target else { return }
        do {
            let client = workspace.client
            let meeting = try await client.readEntry(id: target.id, isPrivate: false)
            guard !meeting.isPrivate, meeting.kind == "meeting", meeting.meetingType == "oneOnOne",
                  meeting.id == target.id, meeting.doneAt == nil, focusDate(meeting.dueAt) == target.date,
                  meeting.participants.count == 1, let id = meeting.participants.first,
                  case .person(let person) = try await client.directoryItem(.people, id: id),
                  person.id == id, person.archivedAt == nil, !Task.isCancelled, request == target else { return }
            let heading = "\n\n## Повестка 1:1\n"
            var draft = meeting.body
            if !draft.contains(heading) {
                let brief = try await client.oneOnOneBrief(personID: id, now: now, excluding: meeting.id)
                let agenda = brief.markdown(person: person, zone: zone)
                let content = agenda.hasPrefix("# 1:1") ? String(agenda.drop(while: { $0 != "\n" })) : agenda
                draft += heading + content.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !Task.isCancelled, request == target else { return }
            ready = PreparedConversation(request: target, person: person, meeting: meeting, draft: draft)
        } catch {
            if !Task.isCancelled, request == target { failed = target }
        }
    }
}

private struct ScheduledConversationEditor: View {
    let snapshot: PreparedConversation
    let workspace: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var focused = true
    @State private var saving = false
    @State private var error: String?
    @State private var confirmDiscard = false

    init(snapshot: PreparedConversation, workspace: WorkspaceModel) {
        self.snapshot = snapshot
        self.workspace = workspace
        _text = State(initialValue: snapshot.draft)
    }

    var body: some View {
        let draft = CaptureDraft(body: text)
        let available = workspace.sharedSearchScope == snapshot.request.scope && workspace.canPrepareMeeting(snapshot.id)
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Text("1:1 · " + snapshot.person.name).font(.title2.weight(.semibold))
            Text("Повестка сохранится в записи этой встречи. Существующие поручения останутся на месте.")
                .foregroundStyle(TraceTheme.muted)
            TraceMarkdownEditor(text: $text, label: "Повестка и итоги", minHeight: 180, focus: $focused,
                                accessibilityID: "scheduled-brief-body", placeholder: "Что обсудить?")
                .frame(minHeight: 240, idealHeight: 355)
                .disabled(saving)
            if let error { TraceNotice(message: error) }
            if !draft.isValid { TraceNotice(message: "Введите текст объёмом до 16 КБ.") }
            HStack {
                Button("Закрыть") {
                    if text == snapshot.draft { dismiss() } else { confirmDiscard = true }
                }
                .keyboardShortcut(.cancelAction)
                .traceAction()
                Spacer()
                Button("Сохранить в этой встрече") {
                    saving = true
                    Task {
                        defer { saving = false }
                        guard workspace.sharedSearchScope == snapshot.request.scope,
                              workspace.canPrepareMeeting(snapshot.id) else { return }
                        do {
                            _ = try await workspace.client.editEntry(snapshot.meeting, draft: draft)
                            guard workspace.sharedSearchScope == snapshot.request.scope else { return }
                            workspace.preparedMeetingDidChange()
                            dismiss()
                        } catch { self.error = directoryMessage(error) }
                    }
                }
                .traceAction(primary: true)
                .keyboardShortcut(.defaultAction)
                .disabled(!available || !draft.isValid || draft.canonicalBody == snapshot.meeting.body)
                .smokeRenderedLabel("scheduled-brief-save")
            }
            .disabled(saving)
        }
        .padding(TraceSpacing.section)
        .frame(minWidth: 470, idealWidth: 620, minHeight: 390)
        .interactiveDismissDisabled(saving || text != snapshot.draft)
        .confirmationDialog("Закрыть без сохранения изменений?", isPresented: $confirmDiscard) {
            Button("Закрыть", role: .destructive) { dismiss() }
            Button("Продолжить редактирование", role: .cancel) {}
        }
    }
}
