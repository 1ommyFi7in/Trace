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

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            HStack(spacing: TraceSpacing.inline) {
                ForEach(PlannerLane.allCases) { group in
                    count(group)
                }
            }
            if board.total == 0 {
                ContentUnavailableView("Нет поручений", systemImage: "checkmark.circle",
                                       description: Text("Измените фильтры или добавьте поручение."))
                    .smokeRenderedLabel("planner-empty")
            } else if let lane {
                column(lane)
            } else if wide {
                HStack(alignment: .top, spacing: TraceSpacing.inline) {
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
            VStack(spacing: 4) {
                Text(group.title).font(.callout.weight(.medium))
                Text("\(count)").font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(count == 0 ? Color.secondary : accent(group))
                    .smokeRenderedLabel("planner-board-count:\(group.rawValue):\(count)")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, TraceSpacing.inline)
            .contentShape(Rectangle())
            .traceSelection(selected: selected, hovered: !selected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .smokeRenderedLabel("planner-board-" + group.rawValue)
    }

    private func accent(_ group: PlannerLane) -> Color {
        if contrast == .increased { return .primary }
        switch group {
        case .overdue: return .red
        case .today: return TraceTheme.accent
        case .later: return TraceTheme.ocean
        case .undated: return .secondary
        }
    }

    private func column(_ group: PlannerLane) -> some View {
        LazyVStack(alignment: .leading, spacing: TraceSpacing.inline) {
            if !wide || lane != nil {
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
        .smokeRenderedLabel("planner-board-column:" + group.rawValue)
    }

    private func deadline(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let style = Date.FormatStyle(locale: Locale(identifier: "ru_RU"), calendar: calendar, timeZone: zone)
            .day().month(.abbreviated).hour().minute()
        return date.formatted(calendar.component(.year, from: date) == board.year ? style : style.year(.twoDigits))
    }

    private func card(_ task: PlannerTask, group: PlannerLane) -> some View {
        let title = TraceMarkdown.summary(task.entry.body)
        let action = task.entry.kind == "action"
        return VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Button { openEntry(EntryDestination(task.entry)) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Label(action ? "Действие" : "Ожидание", systemImage: action ? "checkmark.circle" : "clock")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(title).font(.body.weight(.medium)).lineLimit(3)
                    VStack(alignment: .leading, spacing: 3) {
                        Label(snapshot.owner(task.entry.ownerId), systemImage: "person")
                        Label(snapshot.project(task.entry.projectId), systemImage: "folder")
                    }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Открыть поручение")
            .smokeRenderedLabel("planner-card-open:" + task.id.uuidString)
            Divider()
            HStack(spacing: TraceSpacing.inline) {
                if let due = task.due {
                    Text(deadline(due))
                        .foregroundStyle(accent(group))
                        .lineLimit(2)
                } else {
                    Text("Без срока").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button(task.due == nil ? "Назначить срок" : "Изменить срок", systemImage: "calendar.badge.clock") {
                    propose(task, true)
                }
                .help(task.due == nil ? "Назначить срок" : "Изменить срок")
                .smokeRenderedLabel("planner-card-move:" + task.id.uuidString)
                Button("Завершить", systemImage: "checkmark") { propose(task, false) }
                    .help("Завершить поручение")
                    .smokeRenderedLabel("planner-card-complete:" + task.id.uuidString)
            }
            .labelStyle(.iconOnly)
            .font(.callout)
        }
        .tracePanel(padding: TraceSpacing.related)
    }
}
