import SwiftUI

struct CommitmentView: View {
    let focus: FocusModel
    let reminders: ReminderCoordinator
    let openEntry: (EntryDestination) -> Void
    let back: () -> Void
    @State private var model = CommitmentModel()
    @State private var dates: TraceEntry?
    @State private var finishing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TraceSpacing.panel) {
                header
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(TraceTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let snapshot = model.snapshot {
                    if let item = model.selected {
                        detail(item, snapshot: snapshot)
                    } else {
                        CommitmentList(snapshot: snapshot, model: model)
                    }
                } else if model.loading && !model.saving {
                    TraceSkeleton(label: "Загружаем договорённости").tracePanel()
                }
            }
            .frame(maxWidth: 980, alignment: .leading)
            .padding(TraceSpacing.section)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .id(model.selected?.id)
        .traceSectionBackground()
        .environment(\.timeZone, focus.calendarZone)
        .task(id: model.version) { await model.load(focus.client) }
        .onChange(of: model.personID) { _, _ in model.refresh() }
        .sheet(item: $dates, onDismiss: {
            focus.prepareDates()
            model.refresh()
        }) { entry in
            FocusDatesForm(entry: entry, model: focus, reminders: reminders)
        }
        .sheet(isPresented: $finishing) {
            CommitmentCompletionSheet(model: model, focus: focus)
        }
        .onExitCommand {
            guard !model.saving else { return }
            if model.selected != nil { model.show(nil) } else { back() }
        }
    }

    private var header: some View {
        TracePageHeader(title: model.selected == nil ? "Договорённости" : "Договорённость", eyebrow: "Фокус") {
            if model.selected != nil {
                Button("К списку", systemImage: "chevron.left") { model.show(nil) }
                    .traceAction()
                    .smokeRenderedLabel("commitment-list")
            } else {
                Button("К Фокусу", systemImage: "chevron.left", action: back)
                    .traceAction()
                    .smokeRenderedLabel("commitment-back")
            }
            if model.loading {
                ProgressView().controlSize(.small).accessibilityLabel("Загрузка договорённостей")
            } else {
                Button("Обновить", systemImage: "arrow.clockwise", action: model.refresh)
                    .labelStyle(.iconOnly)
                    .traceAction()
                    .help("Обновить договорённости")
                    .keyboardShortcut("r")
            }
        }
        .disabled(model.saving)
    }

    @ViewBuilder private func detail(_ item: Commitment, snapshot: CommitmentSnapshot) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            CommitmentSummary(item: item, snapshot: snapshot, expanded: true)
            TraceChoiceRow {
                if item.status == .open {
                    Button("Завершить", systemImage: "checkmark") { finishing = true }
                        .traceAction(primary: true)
                        .smokeRenderedLabel("commitment-finish")
                    Button("Изменить даты", systemImage: "clock") {
                        focus.prepareDates()
                        dates = item.entry
                    }
                    .traceAction()
                    .smokeRenderedLabel("commitment-dates")
                } else {
                    Button("Открыть заново", systemImage: "arrow.uturn.backward") {
                        Task { await model.changeStatus(focus) }
                    }
                    .traceAction()
                    .smokeRenderedLabel("commitment-reopen")
                }
                Button("Открыть запись", systemImage: "arrow.up.right.square") {
                    openEntry(EntryDestination(item.entry))
                }
                .traceAction()
                .smokeRenderedLabel("commitment-go-entry")
            }
            .disabled(model.busy || focus.busy)
            if let source = model.source {
                Divider()
                HStack(spacing: TraceSpacing.related) {
                    let isMeeting = source.kind == "meeting"
                    TraceGlyph(symbol: isMeeting ? "person.2" : "doc.text", tint: TraceTheme.ocean)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(isMeeting ? "Исходная встреча" : "Источник")
                            .font(.caption).foregroundStyle(TraceTheme.muted)
                        Text(TraceMarkdown.plainTitle(source.body, limit: 180) ?? "Запись")
                            .lineLimit(2)
                    }
                    .smokeRenderedLabel("commitment-source")
                    Spacer(minLength: 0)
                    Button("Открыть источник", systemImage: "arrow.up.right.square") {
                        openEntry(EntryDestination(source))
                    }
                    .labelStyle(.iconOnly)
                    .traceAction()
                    .help("Открыть источник")
                    .smokeRenderedLabel("commitment-go-source")
                }
            } else if let error = model.sourceError {
                Label("Источник недоступен. \(error)", systemImage: "link")
                    .foregroundStyle(TraceTheme.muted)
            }
        }
        .tracePanel()
        if !model.loading || !model.events.isEmpty {
            CommitmentTimeline(model: model, snapshot: snapshot, client: focus.client)
        }
    }
}

private struct CommitmentList: View {
    @Environment(\.traceControlInk) private var controlInk
    let snapshot: CommitmentSnapshot
    @Bindable var model: CommitmentModel

    var body: some View {
        let rows = snapshot.personID == model.personID ? snapshot.rows : []
        let matching = rows.filter { model.side == .all || $0.side == model.side }
        let open = matching.filter { $0.status == .open }.count
        let visible = matching.filter { $0.status == model.status }
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: TraceSpacing.panel) {
                    statusPicker(open: open, closed: matching.count - open).fixedSize()
                    Spacer(minLength: 0)
                    sidePicker.fixedSize()
                }
                VStack(alignment: .leading, spacing: TraceSpacing.related) {
                    statusPicker(open: open, closed: matching.count - open)
                    sidePicker
                }
            }
            HStack(spacing: TraceSpacing.inline) {
                Picker("Участник", selection: $model.personID) {
                    Text("Все участники").tag(UUID?.none)
                    ForEach(snapshot.personIDs, id: \.self) { id in
                        Text(snapshot.owner(id)).tag(Optional(id))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 320)
                if model.side != .all || model.personID != nil {
                    Button("Сбросить", systemImage: "xmark.circle") {
                        model.side = .all
                        model.personID = nil
                    }
                    .traceAction()
                }
            }
        }
        .smokeRenderedLabel(model.status == .open ? "commitment-open" : "commitment-completed")
        if visible.isEmpty && !model.loading {
            ContentUnavailableView("Нет договорённостей", systemImage: "checklist",
                                   description: Text(emptyMessage))
                .frame(maxWidth: .infinity)
        } else {
            LazyVStack(spacing: 4) {
                ForEach(visible) { item in
                    Button { model.show(item) } label: {
                        HStack(spacing: TraceSpacing.related) {
                            CommitmentSummary(item: item, snapshot: snapshot)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(TraceTheme.muted)
                                .accessibilityHidden(true)
                        }
                        .padding(TraceSpacing.related)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(OverviewHoverStyle(tint: controlInk))
                    .accessibilityHint("Показать историю и изменить договорённость")
                    .smokeRenderedLabel("commitment-row:" + item.id.uuidString)
                }
            }
            .tracePanel(padding: 5)
        }
    }

    private var emptyMessage: String {
        if model.side != .all || model.personID != nil { return "Выберите другую сторону или участника." }
        return model.status == .open ? "Добавьте действие или ожидание в Фокусе." : "Здесь появятся выполненные договорённости."
    }

    private func statusPicker(open: Int, closed: Int) -> some View {
        TraceSegments("Состояние", selection: $model.status, values: [.open, .completed]) {
            $0 == .open ? "Открытые · \(open)" : "Завершённые · \(closed)"
        }
    }

    private var sidePicker: some View {
        TraceSegments("Ответственная сторона", selection: $model.side, values: CommitmentSide.allCases,
                      title: \.rawValue)
    }
}

private struct CommitmentSummary: View {
    let item: Commitment
    let snapshot: CommitmentSnapshot
    var expanded = false

    var body: some View {
        HStack(alignment: .top, spacing: TraceSpacing.related) {
            TraceGlyph(symbol: icon, tint: item.status == .completed ? TraceTheme.ocean : TraceTheme.accent)
            VStack(alignment: .leading, spacing: 5) {
                if expanded {
                    TraceMarkdownPreview(source: item.entry.body).textSelection(.enabled)
                } else {
                    Text(TraceMarkdown.plainTitle(item.entry.body, limit: 200) ?? "Договорённость")
                        .font(.body.weight(.semibold))
                        .lineLimit(2)
                }
                Text(context)
                    .font(.callout)
                    .foregroundStyle(TraceTheme.muted)
                    .lineLimit(expanded ? nil : 2)
                TimelineView(.everyMinute) { clock in
                    CommitmentDates(item: item, now: clock.date, expanded: expanded)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var icon: String {
        if item.status == .completed { return "checkmark.circle.fill" }
        return item.entry.kind == "waiting" ? "hourglass" : "checklist"
    }

    private var context: String {
        let kind = item.entry.kind == "waiting" ? "Ожидание" : "Действие"
        let owner = snapshot.owner(item.entry.ownerId)
        let project = item.entry.projectId.flatMap { snapshot.projects[$0] }
        return [kind, owner, project].compactMap { $0 }.joined(separator: "  ·  ")
    }
}

private struct CommitmentDates: View {
    let item: Commitment
    let now: Date
    let expanded: Bool
    @Environment(\.timeZone) private var zone

    var body: some View {
        TraceChoiceRow(spacing: TraceSpacing.related) {
            if let completed = item.completed {
                Text("Выполнено \(commitmentDate(completed, zone))").foregroundStyle(TraceTheme.ocean)
            }
            if expanded || item.completed == nil {
                if let follow = item.followUp, follow == item.nextDate {
                    contact(follow)
                    deadline
                } else {
                    deadline
                    if let follow = item.followUp { contact(follow) }
                }
            }
        }
        .font(.caption.weight(.medium))
    }

    @ViewBuilder private var deadline: some View {
        if let due = item.due {
            let late = item.completed == nil && due < now
            let prefix = late ? "Просрочено" : (isToday(due) ? "Срок сегодня" : "Срок")
            Text("\(prefix) · \(commitmentDate(due, zone))")
                .foregroundStyle(late ? TraceTheme.danger : (isToday(due) ? TraceTheme.accent : TraceTheme.muted))
        } else {
            Text("Без срока").foregroundStyle(TraceTheme.muted)
        }
    }

    private func contact(_ follow: Date) -> some View {
        let pending = item.completed == nil && follow <= now
        let prefix = pending ? "Пора связаться" : (isToday(follow) ? "Контакт сегодня" : "Контакт")
        return Text("\(prefix) · \(commitmentDate(follow, zone))")
            .foregroundStyle(pending ? TraceTheme.warning : TraceTheme.muted)
    }

    private func isToday(_ date: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return item.completed == nil && calendar.isDate(date, inSameDayAs: now)
    }
}

func commitmentDate(_ date: Date, _ zone: TimeZone) -> String {
    var style = Date.FormatStyle.dateTime.day().month(.abbreviated).year().hour().minute()
    style.timeZone = zone
    return date.formatted(style)
}
