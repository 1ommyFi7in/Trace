import SwiftUI

struct MeetingCalendarView: View {
    let model: WorkspaceModel
    let openEntry: (EntryDestination) -> Void
    let create: (Date) -> Void
    let createAt: (Date, SharedSearchScope) -> Void

    @Environment(\.timeZone) private var zone
    @State private var expanded = false
    @State private var loaded: [MonthSnapshot] = []
    @State private var retry = 0
    @State private var export: Export?
    @State private var exportNotice: String?
    @State private var availability: Availability?
    @State private var chosenSlot: (day: Availability, date: Date)?
    @FocusState private var focusedDay: Date?

    private struct Source: Equatable {
        let scope: SharedSearchScope?
        let entryChange: Int
        let retry: Int
        let zone: TimeZone
    }

    private struct Request: Equatable {
        let source: Source
        let month: MeetingMonth
    }

    private struct MonthSnapshot {
        let request: Request
        let rows: [Date: [CalendarMeeting]]
        let error: String?
    }

    private struct Export: Identifiable {
        let id = UUID()
        let request: Request
        let selected: Date
        let day: MeetingCalendarExport
        let month: MeetingCalendarExport
    }

    private struct Availability: Identifiable {
        let id = UUID()
        let source: Source
        let day: Date
        let calendar: Calendar
    }

    private var source: Source {
        Source(scope: model.sharedSearchScope, entryChange: model.entryChange, retry: retry, zone: zone)
    }

    private var month: MeetingMonth { MeetingMonth(containing: model.meetingCalendarDate, zone: zone) }
    private var calendar: Calendar { month.calendar }
    private var selected: Date { calendar.startOfDay(for: model.meetingCalendarDate) }
    private var week: [Date] {
        guard let start = calendar.dateInterval(of: .weekOfYear, for: selected)?.start else { return [selected] }
        return (0..<7).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: start).map { calendar.startOfDay(for: $0) }
        }
    }

    private func visibleMonths(fullMonth: Bool) -> [MeetingMonth] {
        var months = [month]
        let interval = month.interval
        if !fullMonth, let adjacent = week.first(where: { $0 < interval.start || $0 >= interval.end }) {
            months.append(MeetingMonth(containing: adjacent, zone: zone))
        }
        return months
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 700
            let fullMonth = wide || expanded
            let source = self.source
            let months = visibleMonths(fullMonth: fullMonth)
            let snapshots = loaded.filter { $0.request.source == source }
            let current = snapshots.first { $0.request.month == month }
            let missing = months.first { candidate in
                !snapshots.contains { $0.request.month == candidate }
            }
            let next = missing.map { Request(source: source, month: $0) }
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: TraceSpacing.section))
                              : AnyLayout(VStackLayout(alignment: .leading, spacing: TraceSpacing.related))
            ScrollView {
                layout {
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        navigation(wide: wide, fullMonth: fullMonth)
                        grid(days: fullMonth ? month.days : week.map(Optional.some), snapshots: snapshots)
                    }
                    .frame(maxHeight: wide ? .infinity : nil, alignment: .topLeading)
                    .tracePanel()
                    .frame(maxWidth: wide ? 340 : .infinity)
                    agenda(current: current, compact: !wide)
                        .frame(maxHeight: wide ? .infinity : nil, alignment: .topLeading)
                        .tracePanel()
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: TraceSpacing.readingWidth, alignment: .top)
                .padding(wide ? TraceSpacing.page : TraceSpacing.compact)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: source) { _, newSource in
                loaded.removeAll { $0.request.source != newSource }
                availability = nil
                chosenSlot = nil
                export = nil
                exportNotice = nil
            }
            .onChange(of: selected) { _, _ in
                availability = nil
                chosenSlot = nil
                export = nil
                exportNotice = nil
            }
            .task(id: next) {
                if let next, next.source.scope != nil { await load(next) }
            }
            .sheet(item: $availability, onDismiss: openSlot) { day in
                MeetingCalendarAvailabilityView(client: model.client, day: day.day, calendar: day.calendar,
                                                compact: proxy.size.height < 420,
                                                isCurrent: { isCurrent(day) }) { date in
                    guard isCurrent(day) else { return }
                    chosenSlot = (day, date)
                    availability = nil
                }
                .frame(width: 480, height: min(460, max(340, proxy.size.height - 24)), alignment: .topLeading)
            }
        }
        .traceSectionBackground()
        .sheet(item: $export) { preview in
            MeetingCalendarExportView(day: preview.day, month: preview.month,
                                      date: format(preview.selected, "d MMMM yyyy"),
                                      monthName: format(preview.selected, "LLLL yyyy").capitalized,
                                      dayFile: format(preview.selected, "yyyy-MM-dd"),
                                      monthFile: format(preview.selected, "yyyy-MM"),
                                      isCurrent: {
                                          preview.request.source == source && preview.selected == selected &&
                                              !model.importBusy && !model.transfer.busy
                                      },
                                      saved: { exportNotice = $0 })
        }
    }

    private func isCurrent(_ day: Availability) -> Bool {
        day.source == source && day.day == selected && model.section == .calendar &&
            !model.importBusy && !model.transfer.busy
    }

    private func openSlot() {
        guard let slot = chosenSlot else { return }
        chosenSlot = nil
        guard isCurrent(slot.day), let scope = slot.day.source.scope else { return }
        createAt(slot.date, scope)
    }

    private func load(_ request: Request) async {
        guard !Task.isCancelled, request.source == source else { return }
        let snapshot: MonthSnapshot
        do {
            let rows = try await model.client.calendarMeetings(in: request.month)
            snapshot = MonthSnapshot(request: request, rows: rows, error: nil)
        } catch {
            snapshot = MonthSnapshot(request: request, rows: [:], error: directoryMessage(error))
        }
        guard !Task.isCancelled, request.source == source else { return }
        // Сохраняем другой месяц видимой недели, даже если он загружен раньше остальных.
        let previous = loaded.filter { $0.request.source == request.source && $0.request.month != request.month }
        let weekMonths = visibleMonths(fullMonth: false)
        let retained = previous.first { weekMonths.contains($0.request.month) } ?? previous.last
        loaded = [retained, snapshot].compactMap { $0 }
    }

    private func navigation(wide: Bool, fullMonth: Bool) -> some View {
        HStack(spacing: 6) {
            Text(format(month.interval.start, "LLLL yyyy").capitalized)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .smokeRenderedLabel("calendar-month")
                .layoutPriority(1)
            Spacer(minLength: 0)
            if !wide {
                Button(expanded ? "Неделя" : "Месяц") { expanded.toggle() }
                    .traceAction()
                    .help(expanded ? "Показать выбранную неделю" : "Показать весь месяц")
                    .smokeRenderedLabel("calendar-period")
            }
            Button("Сегодня") { select(Date()) }
                .traceAction()
                .smokeRenderedLabel("calendar-today")
            periodButton(-1, fullMonth: fullMonth, marker: "calendar-prev")
            periodButton(1, fullMonth: fullMonth, marker: "calendar-next")
        }
    }

    private func periodButton(_ offset: Int, fullMonth: Bool, marker: String) -> some View {
        let title = fullMonth
            ? (offset < 0 ? "Предыдущий месяц" : "Следующий месяц")
            : (offset < 0 ? "Предыдущая неделя" : "Следующая неделя")
        return Button(title, systemImage: offset < 0 ? "chevron.left" : "chevron.right") {
            let component: Calendar.Component = fullMonth ? .month : .day
            let step = fullMonth ? offset : offset * 7
            if let day = calendar.date(byAdding: component, value: step, to: selected) { select(day) }
        }
        .labelStyle(.iconOnly)
        .traceAction()
        .help(title)
        .smokeRenderedLabel(marker)
    }

    private func grid(days: [Date?], snapshots: [MonthSnapshot]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 7), spacing: 3) {
            ForEach(["Пн", "Вт", "Ср", "Чт", "Пт", "Сб", "Вс"], id: \.self) { day in
                Text(day).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            ForEach(days.indices, id: \.self) { index in
                if let day = days[index] {
                    let count = snapshots.compactMap { $0.rows[day]?.count }.first ?? 0
                    dayButton(day, count: count)
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            }
        }
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-7) }
        .onKeyPress(.downArrow) { move(7) }
    }

    private func dayButton(_ day: Date, count: Int) -> some View {
        let active = day == selected
        let today = calendar.isDateInToday(day)
        let shape = RoundedRectangle(cornerRadius: TraceRadius.row, style: .continuous)
        return Button {
            select(day)
            expanded = false
        } label: {
            VStack(spacing: 2) {
                Text("\(calendar.component(.day, from: day))")
                    .font(.body.weight(active || today ? .semibold : .regular))
                HStack(spacing: 2) {
                    ForEach(0..<min(3, count), id: \.self) { _ in
                        Circle().frame(width: 4, height: 4)
                    }
                }
                .frame(height: 4)
            }
            .foregroundStyle(today ? TraceTheme.accent : .primary)
            .frame(maxWidth: .infinity, minHeight: 36)
            .traceSelection(selected: active)
            .overlay(shape.strokeBorder(today && !active ? TraceTheme.accent : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: TraceTheme.accent))
        .focused($focusedDay, equals: day)
        .accessibilityLabel(format(day, "d MMMM yyyy"))
        .accessibilityValue("Встреч — \(count)" + (today ? ", сегодня" : ""))
        .accessibilityAddTraits(active ? .isSelected : [])
        .smokeRenderedLabel("calendar-day:" + format(day, "yyyy-MM-dd"))
    }

    private func select(_ day: Date) {
        model.meetingCalendarDate = calendar.startOfDay(for: day)
    }

    private func move(_ offset: Int) -> KeyPress.Result {
        guard let focusedDay, let next = calendar.date(byAdding: .day, value: offset, to: focusedDay) else {
            return .ignored
        }
        select(next)
        self.focusedDay = selected
        return .handled
    }

    private func agenda(current: MonthSnapshot?, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack(spacing: TraceSpacing.inline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(format(selected, "d MMMM"))
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(calendar.isDateInToday(selected) ? "Сегодня · " + format(selected, "EEEE")
                                                         : format(selected, "EEEE").capitalized)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Button("Экспорт встреч в iCalendar", systemImage: "square.and.arrow.down") {
                    guard let current, current.request.source == source, current.request.month == month else { return }
                    exportNotice = nil
                    export = Export(request: current.request, selected: selected,
                                    day: MeetingCalendarExport(rows: current.rows, month: month, day: selected),
                                    month: MeetingCalendarExport(rows: current.rows, month: month))
                }
                .labelStyle(.iconOnly)
                .traceAction()
                .help("Экспорт встреч за день или месяц в iCalendar")
                .disabled(current == nil || current?.error != nil || model.importBusy || model.transfer.busy)
                .smokeRenderedLabel("calendar-export")
                Button("Новая встреча", systemImage: "plus") { create(selected) }
                    .traceAction(primary: true)
                    .disabled(source.scope == nil)
                    .smokeRenderedLabel("calendar-new")
            }
            Button("Подобрать время", systemImage: "clock") {
                guard source.scope != nil else { return }
                availability = Availability(source: source, day: selected, calendar: calendar)
            }
            .traceAction()
            .disabled(source.scope == nil || model.importBusy || model.transfer.busy)
            .smokeRenderedLabel("calendar-find-time")
            if let exportNotice {
                Text(exportNotice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .smokeRenderedLabel("calendar-export-saved")
            }
            if case .unavailable(let message) = model.connection {
                WorkspaceConnectionRecovery(model: model, message: message, dataID: "calendar-open-data")
            } else if source.scope == nil {
                ProgressView("Открываем хранилище…").controlSize(.small)
            } else if current == nil {
                ProgressView("Загружаем встречи…").controlSize(.small)
            } else if let error = current?.error {
                TraceNotice(message: error)
                Button("Повторить") { retry += 1 }
            } else if let items = current?.rows[selected] {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        meetingRow(item, compact: compact)
                        if item.id != items.last?.id { Divider() }
                    }
                }
            } else {
                Text("Встреч на этот день нет").foregroundStyle(.secondary)
            }
        }
    }

    private func meetingRow(_ item: CalendarMeeting, compact: Bool) -> some View {
        Button {
            openEntry(EntryDestination(sharedID: item.id, completed: item.completed))
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: TraceSpacing.related) {
                Text(focusDate(item.at).map { format($0, "HH:mm") } ?? "")
                    .font(.body.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(TraceTheme.accent)
                    .frame(width: 44, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Text(TraceMarkdown.summary(item.title.isEmpty ? "Встреча" : item.title))
                        .font(.body.weight(.medium))
                        .lineLimit(2)
                    if let project = item.projectTitle {
                        Label(project, systemImage: "folder").lineLimit(1)
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if !item.scheduled {
                        Text("По времени создания").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, compact ? 7 : 10)
            .padding(.trailing, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: TraceTheme.accent))
        .accessibilityElement(children: .combine)
        .smokeRenderedLabel("calendar-entry:" + item.id.uuidString)
    }

    private func format(_ date: Date, _ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = zone
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
