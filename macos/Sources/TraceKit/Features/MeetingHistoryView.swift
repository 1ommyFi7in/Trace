import SwiftUI

// The general list has no participant filter. A personal agenda continues to
// use meeting.agenda and never loads this view.
struct MeetingHistoryView: View {
    @Environment(\.traceControlInk) private var controlInk
    let workspace: WorkspaceModel
    let scope: SharedSearchScope
    let openEntry: (TraceEntry) -> Void

    @Environment(\.timeZone) private var zone
    @State private var page: InboxPage?
    @State private var source: Source?
    @State private var error: String?
    @State private var retry = 0
    @State private var loading = false
    @State private var filter = Filter.all
    @State private var type: MeetingType?

    private struct Source: Equatable {
        let scope: SharedSearchScope
        let generation: Int
        let retry: Int
        let meetingItems: String?

        var filters: EntryFilters {
            EntryFilters(kind: meetingItems == nil ? "meeting" : nil, meetingItems: meetingItems)
        }

        func accepts(_ entry: TraceEntry) -> Bool {
            guard !entry.isPrivate else { return false }
            switch meetingItems {
            case "agreements":
                return entry.parentId != nil && (entry.kind == "action" || entry.kind == "waiting")
            case "decisions":
                return entry.parentId != nil && entry.kind == "decision"
            default:
                return entry.kind == "meeting"
            }
        }
    }

    private enum Filter: String, CaseIterable, Identifiable {
        case all = "Все", next = "Предстоящие", past = "Прошедшие", undated = "Без даты"
        case agreements = "Договорённости", decisions = "Решения"
        var id: Self { self }

        var meetingItems: String? {
            switch self {
            case .agreements: "agreements"
            case .decisions: "decisions"
            default: nil
            }
        }
    }

    private var request: Source {
        Source(scope: scope, generation: workspace.entryChange, retry: retry, meetingItems: filter.meetingItems)
    }

    var body: some View {
        let request = self.request
        VStack(alignment: .leading, spacing: TraceSpacing.panel) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: TraceSpacing.inline) {
                    ForEach(Filter.allCases) { mode in
                        Button(mode.rawValue) { filter = mode }
                            .traceAction(primary: mode == filter)
                            .accessibilityAddTraits(mode == filter ? .isSelected : [])
                            .smokeRenderedLabel("meeting-history-" + (mode.meetingItems ?? mode.rawValue))
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                Picker("Показать", selection: $filter) {
                    ForEach(Filter.allCases) { mode in Text(mode.rawValue).tag(mode) }
                }
                .smokeRenderedLabel("meeting-history-filter")
            }
            if filter.meetingItems == nil { typeFilter }
            if source != request || (loading && page == nil) {
                ProgressView("Загружаем записи…").controlSize(.small)
            } else if let error {
                TraceNotice(message: error)
                Button("Повторить") { retry += 1 }.traceAction()
            } else if let page {
                list(page)
            }
        }
        .task(id: request) { await load(request, cursor: nil) }
    }

    private var typeFilter: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: TraceSpacing.inline) {
                Button("Все типы") { type = nil }
                    .traceAction(primary: type == nil)
                    .accessibilityAddTraits(type == nil ? .isSelected : [])
                    .smokeRenderedLabel("meeting-history-all-types")
                ForEach(MeetingType.allCases) { option in
                    Button(option.title) { type = option }
                        .traceAction(primary: option == type)
                        .accessibilityAddTraits(option == type ? .isSelected : [])
                        .smokeRenderedLabel("meeting-history-type-" + option.rawValue)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            Picker("Тип встречи", selection: $type) {
                Text("Все типы").tag(MeetingType?.none)
                ForEach(MeetingType.allCases) { option in Text(option.title).tag(Optional(option)) }
            }
            .smokeRenderedLabel("meeting-history-type")
        }
    }

    private func list(_ page: InboxPage) -> some View {
        let now = Date()
        let entries = page.items.filter { entry in
            if filter.meetingItems != nil { return true }
            return (filter == .all || status(entry, now: now) == filter) &&
                (type == nil || type?.rawValue == entry.meetingType)
        }
        return VStack(alignment: .leading, spacing: 0) {
            if entries.isEmpty {
                Text(page.nextCursor == nil ? "Записей нет" : "На этой странице нет записей с выбранным фильтром")
                    .foregroundStyle(TraceTheme.muted)
                    .padding(.vertical, TraceSpacing.inline)
            }
            ForEach(entries) { entry in
                row(entry, status: status(entry, now: now))
                if entry.id != entries.last?.id { Divider() }
            }
            if let cursor = page.nextCursor {
                Button("Показать ещё") { Task { await load(request, cursor: cursor) } }
                    .traceAction().disabled(loading).padding(.top, TraceSpacing.related)
                    .smokeRenderedLabel("meeting-history-more")
            }
        }
        .tracePanel()
    }

    private func status(_ entry: TraceEntry, now: Date) -> Filter {
        guard let due = focusDate(entry.dueAt) else { return .undated }
        return due > now && entry.doneAt == nil ? .next : .past
    }

    private func badge(_ entry: TraceEntry, status: Filter) -> (String, Color) {
        switch entry.kind {
        case "decision": return ("Решение", TraceTheme.ocean)
        case "waiting": return ("Ожидание", entry.doneAt == nil ? TraceTheme.accent : TraceTheme.ocean)
        case "action": return ("Поручение", entry.doneAt == nil ? TraceTheme.accent : TraceTheme.ocean)
        default:
            switch status {
            case .next: return ("Предстоит", TraceTheme.accent)
            case .past: return ("В прошлом", TraceTheme.ocean)
            default: return ("Без даты", TraceTheme.muted)
            }
        }
    }

    private func row(_ entry: TraceEntry, status: Filter) -> some View {
        let (label, color) = badge(entry, status: status)
        return Button { openEntry(entry) } label: {
            HStack(spacing: TraceSpacing.related) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(TraceMarkdown.summary(entry.body)).font(.body.weight(.medium)).lineLimit(2)
                    Text(metadata(entry))
                        .font(.caption).foregroundStyle(TraceTheme.muted)
                        .smokeRenderedLabel("meeting-history-metadata:" + entry.id.uuidString)
                }
                Spacer(minLength: 0)
                Text(label)
                    .font(.caption.weight(.medium)).foregroundStyle(color)
                    .padding(.vertical, 4).padding(.horizontal, TraceSpacing.inline)
                    .background(color.opacity(0.13), in: RoundedRectangle(cornerRadius: TraceRadius.badge))
                Image(systemName: "chevron.right").foregroundStyle(TraceTheme.muted).accessibilityHidden(true)
            }
            .padding(.vertical, TraceSpacing.related)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: controlInk))
        .accessibilityElement(children: .combine)
        .smokeRenderedLabel("meeting-history-entry:" + entry.id.uuidString)
    }

    private func metadata(_ entry: TraceEntry) -> String {
        let due = focusDate(entry.dueAt)
        let date = due ?? entry.creationDate
        let format = Date.FormatStyle(locale: Locale(identifier: "ru_RU"), timeZone: zone)
            .day().month(.wide).year()
        var parts: [String] = []
        if let date {
            let prefix = due == nil ? "Создано " : ""
            let time = MeetingTiming.label(start: date, minutes: due == nil ? nil : entry.durationMinutes, zone: zone)
            parts.append(prefix + date.formatted(format) + ", " + time)
        }
        if let type = entry.meetingType.flatMap(MeetingType.init(rawValue:)) { parts.append(type.title) }
        return parts.joined(separator: " · ")
    }

    private func load(_ request: Source, cursor: String?) async {
        guard workspace.sharedSearchScope == request.scope, workspace.entryChange == request.generation else { return }
        if cursor == nil {
            page = nil
            source = request
            error = nil
        }
        loading = true
        defer { if source == request { loading = false } }
        do {
            let result = try await workspace.client.meetingHistoryPage(request.filters, cursor: cursor)
            guard !Task.isCancelled, source == request, workspace.sharedSearchScope == request.scope,
                  workspace.entryChange == request.generation else { return }
            guard result.items.allSatisfy(request.accepts),
                  result.nextCursor == nil || (!result.items.isEmpty && result.nextCursor != cursor) else {
                throw CoreClientError.protocolViolation
            }
            let previous = page?.items ?? []
            let seen = Set(previous.map(\.id))
            page = InboxPage(items: previous + result.items.filter { !seen.contains($0.id) }, nextCursor: result.nextCursor)
        } catch {
            guard !Task.isCancelled, source == request else { return }
            self.error = directoryMessage(error)
        }
    }
}
