import SwiftUI

enum CalendarMonthState {
    case loading, unavailable, failed(String), ready([Date: [CalendarMeeting]])

    static func state(on day: Date, in snapshots: [(month: MeetingMonth, state: CalendarMonthState)]) -> Self? {
        snapshots.first { snapshot in
            let interval = snapshot.month.interval
            return interval.start <= day && day < interval.end
        }?.state
    }

    func count(on day: Date) -> Int? {
        guard case .ready(let rows) = self else { return nil }
        return rows[day]?.count ?? 0
    }

    func accessibilityValue(on day: Date, today: Bool) -> String {
        let value: String
        switch self {
        case .loading: value = "Загружаем встречи"
        case .unavailable: value = "Хранилище недоступно"
        case .failed: value = "Ошибка загрузки встреч"
        case .ready(let rows): value = "Встреч — \(rows[day]?.count ?? 0)"
        }
        return today ? value + ", сегодня" : value
    }
}

struct MeetingCalendarView: View {
    @Environment(\.traceControlInk) private var controlInk
    let model: WorkspaceModel
    let openEntry: (EntryDestination) -> Void
    let create: (Date) -> Void
    let createAt: (Date, SharedSearchScope, Int) -> Void

    @Environment(\.timeZone) private var zone
    @State private var period: Period?
    @State private var highlightedMeeting: UUID?
    @State private var loaded: [MonthSnapshot] = []
    @State private var retry = 0
    @State private var export: Export?
    @State private var exportNotice: String?
    @State private var appleCalendar: AppleCalendarModel?
    @State private var availability: Availability?
    @State private var chosenSlot: (day: Availability, date: Date, minutes: Int)?
    @FocusState private var focusedDay: Date?

    private enum Period: String, CaseIterable, Identifiable {
        case day = "День", week = "Неделя", month = "Месяц"
        var id: Self { self }

        var unit: Calendar.Component { self == .month ? .month : .day }
        var stride: Int { self == .week ? 7 : 1 }
    }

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
        let state: CalendarMonthState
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
            let period = self.period ?? (wide ? Period.month : .week)
            let source = self.source
            let months = visibleMonths(fullMonth: period != .week)
            let snapshots = loaded.filter { $0.request.source == source }
            let current = snapshots.first { $0.request.month == month }
            let missing = months.first { candidate in
                !snapshots.contains { $0.request.month == candidate }
            }
            let next = missing.map { Request(source: source, month: $0) }
            ScrollView {
                VStack(alignment: .leading, spacing: TraceSpacing.panel) {
                    TracePageHeader(title: "Календарь", subtitle: subtitle, eyebrow: "Рабочий день") {
                        Button("Apple Calendar", systemImage: "arrow.left.arrow.right") {
                            guard let scope = model.sharedSearchScope else { return }
                            appleCalendar = AppleCalendarModel(workspace: model, scope: scope, month: month)
                        }
                        .traceAction()
                        .disabled(source.scope == nil || model.importBusy || model.transfer.busy)
                        .help("Перенести встречи за выбранный месяц")
                        .smokeRenderedLabel("apple-calendar")
                        Button("Встреча", systemImage: "plus") { create(selected) }
                            .traceAction(primary: true)
                            .disabled(source.scope == nil)
                            .smokeRenderedLabel("calendar-new")
                    }
                    periods(period)
                    navigation(period, current: current, narrow: proxy.size.width < 530)
                    if let exportNotice {
                        Text(exportNotice)
                            .font(.callout)
                            .foregroundStyle(TraceTheme.muted)
                            .smokeRenderedLabel("calendar-export-saved")
                    }
                    if period != .day {
                        grid(days: period == .month ? month.days : week.map(Optional.some),
                             snapshots: snapshots, period: period, wide: wide)
                    }
                    if period == .week {
                        ForEach(snapshots.filter { $0.request.month != month && months.contains($0.request.month) },
                                id: \.request.month.interval.start) { snapshot in
                            if case .failed(let error) = snapshot.state {
                                TraceNotice(message: error)
                                Button("Повторить") { retry += 1 }.traceAction()
                            }
                        }
                    }
                    agenda(current: current, compact: !wide, details: period == .day && wide)
                }
                .padding(wide ? TraceSpacing.page : TraceSpacing.compact)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: source) { _, newSource in
                loaded.removeAll { $0.request.source != newSource }
                availability = nil
                chosenSlot = nil
                highlightedMeeting = nil
                export = nil
                exportNotice = nil
            }
            .onChange(of: selected) { _, _ in
                availability = nil
                chosenSlot = nil
                highlightedMeeting = nil
                export = nil
                exportNotice = nil
            }
            .task(id: next) {
                if let next, next.source.scope != nil { await load(next) }
            }
            .onChange(of: model.lastKnownScope) { old, current in
                if let old, let current, old != current { appleCalendar = nil }
            }
            .onChange(of: month) { _, current in
                if let appleCalendar, appleCalendar.month != current { self.appleCalendar = nil }
            }
            .sheet(item: $appleCalendar) { session in
                AppleCalendarView(model: session)
                    .frame(width: min(660, max(440, proxy.size.width - 24)),
                           height: min(530, max(340, proxy.size.height - 24)), alignment: .topLeading)
            }
            .sheet(item: $availability, onDismiss: openSlot) { day in
                MeetingCalendarAvailabilityView(client: model.client, day: day.day, calendar: day.calendar,
                                                compact: proxy.size.height < 420,
                                                isCurrent: { isCurrent(day) }) { date, minutes in
                    guard isCurrent(day) else { return }
                    chosenSlot = (day, date, minutes)
                    availability = nil
                }
                .frame(width: min(570, max(440, proxy.size.width - 24)),
                       height: min(480, max(340, proxy.size.height - 24)), alignment: .topLeading)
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
        createAt(slot.date, scope, slot.minutes)
    }

    private func load(_ request: Request) async {
        guard !Task.isCancelled, request.source == source else { return }
        let snapshot: MonthSnapshot
        do {
            let rows = try await model.client.calendarMeetings(in: request.month)
            snapshot = MonthSnapshot(request: request, state: .ready(rows))
        } catch {
            snapshot = MonthSnapshot(request: request, state: .failed(directoryMessage(error)))
        }
        guard !Task.isCancelled, request.source == source else { return }
        // Сохраняем другой месяц видимой недели, даже если он загружен раньше остальных.
        let previous = loaded.filter { $0.request.source == request.source && $0.request.month != request.month }
        let weekMonths = visibleMonths(fullMonth: false)
        let retained = previous.first { weekMonths.contains($0.request.month) } ?? previous.last
        loaded = [retained, snapshot].compactMap { $0 }
    }

    private var subtitle: String {
        let offset = zone.secondsFromGMT(for: selected)
        let sign = offset < 0 ? "−" : "+"
        let hours = abs(offset) / 3600
        let minutes = abs(offset) / 60 % 60
        let suffix = minutes == 0 ? "" : String(format: ":%02d", minutes)
        return format(selected, "d MMMM yyyy") + " · " + zone.identifier + " (UTC" + sign + "\(hours)" + suffix + ")"
    }

    private func periods(_ selectedPeriod: Period) -> some View {
        HStack(spacing: TraceSpacing.inline) {
            ForEach(Period.allCases) { mode in
                Button(mode.rawValue) { period = mode }
                    .traceAction(primary: selectedPeriod == mode)
                    .accessibilityAddTraits(selectedPeriod == mode ? .isSelected : [])
                    .smokeRenderedLabel(mode == .month ? "calendar-period" : "calendar-period-" + mode.rawValue)
            }
            Spacer(minLength: 0)
            Text(format(month.interval.start, "LLLL yyyy").capitalized)
                .font(.callout.weight(.medium))
                .foregroundStyle(TraceTheme.muted)
                .smokeRenderedLabel("calendar-month")
        }
    }

    private func navigation(_ period: Period, current: MonthSnapshot?, narrow: Bool) -> some View {
        let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: TraceSpacing.inline))
                            : AnyLayout(HStackLayout(spacing: TraceSpacing.related))
        return layout {
            HStack(spacing: 4) {
                periodButton(-1, period: period, marker: "calendar-prev")
                Button("Сегодня") { select(Date()) }
                    .traceAction()
                    .smokeRenderedLabel("calendar-today")
                periodButton(1, period: period, marker: "calendar-next")
            }
            agendaButtons(current: current)
        }
    }

    private func periodButton(_ offset: Int, period: Period, marker: String) -> some View {
        let name = period == .week ? "неделя" : period == .month ? "месяц" : "день"
        let title = (offset < 0 ? "Предыдущ" : "Следующ") + (period == .week ? "ая " : "ий ") + name
        return Button(title, systemImage: offset < 0 ? "chevron.left" : "chevron.right") {
            if let day = calendar.date(byAdding: period.unit, value: offset * period.stride, to: selected) { select(day) }
        }
        .labelStyle(.iconOnly)
        .traceAction()
        .help(title)
        .smokeRenderedLabel(marker)
    }

    private func grid(days: [Date?], snapshots: [MonthSnapshot], period: Period, wide: Bool) -> some View {
        let months = snapshots.map { (month: $0.request.month, state: $0.state) }
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 7), spacing: 5) {
            ForEach(["Пн", "Вт", "Ср", "Чт", "Пт", "Сб", "Вс"], id: \.self) { day in
                Text(day).font(.caption.weight(.medium)).foregroundStyle(TraceTheme.muted)
                    .frame(maxWidth: .infinity, alignment: wide ? .leading : .center)
                    .padding(wide ? 10 : 3)
                    .background(TraceTheme.soft, in: RoundedRectangle(cornerRadius: TraceRadius.row))
            }
            ForEach(days.indices, id: \.self) { index in
                if let day = days[index] {
                    let state = CalendarMonthState.state(on: day, in: months)
                    dayButton(day, state: state ?? pendingState, wide: wide, period: period)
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

    private var pendingState: CalendarMonthState {
        if case .unavailable = model.connection { return .unavailable }
        return .loading
    }

    private func dayButton(_ day: Date, state: CalendarMonthState, wide: Bool, period: Period) -> some View {
        let active = day == selected
        let today = calendar.isDateInToday(day)
        let shape = RoundedRectangle(cornerRadius: TraceRadius.row, style: .continuous)
        return Button { select(day) } label: {
            VStack(alignment: wide ? .leading : .center, spacing: 4) {
                Text("\(calendar.component(.day, from: day))")
                    .font(.body.weight(active || today ? .semibold : .regular))
                if wide, case .ready(let rows) = state {
                    let items = rows[day] ?? []
                    let limit = period == .month ? 1 : 5
                    ForEach(items.prefix(limit)) { item in
                        Text(meetingSummary(item)).font(.caption).lineLimit(period == .month ? 1 : 2)
                    }
                    if items.count > limit {
                        Text("+\(items.count - limit)").font(.caption.weight(.medium))
                    }
                } else if let count = state.count(on: day), count > 0 {
                    Text("\(count)").font(.caption.monospacedDigit())
                }
            }
            .foregroundStyle(today || active ? controlInk : Color.primary)
            .padding(wide ? 10 : 3)
            .frame(maxWidth: .infinity, minHeight: wide ? (period == .week ? 166 : 68) : 36,
                   alignment: wide ? .topLeading : .center)
            .background(TraceTheme.paper, in: shape)
            .traceSelection(selected: active)
            .overlay(shape.strokeBorder(today && !active ? controlInk : TraceTheme.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: controlInk))
        .focused($focusedDay, equals: day)
        .accessibilityLabel(format(day, "d MMMM yyyy"))
        .accessibilityValue(state.accessibilityValue(on: day, today: today))
        .accessibilityAddTraits(active ? .isSelected : [])
        .smokeRenderedLabel("calendar-day:" + format(day, "yyyy-MM-dd"))
    }

    private func meetingSummary(_ item: CalendarMeeting) -> String {
        let time = focusDate(item.at).map { format($0, "HH:mm") } ?? ""
        return time + " · " + (item.title.isEmpty ? "Встреча" : item.title)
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

    private func agenda(current: MonthSnapshot?, compact: Bool, details: Bool) -> some View {
        HStack(alignment: .top, spacing: TraceSpacing.section) {
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                HStack(alignment: .firstTextBaseline, spacing: TraceSpacing.inline) {
                    Text(format(selected, "d MMMM"))
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(calendar.isDateInToday(selected) ? "Сегодня · " + format(selected, "EEEE")
                                                         : format(selected, "EEEE").capitalized)
                        .font(.callout)
                        .foregroundStyle(TraceTheme.muted)
                }
                .accessibilityElement(children: .combine)
                if case .unavailable(let message) = model.connection {
                    WorkspaceConnectionRecovery(model: model, message: message, dataID: "calendar-open-data")
                } else if source.scope == nil {
                    ProgressView("Открываем хранилище…").controlSize(.small)
                } else if case .failed(let error) = current?.state {
                    TraceNotice(message: error)
                    Button("Повторить") { retry += 1 }.traceAction()
                } else if case .ready(let rows) = current?.state {
                    if let items = rows[selected], !items.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(items) { item in
                                meetingRow(item, compact: compact, details: details)
                                if item.id != items.last?.id { Divider() }
                            }
                        }
                    } else {
                        Text("Встреч на этот день нет").foregroundStyle(TraceTheme.muted)
                    }
                } else {
                    ProgressView("Загружаем встречи…").controlSize(.small)
                }
            }
            .tracePanel()
            if details, case .ready(let rows) = current?.state, let items = rows[selected],
               let item = items.first(where: { $0.id == highlightedMeeting }) ?? items.first {
                meetingDetail(item)
            }
        }
    }

    private func meetingDetail(_ item: CalendarMeeting) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Text(TraceMarkdown.summary(item.title.isEmpty ? "Встреча" : item.title))
                .font(.headline).lineLimit(4)
            if focusDate(item.at) != nil {
                Label(item.timeLabel(zone: zone), systemImage: "clock")
                    .font(.callout.weight(.semibold)).foregroundStyle(controlInk)
            }
            if let type = item.typeTitle {
                Text(type).font(.callout).foregroundStyle(TraceTheme.muted)
            }
            if let project = item.projectTitle {
                Label(project, systemImage: "folder").lineLimit(2)
            }
            if !item.scheduled {
                Text("По времени создания").foregroundStyle(TraceTheme.muted)
            }
            Button("Открыть запись") { openEntry(EntryDestination(sharedID: item.id, completed: item.completed)) }
                .traceAction()
        }
        .frame(width: 220, alignment: .leading)
        .padding(TraceSpacing.panel)
        .background(TraceTheme.soft, in: RoundedRectangle(cornerRadius: TraceRadius.panel))
    }

    private func agendaButtons(current: MonthSnapshot?) -> some View {
        HStack(spacing: TraceSpacing.inline) {
            Button("Подобрать время", systemImage: "clock") {
                guard source.scope != nil else { return }
                availability = Availability(source: source, day: selected, calendar: calendar)
            }
            .traceAction()
            .disabled(source.scope == nil || model.importBusy || model.transfer.busy)
            .smokeRenderedLabel("calendar-find-time")
            Button("Экспорт .ics", systemImage: "square.and.arrow.down") {
                guard let current, current.request.source == source, current.request.month == month,
                      case .ready(let rows) = current.state else { return }
                exportNotice = nil
                export = Export(request: current.request, selected: selected,
                                day: MeetingCalendarExport(rows: rows, month: month, day: selected),
                                month: MeetingCalendarExport(rows: rows, month: month))
            }
            .traceAction()
            .help("Экспорт встреч за день или месяц в iCalendar")
            .disabled(current?.state.count(on: selected) == nil || model.importBusy || model.transfer.busy)
            .smokeRenderedLabel("calendar-export")
        }
    }

    private func meetingRow(_ item: CalendarMeeting, compact: Bool, details: Bool) -> some View {
        let color = item.completed ? TraceTheme.ocean : (item.scheduled ? controlInk : TraceTheme.muted)
        return Button {
            if details { highlightedMeeting = item.id }
            else { openEntry(EntryDestination(sharedID: item.id, completed: item.completed)) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: TraceSpacing.related) {
                Text(focusDate(item.at).map { format($0, "HH:mm") } ?? "")
                    .font(.body.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(controlInk)
                    .frame(width: 44, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Text(TraceMarkdown.summary(item.title.isEmpty ? "Встреча" : item.title))
                        .font(.body.weight(.medium))
                        .lineLimit(2)
                    let metadata = [item.scheduled && item.durationMinutes != nil ? item.timeLabel(zone: zone) : nil,
                                    item.typeTitle, item.projectTitle].compactMap { $0 }
                    if !metadata.isEmpty {
                        Text(metadata.joined(separator: " · ")).lineLimit(2)
                            .font(.callout).foregroundStyle(.secondary)
                            .smokeRenderedLabel("calendar-metadata:" + item.id.uuidString)
                    }
                    if !item.scheduled {
                        Text("По времени создания").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TraceTheme.muted)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, compact ? 7 : 10)
            .padding(.horizontal, TraceSpacing.inline)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: TraceRadius.badge))
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: controlInk))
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
