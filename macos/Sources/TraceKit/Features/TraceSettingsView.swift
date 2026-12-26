import SwiftUI

public struct TraceSettingsView: View {
    @Bindable var model: WorkspaceModel

    private let returnToOverview: Bool

    public init(model: WorkspaceModel, returnToOverview: Bool = false) {
        self.model = model
        self.returnToOverview = returnToOverview
    }

    public var body: some View {
        Form {
            Section {
                LabeledContent(model.isDevelopment ? "Trace Dev" : "Trace") {
                    Text(versionDescription)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("settings-version")
                        .smokeRenderedLabel("settings-version")
                        .smokeRenderedLabel(versionDescription)
                }
            }
            if returnToOverview {
                Button("Вернуться в обзор", systemImage: "arrow.left") { model.section = .overview }
                    .traceAction()
                    .accessibilityIdentifier("settings-return")
            }
            Section("Интерфейс") {
                Picker("Оформление", selection: $model.appearance) {
                    ForEach(TraceAppearance.allCases) { appearance in
                        Text(appearance.title).tag(appearance)
                    }
                }
                .accessibilityIdentifier("appearance")
                .smokeRenderedLabel("Оформление")
            }
            if model.hotKey.available {
                hotKeySettings
            }
            Section("Напоминания") {
                ReminderPreferences(reminders: model.reminders)
                    .environment(\.timeZone, model.focus.calendarZone)
            }
            Section("Хранилище") {
                LabeledContent("Профиль", value: model.isDevelopment ? "Разработка" : "Личный")
                LabeledContent("Подключение") {
                    ConnectionStatus(state: model.connection)
                }
                if case .connected(let health) = model.connection {
                    if let schema = health.schema {
                        LabeledContent("Схема", value: String(schema))
                    }
                    if let workspace = health.workspace {
                        LabeledContent("Рабочее пространство", value: workspace.uuidString.lowercased())
                            .textSelection(.enabled)
                    }
                }
                if !model.isChecking {
                    Button("Проверить подключение", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                        .traceAction()
                        .disabled(!model.canRefresh)
                }
            }
            #if DEBUG
            if model.isDevelopment && model.hello?.profile == "dev" {
                DeveloperSettings(model: model.developer, refreshConnection: model.refresh)
            }
            #endif
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .traceSectionBackground()
        .frame(minWidth: 420, minHeight: 300)
    }

    private var versionDescription: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard let version, let build else { return "Сборка без номера версии" }
        return "Версия \(version) · сборка \(build)"
    }

    private var hotKeySettings: some View {
        @Bindable var hotKey = model.hotKey
        return Section("Быстрый ввод") {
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
