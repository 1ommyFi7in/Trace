import AppKit
import SwiftUI

struct OverviewView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    let model: WorkspaceModel
    let openEntry: (EntryDestination) -> Void

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 640
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? 14 : 18) {
                    heading(compact: compact)
                    switch model.connection {
                    case .waiting, .checking:
                        ProgressView("Открываем хранилище…").controlSize(.small)
                    case .unavailable:
                        unavailable
                    case .connected:
                        VStack(alignment: .leading, spacing: 0) {
                            priorities(compact: compact)
                            Rectangle().fill(agendaBorder)
                                .frame(height: 1)
                                .padding(.horizontal, Self.panelInset)
                                .accessibilityHidden(true)
                            recent(compact: compact)
                        }
                        .background(agendaBackground, in: RoundedRectangle(cornerRadius: 19))
                        .overlay {
                            RoundedRectangle(cornerRadius: 19)
                                .strokeBorder(agendaBorder)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .shadow(color: .black.opacity(scheme == .dark ? 0.13 : 0.045), radius: 12, y: 4)
                    }
                }
                .frame(maxWidth: TraceSpacing.readingWidth, alignment: .leading)
                .padding(.horizontal, compact ? 16 : 24)
                .padding(.vertical, compact ? 14 : 20)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .background(scheme == .dark ? Color(nsColor: .windowBackgroundColor) : .white)
        .onAppear(perform: refresh)
        .onDisappear { model.overview.hide() }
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

    private var agendaBackground: Color {
        if contrast == .increased { return Color(nsColor: .controlBackgroundColor) }
        return scheme == .dark ? Color(red: 0.115, green: 0.112, blue: 0.144)
            : Color(red: 0.998, green: 0.995, blue: 0.988)
    }

    private var agendaBorder: Color {
        .primary.opacity(contrast == .increased ? 0.35 : 0.10)
    }

    private var indigo: Color {
        scheme == .dark ? Color(red: 0.72, green: 0.69, blue: 1)
            : Color(red: 0.29, green: 0.23, blue: 0.68)
    }

    private var coral: Color {
        scheme == .dark ? Color(red: 1, green: 0.64, blue: 0.60)
            : Color(red: 0.67, green: 0.23, blue: 0.25)
    }

    private func heading(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            TimelineView(.periodic(from: .now, by: 60)) { clock in
                let zone = model.focus.calendarZone
                let weekday = Self.calendarParts(clock.date, zone: zone).weekday
                    .capitalized(with: Locale(identifier: "ru_RU"))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ваш день")
                        .font(.system(size: compact ? 35 : 47, weight: .bold, design: .rounded))
                        .tracking(compact ? -1.1 : -1.8)
                        .accessibilityAddTraits(.isHeader)
                        .smokeRenderedLabel("layout-overview-title")
                    Text("\(weekday), \(Self.calendarDate(clock.date, zone: zone))")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .smokeRenderedLabel("layout-overview-date")
                }
            }
            if model.canExport { newEntry }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, compact ? 20 : 28)
        .padding(.vertical, compact ? 15 : 19)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { OverviewLandscape(night: scheme == .dark) }
        .clipShape(RoundedRectangle(cornerRadius: 21))
        .overlay {
            RoundedRectangle(cornerRadius: 21)
                .strokeBorder(.white.opacity(contrast == .increased ? 0.52 : 0.13))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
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
        formatter.dateStyle = .long
        return formatter.string(from: date)
    }

    private var newEntry: some View {
        Button(action: model.openQuickEntry) {
            HStack(spacing: 7) {
                Label("Новая запись", systemImage: "square.and.pencil")
                    .font(.system(size: 13, weight: .semibold))
                Text("⌘N")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.86))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 3)
        }
        .traceAction(primary: true)
        .buttonBorderShape(.capsule)
        .tint(Color(red: 0.33, green: 0.26, blue: 0.76))
        .controlSize(.large)
        .help("Новая запись (⌘N)")
        .smokeRenderedLabel("overview-create")
    }

    private func priorities(compact: Bool) -> some View {
        OverviewPanel(title: "Важное сегодня", symbol: "clock.badge.exclamationmark", tint: coral) {
            sectionLink("Все дела в Фокусе") { model.section = .focus }
        } content: {
            switch model.overview.priorities {
            case .loading:
                loading
            case .failed(let message):
                failure(message)
            case .ready(let items):
                if items.isEmpty {
                    emptyState("Срочных дел нет", message: "Здесь появятся сроки, просроченные дела и напоминания.")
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
            case .ready(let items):
                if items.isEmpty {
                    emptyState("Пока нет записей", message: "Запишите мысль, решение или следующее действие.")
                        .smokeRenderedLabel("overview-empty-recent")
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

    private func entryTint(_ entry: TraceEntry) -> Color {
        switch entry.kind {
        case "waiting", "risk":
            coral
        case "decision", "goal":
            scheme == .dark ? Color(red: 0.44, green: 0.86, blue: 0.78)
                : Color(red: 0.08, green: 0.40, blue: 0.36)
        default:
            indigo
        }
    }

    private func row(_ entry: TraceEntry, symbol: String, tint: Color, subtitle: String,
                     compact: Bool, emphasized: Bool) -> some View {
        Button { openEntry(EntryDestination(entry)) } label: {
            HStack(alignment: .center, spacing: Self.iconGap) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: Self.iconWidth, height: Self.iconWidth)
                    .background(tint.opacity(emphasized ? 0.14 : 0.085), in: RoundedRectangle(cornerRadius: 7))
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
            .padding(.vertical, compact ? 6 : 5)
            .padding(.trailing, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: tint))
        .accessibilityElement(children: .combine)
    }

    private func rowTitle(_ entry: TraceEntry) -> some View {
        Text(TraceMarkdown.summary(entry.body))
            .lineLimit(2)
            .font(.system(size: 13, weight: .semibold))
            .smokeRenderedLabel("layout-overview-row:" + entry.body)
    }

    private func rowSubtitle(_ subtitle: String, tint: Color, emphasized: Bool) -> some View {
        Text(subtitle)
            .font(.system(size: 11, weight: emphasized ? .semibold : .medium))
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

    fileprivate static let panelInset: CGFloat = 16
    fileprivate static let iconWidth: CGFloat = 28
    fileprivate static let iconGap: CGFloat = 10
    private static let contentIndent = iconWidth + iconGap

    private var rowDivider: some View {
        Rectangle().fill(agendaBorder)
            .frame(height: 1)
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
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(message)
                .font(.system(size: 12))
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
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(indigo)
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: indigo))
        .fixedSize()
    }

    private var unavailable: some View {
        OverviewPanel(title: "Хранилище недоступно", symbol: "externaldrive.badge.exclamationmark", tint: coral) {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                Text("Проверьте, запущены ли Docker и локальная база, затем повторите подключение.")
                    .fixedSize(horizontal: false, vertical: true)
                DisclosureGroup("Первый запуск") {
                    VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                        Text("1. Откройте Docker и дождитесь его готовности.")
                        Text(model.isDevelopment
                             ? "2. В Терминале из папки проекта выполните команду:"
                             : "2. В Терминале из папки комплекта Trace выполните команду:")
                        Text(model.isDevelopment ? "make db-up PROFILE=dev" : "python3 scripts/db.py up --profile prod")
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                        Text("3. Вернитесь в Trace и повторите подключение.")
                    }
                    .padding(.vertical, TraceSpacing.inline)
                }
                Button("Повторить подключение", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .traceAction(primary: true)
                    .accessibilityIdentifier("retry-connection")
            }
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
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: OverviewView.iconGap) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: OverviewView.iconWidth, height: OverviewView.iconWidth)
                    .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 16, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                    .smokeRenderedLabel("layout-overview-heading:" + title)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                action()
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, OverviewView.panelInset)
        .padding(.vertical, 11)
    }
}

private struct OverviewHoverStyle: ButtonStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, tint: tint)
    }

    private struct Face: View {
        let configuration: Configuration
        let tint: Color
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(tint.opacity(configuration.isPressed ? 0.19 : hovering && isEnabled ? 0.09 : 0))
                        .padding(.horizontal, -4)
                }
                .onHover { hovering = $0 }
        }
    }
}

private struct OverviewLandscape: View {
    let night: Bool

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            let sky = night
                ? [ink(0x181530), ink(0x302952), ink(0x777398)]
                : [ink(0x322A6B), ink(0x635498), ink(0xE6A6A3)]
            context.fill(Path(bounds), with: .linearGradient(
                Gradient(colors: sky),
                startPoint: point(0.25, 0.02, in: size),
                endPoint: point(0.96, 0.88, in: size)
            ))

            let center = point(0.80, 0.35, in: size)
            let radius = size.height * (night ? 0.105 : 0.154)
            let halo = size.height * 0.52
            let light = ink(night ? 0xC2C8FF : 0xFFD6A7)
            let glow = Gradient(stops: [
                .init(color: light.opacity(night ? 0.30 : 0.58), location: 0),
                .init(color: light.opacity(night ? 0.10 : 0.26), location: 0.42),
                .init(color: light.opacity(0), location: 1)
            ])
            context.fill(circle(center, radius: halo), with: .radialGradient(
                glow, center: center, startRadius: radius * 0.55, endRadius: halo
            ))

            if night {
                let moon = Path { path in
                    path.move(to: CGPoint(x: center.x + 0.10 * radius, y: center.y - radius))
                    path.addCurve(to: CGPoint(x: center.x + 0.97 * radius, y: center.y + 0.32 * radius),
                                  control1: CGPoint(x: center.x - 0.66 * radius, y: center.y - 0.39 * radius),
                                  control2: CGPoint(x: center.x - 0.09 * radius, y: center.y + 0.57 * radius))
                    path.addCurve(to: CGPoint(x: center.x + 0.10 * radius, y: center.y - radius),
                                  control1: CGPoint(x: center.x + 0.51 * radius, y: center.y + 1.79 * radius),
                                  control2: CGPoint(x: center.x - 2.21 * radius, y: center.y - 0.01 * radius))
                    path.closeSubpath()
                }
                context.fill(moon, with: .color(ink(0xE7E2FF)))
            } else {
                context.fill(circle(center, radius: radius), with: .linearGradient(
                    Gradient(colors: [ink(0xFFF1C7), ink(0xFFB58D)]),
                    startPoint: CGPoint(x: center.x, y: center.y - radius),
                    endPoint: CGPoint(x: center.x, y: center.y + radius)
                ))
            }

            let stars: [(x: CGFloat, y: CGFloat, radius: CGFloat)] = night
                ? [(0.52, 0.22, 1), (0.58, 0.34, 0.8), (0.63, 0.14, 1.2),
                   (0.69, 0.28, 0.8), (0.74, 0.16, 1), (0.87, 0.18, 1.35),
                   (0.92, 0.34, 0.8), (0.96, 0.13, 0.8)]
                : [(0.60, 0.18, 0.8), (0.68, 0.31, 0.65), (0.91, 0.17, 0.85), (0.95, 0.28, 0.65)]
            for star in stars {
                context.fill(circle(point(star.x, star.y, in: size), radius: star.radius),
                             with: .color(.white.opacity(night ? 0.77 : 0.54)))
            }

            let far = Path { path in
                path.move(to: point(0, 0.66, in: size))
                path.addCurve(to: point(0.61, 0.54, in: size),
                              control1: point(0.29, 0.61, in: size), control2: point(0.41, 0.46, in: size))
                path.addCurve(to: point(0.82, 0.66, in: size),
                              control1: point(0.70, 0.57, in: size), control2: point(0.75, 0.68, in: size))
                path.addCurve(to: point(1, 0.48, in: size),
                              control1: point(0.89, 0.64, in: size), control2: point(0.93, 0.46, in: size))
                closeRidge(&path, size: size)
            }
            context.fill(far, with: ridgeGradient(0x736BB0, 0xD0A3BC, nightColors: (0x39366A, 0x79749D), size: size))

            let middle = Path { path in
                path.move(to: point(0, 0.70, in: size))
                path.addCurve(to: point(0.52, 0.59, in: size),
                              control1: point(0.22, 0.84, in: size), control2: point(0.41, 0.53, in: size))
                path.addCurve(to: point(0.75, 0.77, in: size),
                              control1: point(0.61, 0.64, in: size), control2: point(0.68, 0.80, in: size))
                path.addCurve(to: point(1, 0.61, in: size),
                              control1: point(0.85, 0.75, in: size), control2: point(0.94, 0.54, in: size))
                closeRidge(&path, size: size)
            }
            context.fill(middle, with: ridgeGradient(0x433986, 0x997DB7, nightColors: (0x23224B, 0x555182), size: size))

            let near = Path { path in
                path.move(to: point(0, 0.77, in: size))
                path.addCurve(to: point(0.60, 0.81, in: size),
                              control1: point(0.23, 0.75, in: size), control2: point(0.45, 0.94, in: size))
                path.addCurve(to: point(1, 0.71, in: size),
                              control1: point(0.77, 0.67, in: size), control2: point(0.88, 0.58, in: size))
                closeRidge(&path, size: size)
            }
            context.fill(near, with: ridgeGradient(0x2B245D, 0x514489, nightColors: (0x15132D, 0x343464), size: size))

            let haze = Path { path in
                path.move(to: point(0.55, 0.89, in: size))
                path.addQuadCurve(to: point(0.96, 0.75, in: size), control: point(0.79, 0.72, in: size))
                path.move(to: point(0.66, 0.95, in: size))
                path.addQuadCurve(to: point(1, 0.79, in: size), control: point(0.85, 0.77, in: size))
            }
            context.stroke(haze, with: .linearGradient(
                Gradient(colors: [.clear, ink(0xE6D7FE).opacity(0.25), .clear]),
                startPoint: point(0.55, 1, in: size),
                endPoint: point(1, 0.70, in: size)
            ), lineWidth: 0.65)

            let textBase = ink(night ? 0x161429 : 0x27204F)
            context.fill(Path(bounds), with: .linearGradient(
                Gradient(stops: [
                    .init(color: textBase, location: 0.10),
                    .init(color: textBase.opacity(0.83), location: 0.34),
                    .init(color: textBase.opacity(0), location: 0.76)
                ]),
                startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)
            ))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func ridgeGradient(_ left: UInt32, _ right: UInt32, nightColors: (UInt32, UInt32),
                               size: CGSize) -> GraphicsContext.Shading {
        .linearGradient(
            Gradient(colors: night ? [ink(nightColors.0), ink(nightColors.1)] : [ink(left), ink(right)]),
            startPoint: point(0.39, 1, in: size), endPoint: point(1, 0.5, in: size)
        )
    }

    private func closeRidge(_ path: inout Path, size: CGSize) {
        path.addLine(to: point(1, 1, in: size))
        path.addLine(to: point(0, 1, in: size))
        path.closeSubpath()
    }

    private func point(_ x: CGFloat, _ y: CGFloat, in size: CGSize) -> CGPoint {
        CGPoint(x: x * size.width, y: y * size.height)
    }

    private func circle(_ center: CGPoint, radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                               width: radius * 2, height: radius * 2))
    }

    private func ink(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255,
              green: Double((hex >> 8) & 255) / 255,
              blue: Double(hex & 255) / 255)
    }
}
