import SwiftUI

struct AppleCalendarView: View {
    @Environment(\.traceControlInk) private var controlInk
    let model: AppleCalendarModel
    @Environment(\.dismiss) private var dismiss
    @State private var choosingSource = false
    @State private var incoming = true
    @State private var preview: AppleTransfer?

    private var calendar: Calendar { model.month.calendar }
    private var rows: [AppleTransfer] { incoming ? model.incoming : model.outgoing }

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            header
            Divider()
            if let preview, let source = model.selected {
                confirmation(preview, source: source)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        status
                        if !model.connected || model.denied {
                            access
                        } else if let selected = model.selected, !choosingSource {
                            calendarSelection(selected)
                            if model.ready { transfers(selected) }
                        } else {
                            sourceList
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(choosingSource ? nil : model.selectedID)
            }
        }
        .padding(TraceSpacing.panel)
        .disabled(model.busy)
        .interactiveDismissDisabled(model.busy)
        .onChange(of: model.selectedID) { preview = nil }
        .onDisappear { model.close() }
    }

    private var header: some View {
        HStack(spacing: TraceSpacing.related) {
            TraceGlyph(symbol: "calendar", tint: TraceTheme.danger, size: 38)
            VStack(alignment: .leading, spacing: 3) {
                Text("Apple Calendar")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(date(model.month.interval.start, format: "LLLL yyyy").capitalized + " · " + calendar.timeZone.identifier)
                    .font(.callout)
                    .foregroundStyle(TraceTheme.muted)
            }
            Spacer(minLength: 0)
            if model.busy {
                ProgressView().controlSize(.small).accessibilityLabel("Работа с календарём")
            }
            if preview == nil {
                Button("Закрыть") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .smokeRenderedLabel("apple-close")
            }
        }
    }

    @ViewBuilder private var status: some View {
        if let message = model.message {
            Label(message, systemImage: model.lastApplied == nil ? "info.circle" : "checkmark.circle")
                .foregroundStyle(model.lastApplied == nil ? TraceTheme.muted : TraceTheme.ocean)
                .fixedSize(horizontal: false, vertical: true)
                .smokeRenderedLabel(model.lastApplied.map { "apple-saved:" + $0 })
        }
        if let error = model.error {
            TraceNotice(message: error)
                .smokeRenderedLabel("apple-error")
        }
    }

    private var access: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            if model.denied {
                Label("Доступ к календарям закрыт", systemImage: "lock")
                    .smokeRenderedLabel("apple-denied")
                    .font(.headline)
                Text("В Системных настройках откройте «Конфиденциальность и безопасность» → «Календари». Разрешите Orbit полный доступ и повторите подключение.")
            } else {
                Label("Перенос встреч по одной", systemImage: "arrow.left.arrow.right")
                    .font(.headline)
                Text("Для чтения и записи встреч macOS запрашивает полный доступ к календарям. После подключения выберите календарь, чтобы прочитать события за указанный месяц.")
                Text("Каждую встречу можно проверить перед сохранением. Заметки и приглашения не переносятся.")
                    .foregroundStyle(TraceTheme.muted)
            }
            Button(model.denied ? "Повторить подключение" : "Подключить Apple Calendar") { model.connect() }
                .traceAction(primary: true)
                .smokeRenderedLabel("apple-connect")
        }
        .fixedSize(horizontal: false, vertical: true)
        .tracePanel()
    }

    private var sourceList: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Text("Выберите календарь")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("Orbit прочитает события за месяц только из выбранного календаря.")
                .font(.callout).foregroundStyle(TraceTheme.muted)
            if model.sources.isEmpty && !model.busy {
                Text("Доступных календарей нет.")
                Button("Повторить подключение") { model.connect() }
                    .traceAction()
                    .smokeRenderedLabel("apple-connect")
            }
            ForEach(model.sources) { source in
                Button {
                    choosingSource = false
                    incoming = true
                    model.select(source.id)
                } label: {
                    HStack(spacing: TraceSpacing.related) {
                        TraceGlyph(symbol: source.writable ? "calendar" : "lock", tint: controlInk)
                        sourceTitle(source)
                        Image(systemName: source.id == model.selectedID ? "checkmark" : "chevron.right")
                            .foregroundStyle(TraceTheme.muted)
                            .accessibilityHidden(true)
                    }
                    .padding(TraceSpacing.related)
                    .contentShape(Rectangle())
                }
                .buttonStyle(OverviewHoverStyle(tint: controlInk))
                .traceSurface()
                .accessibilityHint("Загрузить встречи за месяц")
                .smokeRenderedLabel("apple-source:" + source.id)
            }
        }
    }

    private func sourceTitle(_ source: AppleCalendarSource) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(source.title)
                .font(.body.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Text(source.writable ? "Чтение и запись" : "Только чтение")
                .font(.caption).foregroundStyle(TraceTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func calendarSelection(_ selected: AppleCalendarSource) -> some View {
        HStack(spacing: TraceSpacing.inline) {
            sourceTitle(selected)
            Button("Сменить") { choosingSource = true }
                .traceAction()
                .accessibilityLabel("Сменить календарь")
                .smokeRenderedLabel("apple-change-source")
            Button("Обновить", systemImage: "arrow.clockwise") { model.refresh() }
                .labelStyle(.iconOnly)
                .traceAction()
                .help("Загрузить встречи заново")
                .smokeRenderedLabel("apple-refresh")
        }
    }

    @ViewBuilder private func transfers(_ selected: AppleCalendarSource) -> some View {
        TraceChoiceRow {
            Button("В Orbit · \(model.incoming.count)", systemImage: "arrow.down.circle") { incoming = true }
                .traceAction(primary: incoming)
                .accessibilityAddTraits(incoming ? .isSelected : [])
                .smokeRenderedLabel("apple-incoming")
            Button("В Apple Calendar · \(model.outgoing.count)", systemImage: "arrow.up.circle") { incoming = false }
                .traceAction(primary: !incoming)
                .accessibilityAddTraits(!incoming ? .isSelected : [])
                .smokeRenderedLabel("apple-outgoing")
        }
        if !incoming && !selected.writable {
            Label("Этот календарь доступен только для чтения. Для записи выберите другой.",
                  systemImage: "lock")
                .foregroundStyle(TraceTheme.muted)
        } else if rows.isEmpty {
            Text(incoming ? "За этот месяц нет событий для переноса в Orbit." :
                "За этот месяц нет общих встреч для переноса в Apple Calendar.")
                .foregroundStyle(TraceTheme.muted)
        } else {
            LazyVStack(alignment: .leading, spacing: TraceSpacing.inline) {
                ForEach(rows) { row in
                    HStack(alignment: .top, spacing: TraceSpacing.inline) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.title).font(.body.weight(.semibold)).lineLimit(2)
                            Text(when(row.start, minutes: row.minutes)).monospacedDigit()
                            Text(row.detail)
                                .font(.callout).foregroundStyle(TraceTheme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if let action = row.actionTitle {
                            Button("Проверить") { preview = row }
                                .traceAction()
                                .accessibilityLabel("Проверить встречу «\(row.title)»")
                                .help(action)
                                .smokeRenderedLabel("apple-preview:" + row.id)
                        }
                    }
                    .tracePanel(padding: TraceSpacing.related)
                }
            }
        }
    }

    @ViewBuilder private func confirmation(_ row: AppleTransfer, source: AppleCalendarSource) -> some View {
        let destination = incoming ? "«\(source.title)» → общие встречи Orbit" : "Orbit → «\(source.title)» в Apple Calendar"
        ScrollView {
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                Label(destination, systemImage: incoming ? "arrow.down.circle" : "arrow.up.circle")
                    .font(.headline).foregroundStyle(controlInk)
                    .accessibilityAddTraits(.isHeader)
                if let previous = row.previous {
                    content(previous.title, start: previous.start, minutes: previous.minutes, heading: "Сейчас")
                }
                content(row.title, start: row.start, minutes: row.minutes,
                        heading: row.previous == nil ? "Новая встреча" : "После обновления")
                Text(row.detail).fixedSize(horizontal: false, vertical: true)
                Text("Заметки и приглашения не переносятся.")
                    .font(.callout).foregroundStyle(TraceTheme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        Divider()
        HStack(spacing: TraceSpacing.inline) {
            Button("Назад") { preview = nil }
                .keyboardShortcut(.cancelAction)
                .traceAction()
                .smokeRenderedLabel("apple-back")
            Spacer(minLength: 0)
            if let action = row.actionTitle {
                Button(action) {
                    guard model.ready, model.selectedID == source.id, rows.contains(row), !model.busy else { return }
                    preview = nil
                    model.apply(row)
                }
                .traceAction(primary: true)
                .disabled(!model.ready || !rows.contains(row))
                .smokeRenderedLabel("apple-apply")
            }
        }
    }

    private func content(_ title: String, start: Date, minutes: Int, heading: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(heading).font(.caption.weight(.medium)).foregroundStyle(TraceTheme.muted)
            Text(title).font(.body.weight(.semibold)).textSelection(.enabled)
            Text(when(start, minutes: minutes)).monospacedDigit()
        }
        .tracePanel(padding: TraceSpacing.related)
    }

    private func when(_ start: Date, minutes: Int) -> String {
        let clock = MeetingTiming.label(start: start, minutes: minutes, zone: calendar.timeZone)
        return date(start, format: "d MMMM yyyy") + " · " + clock
    }

    private func date(_ value: Date, format: String) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = calendar.locale
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = format
        return formatter.string(from: value)
    }
}
