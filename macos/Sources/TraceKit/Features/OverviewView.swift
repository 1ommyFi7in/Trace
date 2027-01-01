import AppKit
import SwiftUI

struct OverviewView: View {
    @Environment(\.traceControlInk) private var controlInk
    @Environment(\.timeZone) private var calendarZone
    @State private var portfolio: ProjectPortfolioSession?
    @State private var completing: UUID?
    @State private var completionError: String?

    let model: WorkspaceModel
    let openEntry: (EntryDestination) -> Void
    let newMeeting: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 640 || geometry.size.height < 500
            let inset: CGFloat = compact ? TraceSpacing.compact : 30
            let width = max(0, min(geometry.size.width - 2 * inset, 1160))
            let spacing: CGFloat = compact ? 10 : TraceSpacing.section
            ScrollView {
                VStack(alignment: .leading, spacing: spacing) {
                    header(compact: compact)
                    switch model.connection {
                    case .waiting, .checking:
                        TraceSkeleton(label: "Открываем хранилище").tracePanel()
                    case .unavailable(let message):
                        unavailable(message)
                    case .connected:
                        dashboard(width: width, compact: compact)
                    }
                }
                .frame(maxWidth: 1160, alignment: .leading)
                .padding(.horizontal, inset)
                .padding(.vertical, spacing)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .sheet(item: $portfolio) { session in
                ProjectPortfolioView(workspace: model, session: session)
                    .frame(width: min(820, max(600, geometry.size.width)),
                           height: min(580, max(330, geometry.size.height - 32)))
            }
        }
        .traceSectionBackground()
        .onAppear { refresh() }
        .onDisappear { model.overview.hide() }
        .onChange(of: model.lastKnownScope) { _, known in
            portfolio?.checkScope(known)
            if portfolio?.expired == true { portfolio = nil }
        }
        .onChange(of: model.sharedSearchScope) { _, _ in
            completionError = nil
            refresh()
        }
        .onChange(of: model.entryChange) { _, _ in refresh() }
        .onChange(of: model.focus.calendarZone) { _, _ in refresh() }
        .onChange(of: calendarZone) { _, _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh(reloadSchedule: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refresh() }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
                if NSApp.isActive { refresh() }
            }
        }
    }

    private var overview: OverviewModel { model.overview }

    private func header(compact: Bool) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            TracePageHeader(title: "Мой день", subtitle: summary,
                            eyebrow: Self.calendarDate(clock.date, zone: model.focus.calendarZone),
                            smokePrefix: "layout-overview") {
                if case .connected = model.connection, !compact { quickActions(compact: compact) }
            }
        }
    }

    private var summary: String? {
        guard case .ready = overview.priorities else { return nil }
        let overdue = overview.counts[.overdue, default: 0]
        if overdue > 0 { return "В центре внимания: просрочено — \(overdue)." }
        let today = overview.counts[.today, default: 0]
        if today > 0 { return "На сегодня — \(today)." }
        return nil
    }

    private func openPortfolio() {
        if let scope = model.sharedSearchScope { portfolio = ProjectPortfolioSession(scope: scope) }
    }

    static func calendarParts(_ date: Date, zone: TimeZone) -> (day: String, weekday: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.timeZone = zone
        formatter.dateFormat = "d"
        let day = formatter.string(from: date)
        formatter.dateFormat = "EEE"
        return (day, formatter.string(from: date).lowercased())
    }

    static func calendarDate(_ date: Date, zone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.timeZone = zone
        formatter.dateFormat = "EEEE, d MMMM"
        let text = formatter.string(from: date)
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    private func scheduleDate(_ date: Date) -> String? {
        let focusZone = model.focus.calendarZone
        let offset = calendarZone.secondsFromGMT(for: date)
        guard calendarZone.identifier != focusZone.identifier,
              offset != focusZone.secondsFromGMT(for: date) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.timeZone = calendarZone
        formatter.dateFormat = "d MMMM"
        let hours = abs(offset) / 3600
        let minutes = abs(offset) / 60 % 60
        let suffix = minutes == 0 ? "" : String(format: ":%02d", minutes)
        let label = offset == 0 ? "UTC" : "UTC\(offset < 0 ? "−" : "+")\(hours)\(suffix)"
        return formatter.string(from: date) + " · " + label
    }


    private func quickActions(compact: Bool) -> some View {
        Group {
            if model.isDevelopment {
                Button("Импорт базы…", systemImage: "externaldrive", action: { model.presentDataAction(.importDatabase) })
                    .traceAction()
                    .accessibilityIdentifier("overview-import")
                    .smokeRenderedLabel("overview-import")
            } else {
                Menu("Импорт саммари", systemImage: "externaldrive") {
                    Button("Импортировать саммари…") { model.presentDataAction(.summary) }
                    Button("Импортировать Obsidian…") { model.presentDataAction(.obsidian) }
                    Divider()
                    Button("Импортировать базу…") { model.presentDataAction(.importDatabase) }
                }
                .traceMenuAction()
                .help("Импортировать саммари, заметки Obsidian или копию базы")
                .accessibilityIdentifier("overview-import")
                .smokeRenderedLabel("overview-import")
            }
            Button("Быстрая запись  ⌘N", systemImage: "plus", action: model.openQuickEntry)
                .traceAction()
                .help("Открыть быстрый ввод (⌘N)")
                .accessibilityIdentifier("overview-create")
                .smokeRenderedLabel("overview-create")
            Button("Новая встреча…", systemImage: "calendar.badge.plus", action: newMeeting)
                .labelStyle(.iconOnly)
                .traceAction()
                .help("Записать встречу с человеком или по проекту")
                .accessibilityIdentifier("overview-new-meeting")
                .smokeRenderedLabel("overview-new-meeting")
        }
        .controlSize(compact ? .regular : .large)
    }

    @ViewBuilder private func dashboard(width: CGFloat, compact: Bool) -> some View {
        if width >= 730 {
            HStack(alignment: .top, spacing: 22) {
                attention(compact: width < 890)
                VStack(alignment: .leading, spacing: 18) {
                    schedule
                    risks
                    recent
                }
                .frame(width: min(365, width * 0.36))
            }
        } else {
            attention(compact: true)
            schedule
            risks
            recent
        }
        dayThread
    }

    private func attention(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 12 : 18) {
            if let next = OverviewMeeting.spotlight(in: overview.meetings.items, at: Date()) {
                OverviewMeetingCard(item: next, zone: calendarZone, compact: compact) {
                    openMeeting(next)
                }
            }
            TimelineView(.periodic(from: .now, by: 60)) { clock in
                UpcomingBriefView(workspace: model, now: clock.date, zone: calendarZone)
            }
            priorities
            let otherWaiting = overview.waiting.filter { item in
                !attentionItems.contains { $0.id == item.id }
            }
            if !otherWaiting.isEmpty {
                heading("Ожидаю ответа", link: "Все ожидания") {
                    model.focus.mode = .active
                    model.focus.activeFilter = .waiting
                    model.section = .focus
                }
                ForEach(otherWaiting) { entry in
                    row(entry, badge: "Ожидаю", tint: TraceTheme.warning, symbol: "clock")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(_ title: String, link: String, id: String? = nil,
                         action: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .smokeRenderedLabel("layout-overview-heading:" + title)
                .layoutPriority(1)
            Spacer(minLength: 0)
            Button(action: action) {
                HStack(spacing: 5) {
                    Text(link)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                        .accessibilityHidden(true)
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(controlInk)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(OverviewHoverStyle(tint: controlInk))
            .accessibilityIdentifier(id ?? link)
            .smokeRenderedLabel(id)
        }
    }

    private var schedule: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("Расписание", link: "Календарь", id: "overview-today-calendar") {
                guard model.sharedSearchScope != nil else { return }
                model.meetingCalendarDate = Date()
                model.section = .calendar
            }
            Text(scheduleDate(Date()) ?? Self.calendarDate(Date(), zone: calendarZone))
                .font(.system(size: 12)).foregroundStyle(TraceTheme.muted)
            Divider()
            switch overview.meetings {
            case .loading: loading
            case .failed(let message):
                TraceNotice(message: message)
                Button("Повторить") { refresh(reloadSchedule: true) }
                    .disabled(overview.refreshing)
                    .smokeRenderedLabel("overview-meetings-retry")
            case .ready(let items):
                if items.isEmpty {
                    Text("Нет запланированных встреч")
                        .foregroundStyle(TraceTheme.muted)
                        .smokeRenderedLabel("overview-meetings-empty")
                }
                ForEach(items) { item in
                    meetingRow(item)
                }
            }
        }
    }

    private func openMeeting(_ item: OverviewMeeting) {
        guard let day = overview.day, day.scope == model.sharedSearchScope,
              overview.meetings.items.contains(where: { $0.id == item.id }) else { return }
        openEntry(EntryDestination(sharedID: item.id, completed: item.meeting.completed))
    }

    private func meetingRow(_ item: OverviewMeeting) -> some View {
        Button { openMeeting(item) } label: {
            HStack(spacing: 9) {
                Text(OverviewMeetingCard.time(item.date, zone: calendarZone))
                    .monospacedDigit().foregroundStyle(TraceTheme.muted)
                    .frame(width: 40, alignment: .leading)
                Capsule().fill(item.meeting.completed ? TraceTheme.muted : controlInk)
                    .frame(width: 3, height: 26).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(TraceMarkdown.summary(item.meeting.title.isEmpty ? "Встреча" : item.meeting.title))
                        .fontWeight(.semibold).lineLimit(1)
                    if let project = item.meeting.projectTitle {
                        Text(project).font(.system(size: 11)).foregroundStyle(TraceTheme.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if item.id == OverviewMeeting.next(in: overview.meetings.items, at: Date())?.id {
                    badge("Далее", tint: controlInk)
                }
            }
            .font(.system(size: 12))
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: controlInk))
        .accessibilityElement(children: .combine)
        .smokeRenderedLabel("overview-meeting:" + item.id.uuidString.lowercased())
    }

    private var attentionItems: [OverviewPriority] {
        let items = overview.priorities.items
        let actions = items.filter { $0.entry.kind != "waiting" }
        return actions.isEmpty ? items : actions
    }

    private var priorities: some View {
        VStack(alignment: .leading, spacing: 7) {
            heading("Требуют внимания", link: "Открыть фокус") {
                model.focus.mode = .active
                model.focus.activeFilter = .all
                model.section = .focus
            }
            if let completionError { TraceNotice(message: completionError) }
            switch overview.priorities {
            case .loading: loading
            case .failed(let message): failure(message)
            case .ready(let items):
                if items.isEmpty {
                    emptyState("На сегодня дел нет", message: "Назначьте срок или напоминание в записи.")
                        .smokeRenderedLabel("overview-empty-priorities")
                } else {
                    HStack(spacing: 6) {
                        ForEach([FocusGroup.overdue, .today, .followUp]) { group in
                            let count = overview.counts[group, default: 0]
                            if count > 0 {
                                badge("\(group.title)  \(count)", tint: group == .overdue ? TraceTheme.danger : TraceTheme.muted)
                            }
                        }
                    }
                    ForEach(attentionItems) { item in
                        HStack(spacing: 10) {
                            if item.entry.kind == "action" {
                                Button("Завершить задачу", systemImage: "square") {
                                    Task { await complete(item.entry) }
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .help("Завершить задачу")
                                .disabled(!canComplete(item.entry))
                                .smokeRenderedLabel("overview-complete:" + item.entry.body)
                            }
                            row(item.entry, badge: item.group.title,
                                tint: item.group == .overdue ? TraceTheme.danger : controlInk,
                                symbol: item.entry.kind == "action" ? nil : "clock")
                                .smokeRenderedLabel("overview-priority:" + item.entry.body)
                        }
                        if item.id != items.last?.id { Divider() }
                    }
                }
            }
        }
    }

    private var risks: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("Проекты с риском", link: "Портфель", id: "overview-portfolio", action: openPortfolio)
                .disabled(model.sharedSearchScope == nil)
            ForEach(overview.risks.prefix(2)) { entry in
                if let id = entry.projectId, let title = overview.projects[id] {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                            Spacer(minLength: 0)
                            badge("Под риском", tint: TraceTheme.warning)
                        }
                        Text(TraceMarkdown.summary(entry.body)).font(.system(size: 11))
                            .foregroundStyle(TraceTheme.muted).lineLimit(2)
                        Button("Смотреть запись") { openEntry(EntryDestination(entry)) }
                            .buttonStyle(.link)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .tracePanel(padding: 12)
                }
            }
        }
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 6) {
            heading("Последние записи", link: "Входящие") { model.section = .inbox }
            Divider()
            switch overview.recent {
            case .loading: loading
            case .failed(let message): failure(message)
            case .ready(let entries):
                let items = recentEntries(entries)
                if entries.isEmpty {
                    emptyState("Пока нет записей", message: "Нажмите ⌘N, чтобы создать первую запись.")
                        .smokeRenderedLabel("overview-empty-recent")
                } else if items.isEmpty {
                    Text("Последние записи уже в разделе «Требуют внимания».")
                        .foregroundStyle(TraceTheme.muted)
                } else {
                    ForEach(items) { entry in
                        row(entry, badge: nil, tint: TraceTheme.muted, symbol: "doc.text")
                            .smokeRenderedLabel("overview-recent:" + entry.body)
                    }
                }
            }
        }
    }

    private func recentEntries(_ entries: [TraceEntry]) -> [TraceEntry] {
        var seen = Set(overview.priorities.items.map(\.id))
        return entries.filter { seen.insert($0.id).inserted }
    }

    private func canComplete(_ entry: TraceEntry) -> Bool {
        completing == nil && !overview.refreshing && !model.focus.busy && !model.inbox.busy
            && model.canSwitchDatabase && OverviewModel.canComplete(
                entry, in: overview.priorities.items, day: overview.day,
                scope: model.sharedSearchScope, hasDraft: model.inbox.hasChanges)
    }

    private func complete(_ entry: TraceEntry) async {
        guard canComplete(entry), let day = overview.day else { return }
        completing = entry.id
        completionError = nil
        defer { completing = nil }
        await model.focus.toggleDone(entry)
        guard model.sharedSearchScope == day.scope, overview.day == day else { return }
        completionError = model.focus.editError
        refresh()
    }

    private func row(_ entry: TraceEntry, badge title: String?, tint: Color, symbol: String?) -> some View {
        Button { openEntry(EntryDestination(entry)) } label: {
            HStack(spacing: 10) {
                if let symbol {
                    Image(systemName: symbol).frame(width: 16).foregroundStyle(tint).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(TraceMarkdown.summary(entry.body))
                        .font(.system(size: title == nil ? 12 : 13, weight: .medium)).lineLimit(2)
                    Text(context(entry)).font(.system(size: 11))
                        .foregroundStyle(TraceTheme.muted).lineLimit(1)
                }
                Spacer(minLength: 0)
                if let title {
                    badge(title, tint: tint)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TraceTheme.muted).accessibilityHidden(true)
                }
            }
            .frame(minHeight: title == nil ? 34 : 43)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: tint))
        .accessibilityElement(children: .combine)
        .smokeRenderedLabel("layout-overview-row:" + entry.body)
    }

    private func context(_ entry: TraceEntry) -> String {
        let context = overview.context(for: entry)
        if !context.isEmpty { return context }
        guard let date = entry.creationDate else { return entry.presentation.title }
        var format = Date.FormatStyle.dateTime.day().month(.wide).locale(Locale(identifier: "ru_RU"))
        format.timeZone = model.focus.calendarZone
        return entry.presentation.title + " · " + date.formatted(format)
    }

    private func badge(_ title: String, tint: Color) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: TraceRadius.badge))
            .fixedSize()
    }

    @ViewBuilder private var dayThread: some View {
        if let meeting = overview.recent.items.first(where: { entry in
            entry.kind == "meeting" && entry.projectId != nil && overview.meetings.items.contains { $0.id == entry.id }
        }),
           let projectID = meeting.projectId, let project = overview.projects[projectID],
           let linked = overview.priorities.items.first(where: { $0.entry.projectId == projectID })?.entry {
            TraceChoiceRow {
                Text("Нить дня · " + project).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                Button("Встреча") { openEntry(EntryDestination(meeting)) }
                Button("Проект") { Task { await model.openLinkedProject(projectID, scope: overview.day?.scope) } }
                Button("Задача") { openEntry(EntryDestination(linked)) }
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(TraceTheme.soft, in: RoundedRectangle(cornerRadius: TraceRadius.editor))
        }
    }

    private var loading: some View {
        TraceSkeleton(label: "Загружаем данные обзора", rows: 2)
    }

    private func failure(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            TraceNotice(message: message)
            Button("Загрузить снова") { refresh() }.disabled(overview.refreshing)
        }
    }

    private func emptyState(_ title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.body.weight(.medium))
            Text(message).foregroundStyle(TraceTheme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func unavailable(_ message: String) -> some View {
        WorkspaceConnectionRecovery(model: model, message: message, dataID: "overview-open-data")
            .tracePanel()
            .frame(maxWidth: 650, alignment: .leading)
    }

    private func refresh(reloadSchedule: Bool = false) {
        guard model.section == .overview || model.section == nil else { return }
        guard let scope = model.sharedSearchScope else {
            model.overview.hide()
            return
        }
        let day = OverviewDay(scope: scope, now: Date(), zone: calendarZone,
                              focusZone: model.focus.calendarZone, entryChange: model.entryChange)
        model.overview.show(day, reloadSchedule: reloadSchedule)
    }
}

struct OverviewHoverStyle: ButtonStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, tint: tint)
    }

    private struct Face: View {
        let configuration: Configuration
        let tint: Color
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        #if compiler(>=6.3)
        @Environment(\.accessibilityShowBorders) private var showBorders
        #else
        @Environment(\.accessibilityShowButtonShapes) private var showBorders
        #endif

        private var highlighted: Bool { configuration.isPressed || (hovering && isEnabled) }

        var body: some View {
            configuration.label
                .background {
                    let shape = RoundedRectangle(cornerRadius: TraceRadius.row, style: .continuous)
                    if highlighted {
                        shape.fill(reduceTransparency ? TraceTheme.paper : tint.opacity(configuration.isPressed ? 0.19 : 0.09))
                    }
                    if showBorders || contrast == .increased {
                        shape.strokeBorder(.primary, lineWidth: highlighted ? 2 : 1)
                    }
                }
                .onHover { hovering = $0 }
        }
    }
}
