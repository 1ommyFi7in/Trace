import SwiftUI

struct ReminderPreferences: View {
    @Bindable var reminders: ReminderCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            LabeledContent("Разрешение macOS") {
                switch reminders.authorization {
                case .notDetermined: Text("Не запрашивалось")
                case .denied: Text("Запрещено")
                case .allowed: Text("Разрешено")
                }
            }
            if reminders.authorization == .notDetermined {
                Button("Разрешить уведомления", systemImage: "bell") {
                    Task { await reminders.enableNotifications() }
                }
                .traceAction(primary: true)
                .disabled(reminders.scope == nil || reminders.requestingPermission)
                .smokeRenderedLabel("reminders-enable")
            }
            if reminders.authorization == .denied {
                Text("Разрешение можно изменить в разделе «Уведомления» системных настроек macOS.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Toggle("Доставлять уведомления", isOn: $reminders.settings.enabled)
                .disabled(reminders.authorization != .allowed && !reminders.hasRequestedPermission)
            Toggle("Звук", isOn: $reminders.settings.sound)
                .smokeRenderedLabel("reminders-sound")
            Toggle("Показывать текст записи в уведомлении", isOn: $reminders.settings.showTitle)
            Picker("Напоминание о сроке", selection: $reminders.settings.leadMinutes) {
                Text("Не уведомлять о сроке").tag(Int?.none)
                Text("В момент срока").tag(Optional(0))
                Text("За 5 минут").tag(Optional(5))
                Text("За 15 минут").tag(Optional(15))
                Text("За 30 минут").tag(Optional(30))
                Text("За час").tag(Optional(60))
                Text("За день").tag(Optional(1440))
            }
            if let error = reminders.error { TraceNotice(message: error) }
        }
        .toggleStyle(ReminderCheckbox())
    }
}

private struct ReminderCheckbox: ToggleStyle {
    @Environment(\.traceControlTint) private var tint
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 5) {
                let shape = RoundedRectangle(cornerRadius: 5)
                shape.fill(configuration.isOn ? tint : Color.primary.opacity(0.1))
                    .frame(width: 16, height: 16)
                    .overlay {
                        if configuration.isOn {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        if contrast == .increased { shape.strokeBorder(.primary) }
                    }
                configuration.label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.checkbox)
        }
    }
}

struct UpcomingReminders: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.timeZone) private var timeZone
    let reminders: ReminderCoordinator
    let open: (EntryDestination) -> Void
    @State private var selected: ReminderOccurrence?
    @State private var showSettings = false
    @State private var editingRule = false

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            TraceSectionHeading("Напоминания", symbol: "bell", tint: .orange)
            DisclosureGroup("Настройки уведомлений", isExpanded: $showSettings) {
                ReminderPreferences(reminders: reminders).padding(.top, TraceSpacing.inline)
            }
            ScrollView {
                if let selected {
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        Button("Все будущие события", systemImage: "chevron.left") { self.selected = nil }
                            .disabled(editingRule)
                        Text(verbatim: selected.title).font(.headline)
                        ReminderRuleControls(reminders: reminders, entryId: selected.payload.entryId,
                                             editing: $editingRule)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    LazyVStack(alignment: .leading, spacing: TraceSpacing.inline) {
                        Text("Будущее расписание").font(.headline)
                        if reminders.upcoming.isEmpty {
                            Text(reminders.scope == nil ? "Подключитесь к хранилищу, чтобы увидеть расписание." : "Будущих событий пока нет.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(reminders.upcoming) { item in
                            HStack(spacing: TraceSpacing.related) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: item.title).lineLimit(2)
                                    Text(item.label + " · " + scheduledDate(item.date))
                                        .foregroundStyle(.secondary).font(.caption)
                                }
                                Spacer(minLength: 4)
                                Button("Изменить напоминания", systemImage: "bell.badge") { selected = item }
                                    .labelStyle(.iconOnly)
                                    .help("Изменить напоминания")
                                Button("Открыть запись", systemImage: "arrow.up.right") {
                                    dismiss()
                                    open(EntryDestination(reminder: item))
                                }
                                .labelStyle(.iconOnly)
                                .help("Открыть запись")
                            }
                            .tracePanel(padding: TraceSpacing.inline)
                            .smokeRenderedLabel("reminder-item:" + item.sourceTitle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .smokeRenderedLabel("reminders-upcoming")
                }
            }
            Text("macOS получает до 48 ближайших уведомлений. Trace обновляет очередь, пока приложение работает.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Готово") { dismiss() }
                    .traceAction(primary: true)
                    .keyboardShortcut(.defaultAction)
                    .smokeRenderedLabel("reminders-done")
                    .disabled(editingRule)
            }
        }
        .padding(TraceSpacing.section)
        .frame(width: 490, height: 525)
        .onAppear {
            showSettings = reminders.authorization != .allowed
            reminders.showUpcoming()
        }
        .onDisappear { reminders.hideUpcoming() }
        .interactiveDismissDisabled(editingRule)
    }

    private func scheduledDate(_ value: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let sameYear = calendar.isDate(value, equalTo: Date(), toGranularity: .year)
        var format = Date.FormatStyle.dateTime.day().month().hour().minute()
        if !sameYear { format = format.year() }
        format.timeZone = timeZone
        return value.formatted(format)
    }

}

struct ReminderRuleControls: View {
    let reminders: ReminderCoordinator
    let entryId: UUID
    @Binding var editing: Bool
    @State private var draft: ReminderRule?

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Text("Отдельные напоминания").font(.headline)
            ForEach(reminders.rules(for: entryId)) { rule in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(rule.date, format: .dateTime.day().month().hour().minute())
                        Text(rule.repeatRule.title).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    Button("Изменить", systemImage: "pencil") { draft = rule }
                        .labelStyle(.iconOnly)
                    Button("Удалить", systemImage: "trash") {
                        reminders.removeRule(rule.id)
                        if draft?.id == rule.id { draft = nil }
                    }
                    .labelStyle(.iconOnly)
                }
            }
            if let rule = Binding($draft) {
                DatePicker("Дата и время", selection: rule.date)
                Picker("Повтор", selection: rule.repeatRule) {
                    ForEach(ReminderRepeat.allCases) { Text($0.title).tag($0) }
                }
                TraceChoiceRow {
                    Button("Отмена") { draft = nil }
                    Button("Сохранить напоминание") {
                        reminders.saveRule(rule.wrappedValue)
                        draft = nil
                    }
                    .traceAction(primary: true)
                    .keyboardShortcut(.defaultAction)
                }
            } else {
                Button("Добавить напоминание", systemImage: "bell.badge") {
                    draft = ReminderRule(entryId: entryId, date: Date().addingTimeInterval(3600))
                }
                .traceAction()
                .disabled(reminders.scope == nil)
            }
        }
        .onChange(of: draft != nil) { _, active in editing = active }
    }
}
