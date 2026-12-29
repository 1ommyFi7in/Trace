import SwiftUI

struct ProjectSummaryView: View {
    let model: DirectoryModel
    let openEntry: (EntryDestination) -> Void
    let compact: Bool
    let page: Bool

    var body: some View {
        if let summary = model.summary {
            if page {
                HStack(alignment: .top, spacing: TraceSpacing.panel) {
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        totals(summary)
                            .padding(TraceSpacing.section)
                            .background(summary.overdue > 0 ? TraceTheme.warning.opacity(0.13) : TraceTheme.soft,
                                        in: RoundedRectangle(cornerRadius: TraceRadius.panel))
                        VStack(alignment: .leading, spacing: TraceSpacing.related) {
                            priorities(summary)
                        }
                        .tracePanel()
                    }
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        Button("Участники проекта", systemImage: "person.2") {
                            Task { await model.changeTab(.members) }
                        }
                        .traceAction()
                        .disabled(model.busy)
                        Divider()
                        meeting(summary.nextMeeting)
                    }
                    .tracePanel()
                    .frame(width: 310)
                }
            } else {
                totals(summary)
                Divider()
                meeting(summary.nextMeeting)
                Divider()
                priorities(summary)
            }
        } else if let error = model.relatedError {
            TraceNotice(message: error)
            Button("Повторить", systemImage: "arrow.clockwise", action: refresh)
                .traceAction()
                .smokeRenderedLabel("project-summary-retry")
        } else if model.busy {
            ProgressView("Загружаем сводку…").controlSize(.small)
        }
    }

    private func refresh() {
        Task { await model.changeTab(.summary) }
    }

    private func totals(_ summary: ProjectSummary) -> some View {
        HStack(spacing: TraceSpacing.related) {
            count(summary.openActions, title: "Действия", marker: "action")
            count(summary.openWaiting, title: "Ожидания", marker: "waiting")
            count(summary.overdue, title: "Просрочено", marker: "overdue")
                .foregroundStyle(summary.overdue > 0 ? TraceTheme.danger : Color.primary)
            Button("Обновить сводку", systemImage: "arrow.clockwise", action: refresh)
                .labelStyle(.iconOnly)
                .help("Обновить сводку")
                .traceAction()
                .disabled(model.busy)
                .smokeRenderedLabel("project-summary-refresh")
        }
        .smokeRenderedLabel("project-summary")
    }

    private func count(_ value: Int, title: String, marker: String) -> some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: 4))
                             : AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
        return layout {
            Text(value, format: .number)
                .font((compact ? Font.headline : .title2).bold())
                .monospacedDigit()
                .smokeRenderedLabel("project-summary-\(marker)-count:\(value)")
            Text(title).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func meeting(_ meeting: ProjectSummary.Meeting?) -> some View {
        if let meeting {
            row(id: meeting.id, title: meeting.title, kind: "meeting") {
                Text("Ближайшая встреча")
                    .font(.callout).foregroundStyle(.secondary)
                if let date = projectDisplayDate(meeting.at) {
                    Text(date).monospacedDigit()
                        .smokeRenderedLabel("project-summary-at:" + date)
                }
            }
            .smokeRenderedLabel("project-summary-meeting:" + meeting.id.uuidString)
        } else {
            Label("Нет запланированных встреч", systemImage: "calendar")
                .font(.callout).foregroundStyle(.secondary)
                .smokeRenderedLabel("project-summary-no-meeting")
        }
    }

    @ViewBuilder private func priorities(_ summary: ProjectSummary) -> some View {
        TraceChoiceRow {
            Text("В приоритете")
                .font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Button("Все открытые вопросы", systemImage: "arrow.right") {
                Task { await model.changeTab(.open) }
            }
            .traceAction()
            .disabled(model.busy)
            .smokeRenderedLabel("project-summary-open")
        }
        if summary.items.isEmpty {
            Text("Нет открытых действий и ожиданий")
                .font(.callout).foregroundStyle(.secondary)
                .smokeRenderedLabel("project-summary-empty")
        } else {
            VStack(spacing: 0) {
                ForEach(Array(summary.items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        Divider().padding(.leading, TraceSpacing.iconRail + TraceSpacing.inline)
                    }
                    row(id: item.id, title: item.title, kind: item.kind) {
                        details(item, overdue: index < summary.overdue)
                    }
                    .smokeRenderedLabel("project-summary-item:" + item.id.uuidString)
                }
            }
        }
    }

    @ViewBuilder private func details(_ item: ProjectSummary.Item, overdue: Bool) -> some View {
        let kind = EntryPresentation.presentation(item.kind).title
        let owner = item.ownerName ?? "Без ответственного"
        Text("\(kind) · \(owner)")
            .lineLimit(2)
            .smokeRenderedLabel("project-summary-owner:" + owner)
        TraceChoiceRow {
            if let date = projectDisplayDate(item.dueAt) {
                Text("\(overdue ? "Просрочено" : "Срок") \(date)")
                    .foregroundStyle(overdue ? TraceTheme.danger : TraceTheme.muted)
                    .smokeRenderedLabel("project-summary-due:" + date)
            } else {
                Text("Без срока")
            }
            if let date = projectDisplayDate(item.followUpAt) {
                Text("Повторный контакт \(date)")
                    .smokeRenderedLabel("project-summary-follow-up:" + date)
            }
        }
        .monospacedDigit()
    }

    private func row<Details: View>(id: UUID, title: String, kind: String,
                                    @ViewBuilder details: () -> Details) -> some View {
        let presentation = EntryPresentation.presentation(kind)
        return Button {
            openEntry(EntryDestination(sharedID: id, completed: false))
        } label: {
            HStack(spacing: TraceSpacing.inline) {
                Image(systemName: presentation.symbol)
                    .foregroundStyle(presentation.tint)
                    .frame(width: TraceSpacing.iconRail)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title.isEmpty ? presentation.title : title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(2)
                    details()
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, compact ? 4 : TraceSpacing.related)
            .padding(.trailing, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: presentation.tint))
        .accessibilityElement(children: .combine)
    }

}

func projectDisplayDate(_ raw: String?, zone: TimeZone = .autoupdatingCurrent) -> String? {
    guard let date = focusDate(raw) else { return nil }
    let style = Date.VerbatimFormatStyle(
        format: "\(day: .twoDigits).\(month: .twoDigits).\(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
        locale: Locale(identifier: "ru_RU"), timeZone: zone, calendar: Calendar(identifier: .gregorian)
    )
    return date.formatted(style)
}
