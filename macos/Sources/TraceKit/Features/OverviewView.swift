import AppKit
import SwiftUI

struct OverviewView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.appearsActive) private var appearsActive
    @State private var portfolio: ProjectPortfolioSession?

    let model: WorkspaceModel
    let openEntry: (EntryDestination) -> Void
    let newMeeting: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 640 || geometry.size.height < 520
            let inset = compact ? TraceSpacing.compact : TraceSpacing.page
            let width = min(geometry.size.width - 2 * inset, TraceSpacing.readingWidth)
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? TraceSpacing.related : TraceSpacing.section) {
                    header(width: width)
                    switch model.connection {
                    case .waiting, .checking:
                        ProgressView("Открываем хранилище…").controlSize(.small)
                    case .unavailable(let message):
                        unavailable(message)
                    case .connected:
                        priorities(compact: compact)
                        recent(compact: compact)
                    }
                }
                .frame(maxWidth: TraceSpacing.readingWidth, alignment: .leading)
                .padding(.horizontal, inset)
                .padding(.vertical, compact ? TraceSpacing.related : TraceSpacing.section)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .sheet(item: $portfolio) { session in
                ProjectPortfolioView(workspace: model, session: session)
                    .frame(width: min(820, max(600, geometry.size.width)),
                           height: min(580, max(330, geometry.size.height - 32)))
            }
        }
        .traceSectionBackground()
        .onAppear(perform: refresh)
        .onDisappear { model.overview.hide() }
        .onChange(of: model.lastKnownScope) { _, known in
            portfolio?.checkScope(known)
            if portfolio?.expired == true { portfolio = nil }
        }
        .onChange(of: model.overviewDatabase) { _, _ in refresh() }
        .onChange(of: model.entryChange) { _, _ in refresh() }
        .onChange(of: model.focus.calendarZone) { _, _ in
            model.overview.reset()
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refresh() }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
                if NSApp.isActive { refresh() }
            }
        }
    }

    private var indigo: Color {
        if !appearsActive || contrast == .increased { return .primary }
        return scheme == .dark ? Color(red: 0.72, green: 0.69, blue: 1)
            : Color(red: 0.29, green: 0.23, blue: 0.68)
    }

    private var coral: Color {
        if !appearsActive || contrast == .increased { return .primary }
        return scheme == .dark ? Color(red: 1, green: 0.64, blue: 0.60)
            : Color(red: 0.67, green: 0.23, blue: 0.25)
    }

    private func header(width: CGFloat) -> some View {
        let wide = width >= 820
        let layout = wide
            ? AnyLayout(HStackLayout(alignment: .center, spacing: TraceSpacing.related))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: TraceSpacing.related))
        return layout {
            HStack(spacing: TraceSpacing.related) {
                TimelineView(.periodic(from: .now, by: 60)) { clock in
                    let zone = model.focus.calendarZone
                    HStack(spacing: TraceSpacing.related) {
                        calendarLeaf(clock.date, zone: zone)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Ваш день")
                                .font(.title.weight(.bold))
                                .accessibilityAddTraits(.isHeader)
                                .smokeRenderedLabel("layout-overview-title")
                            Text(Self.calendarDate(clock.date, zone: zone))
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .smokeRenderedLabel("layout-overview-date")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !wide, case .connected = model.connection {
                    portfolioButton
                }
            }
            if case .connected = model.connection {
                if wide {
                    HStack(spacing: TraceSpacing.inline) {
                        portfolioButton
                        quickActions
                    }
                    .controlSize(.large)
                    .fixedSize(horizontal: true, vertical: false)
                } else {
                    TraceChoiceRow { quickActions }
                        .controlSize(.regular)
                }
            }
        }
    }

    private var portfolioButton: some View {
        Button("Портфель проектов", systemImage: "folder") {
            if let scope = model.sharedSearchScope { portfolio = ProjectPortfolioSession(scope: scope) }
        }
        .traceAction()
        .disabled(model.sharedSearchScope == nil)
        .accessibilityIdentifier("overview-portfolio")
        .smokeRenderedLabel("overview-portfolio")
    }

    private func calendarLeaf(_ date: Date, zone: TimeZone) -> some View {
        let parts = Self.calendarParts(date, zone: zone)
        let shape = RoundedRectangle(cornerRadius: TraceRadius.row, style: .continuous)
        return VStack(spacing: 0) {
            Text(parts.weekday.uppercased())
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 17)
                .background(TraceTheme.accent)
            Text(parts.day)
                .font(.title2.weight(.semibold))
                .monospacedDigit()
                .frame(maxHeight: .infinity)
        }
        .frame(width: 52, height: 54)
        .background(TraceTheme.paper)
        .clipShape(shape)
        .overlay(shape.strokeBorder(TraceTheme.accent.opacity(contrast == .increased ? 1 : 0.4)))
        .accessibilityHidden(true)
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
        formatter.dateFormat = "EEEE, d MMMM yyyy"
        let text = formatter.string(from: date)
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    private var quickActions: some View {
        Group {
            Button("Новая запись", systemImage: "square.and.pencil", action: model.openQuickEntry)
                .traceAction(primary: true)
                .help("Открыть быстрый ввод (⌘N)")
                .accessibilityIdentifier("overview-create")
                .smokeRenderedLabel("overview-create")
            Button("Новая встреча…", systemImage: "calendar.badge.plus", action: newMeeting)
                .traceAction()
                .help("Записать встречу с человеком или по проекту")
                .accessibilityIdentifier("overview-new-meeting")
                .smokeRenderedLabel("overview-new-meeting")
            if model.isDevelopment {
                Button("Импорт базы…", systemImage: "arrow.down.doc") { model.presentDataAction(.importDatabase) }
                    .traceAction()
                    .help("Выбрать резервную копию базы")
                    .accessibilityIdentifier("overview-import")
                    .smokeRenderedLabel("overview-import")
            } else {
                Menu("Импорт", systemImage: "arrow.down.doc") {
                    Button("Импортировать саммари…") { model.presentDataAction(.summary) }
                    Button("Импортировать Obsidian…") { model.presentDataAction(.obsidian) }
                    Divider()
                    Button("Импортировать базу…") { model.presentDataAction(.importDatabase) }
                }
                .help("Импортировать саммари, заметки Obsidian или копию базы")
                .accessibilityIdentifier("overview-import")
                .smokeRenderedLabel("overview-import")
            }
        }
    }

    private func priorities(compact: Bool) -> some View {
        OverviewPanel(title: "Важное сегодня", symbol: "clock.badge.exclamationmark", tint: coral) {
            sectionLink("Открыть Фокус") { model.section = .focus }
        } content: {
            switch model.overview.priorities {
            case .loading:
                loading
            case .failed(let message):
                failure(message)
            case .ready(let items):
                if items.isEmpty {
                    emptyState("На сегодня дел нет", message: "Назначьте срок или напоминание в записи, чтобы увидеть её здесь.")
                        .smokeRenderedLabel("overview-empty-priorities")
                } else {
                    ForEach(items) { item in
                        row(item.entry, symbol: item.group.symbol, tint: coral, subtitle: priorityDate(item),
                            compact: compact, emphasized: true)
                            .smokeRenderedLabel("overview-priority:" + item.entry.body)
                        if item.id != items.last?.id { rowDivider }
                    }
                }
            }
        }
    }

    private func recent(compact: Bool) -> some View {
        OverviewPanel(title: "Последние записи", symbol: "tray.full.fill", tint: indigo) {
            sectionLink("Открыть Входящие") { model.section = .inbox }
        } content: {
            switch model.overview.recent {
            case .loading:
                loading
            case .failed(let message):
                failure(message)
            case .ready(let entries):
                let items = recentEntries(entries)
                if entries.isEmpty {
                    emptyState("Пока нет записей", message: model.isDevelopment
                               ? "Нажмите ⌘N, чтобы создать первую запись."
                               : "Нажмите ⌘N, чтобы записать мысль, или импортируйте готовые заметки.")
                        .smokeRenderedLabel("overview-empty-recent")
                } else if items.isEmpty {
                    Text("Все последние записи уже в разделе «Важное сегодня».")
                        .foregroundStyle(.secondary)
                        .padding(.leading, Self.contentIndent)
                } else {
                    ForEach(items) { entry in
                        row(entry, symbol: entry.presentation.symbol, tint: entryTint(entry),
                            subtitle: recentDate(entry), compact: compact, emphasized: false)
                            .smokeRenderedLabel("overview-recent:" + entry.body)
                        if entry.id != items.last?.id { rowDivider }
                    }
                }
            }
        }
    }

    private func recentEntries(_ entries: [TraceEntry]) -> [TraceEntry] {
        var seen = Set<UUID>()
        if case .ready(let priorities) = model.overview.priorities {
            seen.formUnion(priorities.map(\.id))
        }
        return entries.filter { seen.insert($0.id).inserted }
    }

    private func entryTint(_ entry: TraceEntry) -> Color {
        if !appearsActive || contrast == .increased { return .primary }
        switch entry.kind {
        case "waiting", "risk":
            return coral
        case "decision", "goal":
            return scheme == .dark ? Color(red: 0.44, green: 0.86, blue: 0.78)
                : Color(red: 0.08, green: 0.40, blue: 0.36)
        default:
            return indigo
        }
    }

    private func row(_ entry: TraceEntry, symbol: String, tint: Color, subtitle: String,
                     compact: Bool, emphasized: Bool) -> some View {
        Button { openEntry(EntryDestination(entry)) } label: {
            HStack(alignment: .center, spacing: Self.iconGap) {
                Image(systemName: symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(tint)
                    .frame(width: Self.iconWidth, height: Self.iconWidth)
                    .accessibilityHidden(true)
                if compact {
                    VStack(alignment: .leading, spacing: 3) {
                        rowTitle(entry)
                        rowSubtitle(subtitle, tint: tint, emphasized: emphasized)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    rowTitle(entry)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    rowSubtitle(subtitle, tint: tint, emphasized: emphasized)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .padding(.vertical, compact ? 7 : 8)
            .padding(.trailing, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: tint))
        .accessibilityElement(children: .combine)
    }

    private func rowTitle(_ entry: TraceEntry) -> some View {
        Text(TraceMarkdown.summary(entry.body))
            .lineLimit(2)
            .font(.body.weight(.medium))
            .smokeRenderedLabel("layout-overview-row:" + entry.body)
    }

    private func rowSubtitle(_ subtitle: String, tint: Color, emphasized: Bool) -> some View {
        Text(subtitle)
            .font(.callout.weight(emphasized ? .semibold : .regular))
            .monospacedDigit()
            .foregroundStyle(emphasized ? AnyShapeStyle(tint) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func priorityDate(_ item: OverviewPriority) -> String {
        let raw = item.group == .followUp ? item.entry.followUpAt : item.entry.dueAt
        guard let date = focusDate(raw) else { return item.group.title }
        return "\(item.group.title) · \(displayDate(date))"
    }

    private func recentDate(_ entry: TraceEntry) -> String {
        let label = entry.presentation.title
        guard let date = entry.creationDate else { return label }
        return "\(label) · \(displayDate(date))"
    }

    private func displayDate(_ date: Date) -> String {
        var format = Date.FormatStyle.dateTime.day().month(.abbreviated).hour().minute()
            .locale(Locale(identifier: "ru_RU"))
        format.timeZone = model.focus.calendarZone
        return date.formatted(format)
    }

    fileprivate static let iconWidth = TraceSpacing.iconRail
    fileprivate static let iconGap = TraceSpacing.inline
    private static let contentIndent = iconWidth + iconGap

    private var rowDivider: some View {
        Divider()
            .padding(.leading, Self.contentIndent)
            .accessibilityHidden(true)
    }

    private var loading: some View {
        ProgressView("Загружаем…")
            .controlSize(.small)
            .padding(.leading, Self.contentIndent)
    }

    private func failure(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            TraceNotice(message: message)
            Button("Загрузить снова", action: refresh).disabled(model.overview.refreshing)
        }
        .padding(.leading, Self.contentIndent)
        .padding(.vertical, 4)
    }

    private func emptyState(_ title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.body.weight(.medium))
            Text(message)
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, Self.contentIndent)
        .padding(.vertical, 4)
    }

    private func sectionLink(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .bold))
                    .accessibilityHidden(true)
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(indigo)
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: indigo))
        .fixedSize()
    }

    private func unavailable(_ message: String) -> some View {
        OverviewPanel(title: "Хранилище недоступно", symbol: "externaldrive.badge.exclamationmark", tint: coral) {
            EmptyView()
        } content: {
            WorkspaceConnectionRecovery(model: model, message: message, dataID: "overview-open-data")
                .padding(.leading, Self.contentIndent)
        }
        .frame(maxWidth: 650, alignment: .leading)
    }

    private func refresh() {
        guard model.canExport, model.section == .overview || model.section == nil else { return }
        model.overview.show(timeZone: model.focus.calendarZone.identifier)
    }
}

private struct OverviewPanel<Action: View, Content: View>: View {
    let title: String
    let symbol: String
    let tint: Color
    @ViewBuilder let action: () -> Action
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack(spacing: OverviewView.iconGap) {
                Image(systemName: symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(tint)
                    .frame(width: OverviewView.iconWidth, height: OverviewView.iconWidth)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .smokeRenderedLabel("layout-overview-heading:" + title)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                action()
            }
            content()
        }
        .tracePanel()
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
