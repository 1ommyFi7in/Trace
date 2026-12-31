import SwiftUI

enum TraceControlAccent: String, CaseIterable {
    case blue, neutral, green, plum

    var title: String {
        switch self {
        case .blue: "Синий"
        case .neutral: "Графит"
        case .green: "Зелёный"
        case .plum: "Сливовый"
        }
    }

    var tint: Color {
        switch self {
        case .blue: TraceTheme.primary
        case .neutral: Color(red: 0.37, green: 0.39, blue: 0.42)
        case .green: Color(red: 0.07, green: 0.46, blue: 0.35)
        case .plum: Color(red: 0.54, green: 0.25, blue: 0.55)
        }
    }

    /// A lighter variant in dark mode for text, outlines and focus indicators.
    var ink: Color {
        switch self {
        case .blue: TraceTheme.accent
        case .neutral: TraceTheme.adaptive(0x454950, 0xd1d4d8)
        case .green: TraceTheme.ocean
        case .plum: TraceTheme.adaptive(0x793779, 0xe9a9ef)
        }
    }
}

public extension WorkspaceModel {
    var controlTint: Color { controlAccent.tint }
}

private enum SettingsGroup: String, CaseIterable {
    case appearance = "Оформление"
    case notifications = "Уведомления"
    case keys = "Горячие клавиши"
    case zone = "Часовой пояс"
    case storage = "Данные"
    case version = "О Trace"
}

public struct TraceSettingsView: View {
    @Bindable var model: WorkspaceModel

    private let returnToOverview: Bool

    public init(model: WorkspaceModel, returnToOverview: Bool = false) {
        self.model = model
        self.returnToOverview = returnToOverview
    }

    @State private var activeGroup: SettingsGroup = .appearance

    public var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 630 || geometry.size.height < 500
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: compact ? 12 : 18) {
                        TracePageHeader(title: "Настройки", subtitle: "Оформление, уведомления и локальное хранилище.",
                                        eyebrow: "Пространство") {
                            if returnToOverview {
                                Button("В обзор", systemImage: "arrow.left") { model.section = .overview }
                                    .traceAction().accessibilityIdentifier("settings-return")
                            }
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 7) {
                                ForEach(SettingsGroup.allCases, id: \.self) { group in
                                    Button {
                                        activeGroup = group
                                        reader.scrollTo(group, anchor: .top)
                                    } label: {
                                        Text(group.rawValue)
                                            .font(.system(size: 12, weight: .semibold))
                                            .padding(.horizontal, 10).frame(height: 32)
                                            .background(activeGroup == group ? model.controlTint.opacity(0.15) : TraceTheme.paper,
                                                        in: RoundedRectangle(cornerRadius: TraceRadius.control))
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .smokeRenderedLabel("settings-tab:" + group.rawValue)
                                    .accessibilityAddTraits(activeGroup == group ? .isSelected : [])
                                }
                            }
                        }
                        settingsPanel(.appearance) { appearanceControls }
                        settingsPanel(.notifications) {
                            ReminderPreferences(reminders: model.reminders)
                                .environment(\.timeZone, model.focus.calendarZone)
                        }
                        settingsPanel(.keys) {
                            LabeledContent("Быстрая запись", value: "⌘N")
                            LabeledContent("Команды", value: "⌘K")
                            LabeledContent("Поиск по Trace", value: "⇧⌘F")
                            if model.hotKey.available {
                                Divider()
                                hotKeySettings
                            }
                        }
                        settingsPanel(.zone) { zoneControls }
                        settingsPanel(.storage) { storageControls }
                        settingsPanel(.version) {
                            LabeledContent(model.isDevelopment ? "Trace Dev" : "Trace") {
                                Text(versionDescription)
                                    .textSelection(.enabled)
                                    .accessibilityIdentifier("settings-version")
                                    .smokeRenderedLabel("settings-version")
                                    .smokeRenderedLabel(versionDescription)
                            }
                        }
                        #if DEBUG
                        if model.isDevelopment && model.hello?.profile == "dev" {
                            DeveloperSettings(model: model.developer, refreshConnection: model.refresh)
                                .tracePanel()
                        }
                        #endif
                    }
                    .frame(maxWidth: 1156, alignment: .leading)
                    .padding(.horizontal, compact ? 16 : 30)
                    .padding(.vertical, compact ? 14 : 22)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
        .traceSectionBackground()
        .frame(minWidth: 400, idealWidth: 860, minHeight: 300, idealHeight: 670)
    }

    private func settingsPanel<Content: View>(_ group: SettingsGroup,
                                                @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Text(group.rawValue).font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tracePanel()
        .id(group)
    }

    private var appearanceControls: some View {
        let themes = TraceSegments("Оформление", selection: $model.appearance,
                                   values: TraceAppearance.allCases, title: \.title)
        .fixedSize()
        .accessibilityIdentifier("appearance")
        .smokeRenderedLabel("Оформление")
        let accents = HStack(spacing: 6) {
            ForEach(TraceControlAccent.allCases, id: \.self) { accent in
                let selected = accent == model.controlAccent
                Button { model.controlAccent = accent } label: {
                    HStack(spacing: 5) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle.fill")
                            .foregroundStyle(accent.tint)
                        Text(accent.title).font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 6).frame(height: 28)
                    .overlay(RoundedRectangle(cornerRadius: TraceRadius.control).strokeBorder(selected ? accent.tint : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .smokeRenderedLabel("settings-accent:" + accent.rawValue)
            }
        }.fixedSize()
        return ViewThatFits(in: .horizontal) {
            HStack { themes; Spacer(); accents }
            VStack(alignment: .leading, spacing: 10) { themes; accents }
            VStack(alignment: .leading, spacing: 10) {
                themes
                Picker("Цвет кнопок", selection: $model.controlAccent) {
                    ForEach(TraceControlAccent.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
        }
    }

    private var zoneControls: some View {
        @Bindable var focus = model.focus
        return VStack(alignment: .leading, spacing: 6) {
            Picker("Планирование и напоминания", selection: $focus.zone) {
                Text("Системный").tag(String?.none)
                Text("UTC").tag(Optional("UTC"))
                ForEach(TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" }, id: \.self) {
                    Text($0).tag(Optional($0))
                }
            }
            Text("Календарь встреч использует часовой пояс Mac.")
                .font(.callout).foregroundStyle(TraceTheme.muted)
        }
    }

    @ViewBuilder private var storageControls: some View {
        LabeledContent("Профиль", value: model.isDevelopment ? "Разработка" : "Личный")
        LabeledContent("Подключение") { ConnectionStatus(state: model.connection) }
        if case .connected(let health) = model.connection {
            if let schema = health.schema { LabeledContent("Схема", value: String(schema)) }
            if let workspace = health.workspace {
                LabeledContent("Рабочее пространство", value: workspace.uuidString.lowercased())
                    .textSelection(.enabled)
            }
        }
        TraceChoiceRow {
            Button("Проверить подключение", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                .traceAction().disabled(!model.canRefresh)
            if returnToOverview {
                Button("Импорт и экспорт", systemImage: "externaldrive") { model.section = .transfer }
                    .traceAction()
            }
        }
    }

    private var versionDescription: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard let version, let build else { return "Сборка без номера версии" }
        return "Версия \(version) · сборка \(build)"
    }

    private var hotKeySettings: some View {
        @Bindable var hotKey = model.hotKey
        return VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Picker("Модификаторы", selection: $hotKey.proposed.modifiers) {
                ForEach(CaptureModifiers.allCases) { Text($0.title).tag($0) }
            }
            Picker("Клавиша", selection: $hotKey.proposed.key) {
                ForEach(CaptureKey.allCases) { Text($0.title).tag($0) }
            }
            LabeledContent("Глобальное сочетание", value: hotKey.active?.title ?? "Выключено")
            TraceChoiceRow {
                Button("Применить") { hotKey.apply() }
                    .traceAction(primary: true)
                    .disabled(hotKey.active == hotKey.proposed)
                if hotKey.active != nil {
                    Button("Отключить") { hotKey.disable() }
                }
            }
            if let error = hotKey.error {
                TraceNotice(message: error)
            }
        }
    }
}
