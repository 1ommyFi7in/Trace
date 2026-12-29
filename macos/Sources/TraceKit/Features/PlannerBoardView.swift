import SwiftUI

struct PlannerBoardView: View {
    let board: PlannerBoard
    let snapshot: PlannerSnapshot
    let wide: Bool
    @Binding var lane: PlannerLane?
    let openEntry: (EntryDestination) -> Void
    let propose: (PlannerTask, Bool) -> Void

    @Environment(\.timeZone) private var zone
    @Environment(\.colorSchemeContrast) private var contrast

    private var horizontal: Bool { !wide || lane != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            if horizontal || board.total == 0 {
                HStack(spacing: TraceSpacing.inline) {
                    ForEach(PlannerLane.allCases) { group in
                        count(group)
                    }
                }
            }
            if board.total == 0 {
                ContentUnavailableView("Нет поручений", systemImage: "checkmark.circle",
                                       description: Text("Измените фильтры или добавьте поручение."))
                    .smokeRenderedLabel("planner-empty")
            } else if let lane {
                column(lane)
            } else if wide {
                HStack(alignment: .top, spacing: TraceSpacing.related) {
                    ForEach(PlannerLane.allCases) { column($0) }
                }
            } else {
                ForEach(PlannerLane.allCases) { group in
                    if !board[group].isEmpty { column(group) }
                }
            }
        }
    }

    private func count(_ group: PlannerLane) -> some View {
        let selected = group == lane
        let count = board[group].count
        return Button { lane = selected ? nil : group } label: {
            let layout = horizontal ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 6))
            layout {
                Text(group.title).font(horizontal ? .callout.weight(.medium) : .headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                Text("\(count)").font(.callout.weight(.semibold).monospacedDigit())
                    .smokeRenderedLabel("planner-board-count:\(group.rawValue):\(count)")
            }
            .foregroundStyle(accent(group))
            .frame(maxWidth: .infinity, alignment: horizontal ? .center : .leading)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .traceSelection(selected: selected, hovered: horizontal && !selected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .smokeRenderedLabel("planner-board-" + group.rawValue)
    }

    private func accent(_ group: PlannerLane) -> Color {
        if contrast == .increased { return .primary }
        switch group {
        case .overdue: return TraceTheme.danger
        case .today: return TraceTheme.accent
        case .later: return TraceTheme.ocean
        case .undated: return TraceTheme.muted
        }
    }

    private func column(_ group: PlannerLane) -> some View {
        LazyVStack(alignment: .leading, spacing: TraceSpacing.inline) {
            if !horizontal {
                count(group)
            } else {
                Text(group.title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            if board[group].isEmpty {
                Text("Нет поручений")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, TraceSpacing.related)
            } else {
                ForEach(board[group]) { task in
                    card(task, group: group)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(TraceSpacing.related)
        .background(TraceTheme.soft, in: RoundedRectangle(cornerRadius: TraceRadius.panel))
        .smokeRenderedLabel("planner-board-column:" + group.rawValue)
    }

    private func deadline(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let style = Date.FormatStyle(locale: Locale(identifier: "ru_RU"), calendar: calendar, timeZone: zone)
            .day().month(.abbreviated).hour().minute()
        return date.formatted(calendar.component(.year, from: date) == board.year ? style : style.year(.twoDigits))
    }

    @ViewBuilder private func card(_ task: PlannerTask, group: PlannerLane) -> some View {
        if horizontal {
            HStack(spacing: TraceSpacing.related) {
                details(task)
                VStack(alignment: .trailing, spacing: 5) {
                    dueLabel(task, group: group)
                    actions(task)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(TraceSpacing.inline)
            .background(cardBackground(group), in: RoundedRectangle(cornerRadius: TraceRadius.row))
        } else {
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                details(task)
                HStack(spacing: 4) {
                    dueLabel(task, group: group)
                    Spacer(minLength: 0)
                    actions(task).controlSize(.small)
                }
            }
            .padding(TraceSpacing.related)
            .background(cardBackground(group), in: RoundedRectangle(cornerRadius: TraceRadius.row))
        }
    }

    private func cardBackground(_ group: PlannerLane) -> some ShapeStyle {
        group == .undated ? TraceTheme.paper : accent(group).opacity(0.13)
    }

    private func details(_ task: PlannerTask) -> some View {
        let title = TraceMarkdown.summary(task.entry.body)
        let action = task.entry.kind == "action"
        let kind = action ? "Действие" : "Ожидание"
        let symbol = action ? "checkmark.circle" : "clock"
        let owner = snapshot.owner(task.entry.ownerId)
        let project = snapshot.project(task.entry.projectId)
        let description = [String(title.characters), kind, owner, project].joined(separator: ", ")
        return Button { openEntry(EntryDestination(task.entry)) } label: {
            VStack(alignment: .leading, spacing: horizontal ? 3 : 5) {
                Text(title).font(.body.weight(.medium)).lineLimit(horizontal ? 1 : 3)
                VStack(alignment: .leading, spacing: 3) {
                    if horizontal {
                        HStack(spacing: 6) {
                            Label(kind, systemImage: symbol).fixedSize()
                            Text("·").accessibilityHidden(true)
                            Text(owner)
                        }
                    } else {
                        Label(kind, systemImage: symbol)
                        Label(owner, systemImage: "person")
                    }
                    Label(project, systemImage: "folder")
                }
                .font(.callout)
                .foregroundStyle(Color.primary.opacity(contrast == .increased ? 1 : 0.8))
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(description)
        .accessibilityLabel("Открыть поручение. " + description)
        .smokeRenderedLabel("planner-card-open:" + task.id.uuidString)
    }

    @ViewBuilder private func dueLabel(_ task: PlannerTask, group: PlannerLane) -> some View {
        if let due = task.due {
            let date = deadline(due)
            HStack(spacing: 4) {
                if group == .overdue { Image(systemName: "exclamationmark.circle.fill") }
                Text(date).lineLimit(2)
            }
            .font(.callout)
            .foregroundStyle(accent(group))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel((group == .overdue ? "Просрочено. Срок " : "Срок ") + date)
        } else {
            Text("Без срока").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func actions(_ task: PlannerTask) -> some View {
        let title = String(TraceMarkdown.summary(task.entry.body).characters)
        let move = task.due == nil ? "Назначить срок" : "Изменить срок"
        return HStack(spacing: 6) {
            Button(move, systemImage: "calendar.badge.clock") { propose(task, true) }
                .help(move)
                .accessibilityLabel(move + " для «" + title + "»")
                .smokeRenderedLabel("planner-card-move:" + task.id.uuidString)
            Button("Завершить", systemImage: "checkmark") { propose(task, false) }
                .help("Завершить поручение")
                .accessibilityLabel("Завершить «\(title)»")
                .smokeRenderedLabel("planner-card-complete:" + task.id.uuidString)
        }
        .labelStyle(.iconOnly)
        .font(.callout)
        .fixedSize()
    }
}
