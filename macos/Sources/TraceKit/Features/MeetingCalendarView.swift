import SwiftUI

struct MeetingCalendarView: View {
    let model: WorkspaceModel
    let openEntry: (EntryDestination) -> Void
    let create: (Date) -> Void

    @Environment(\.timeZone) private var zone
    @State private var loaded: Request?
    @State private var rows: [Date: [CalendarMeeting]] = [:]
    @State private var error: String?
    @State private var retry = 0
    @FocusState private var focusedDay: Date?

    private struct Request: Equatable {
        let scope: SharedSearchScope?
        let month: MeetingMonth
        let retry: Int
    }

    private var month: MeetingMonth { MeetingMonth(containing: model.meetingCalendarDate, zone: zone) }
    private var calendar: Calendar { month.calendar }
    private var selected: Date { calendar.startOfDay(for: model.meetingCalendarDate) }
    private var request: Request { Request(scope: model.sharedSearchScope, month: month, retry: retry) }
    private var meetings: [Date: [CalendarMeeting]] { loaded == request ? rows : [:] }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                let wide = proxy.size.width >= 620
                let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: TraceSpacing.section))
                                  : AnyLayout(VStackLayout(alignment: .leading, spacing: TraceSpacing.related))
                layout {
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        navigation
                        grid
                    }
                    .tracePanel()
                    .frame(maxWidth: wide ? 370 : .infinity)
                    agenda
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: TraceSpacing.readingWidth, alignment: .top)
                .padding(wide ? TraceSpacing.section : TraceSpacing.related)
                .frame(maxWidth: .infinity)
            }
        }
        .traceSectionBackground(.pink)
        .task(id: request) { [request] in
            loaded = nil
            rows = [:]
            error = nil
            guard request.scope != nil else { return }
            do {
                let meetings = try await model.client.calendarMeetings(in: request.month)
                guard !Task.isCancelled, request == self.request else { return }
                rows = meetings
            } catch {
                guard !Task.isCancelled, request == self.request else { return }
                self.error = directoryMessage(error)
            }
            loaded = request
        }
    }

    private var navigation: some View {
        HStack(spacing: TraceSpacing.inline) {
            Text(format(month.interval.start, "LLLL yyyy").capitalized)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .smokeRenderedLabel("calendar-month")
            Spacer(minLength: 0)
            Button("Сегодня") { select(Date()) }
                .traceAction()
                .smokeRenderedLabel("calendar-today")
            monthButton(-1, title: "Предыдущий месяц", marker: "calendar-prev")
            monthButton(1, title: "Следующий месяц", marker: "calendar-next")
        }
    }

    private func monthButton(_ offset: Int, title: String, marker: String) -> some View {
        Button(title, systemImage: offset < 0 ? "chevron.left" : "chevron.right") {
            if let day = calendar.date(byAdding: .month, value: offset, to: selected) { select(day) }
        }
        .labelStyle(.iconOnly)
        .traceAction()
        .help(title)
        .smokeRenderedLabel(marker)
    }

    private var grid: some View {
        let days = month.days
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 7), spacing: 3) {
            ForEach(["Пн", "Вт", "Ср", "Чт", "Пт", "Сб", "Вс"], id: \.self) { day in
                Text(day).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            ForEach(days.indices, id: \.self) { index in
                if let day = days[index] { dayButton(day) }
                else { Color.clear.accessibilityHidden(true) }
            }
        }
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-7) }
        .onKeyPress(.downArrow) { move(7) }
    }

    private func dayButton(_ day: Date) -> some View {
        let active = day == selected
        let today = calendar.isDateInToday(day)
        let count = meetings[day]?.count ?? 0
        let shape = RoundedRectangle(cornerRadius: 9)
        return Button { select(day) } label: {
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
            .foregroundStyle(active ? Color.white : today ? TraceTheme.accent : .primary)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(shape.fill(active ? TraceTheme.accent : Color.clear))
            .overlay(shape.strokeBorder(today && !active ? TraceTheme.accent : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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

    private var agenda: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            HStack {
                Text(format(selected, "d MMMM"))
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button("Новая встреча", systemImage: "plus") { create(selected) }
                    .traceAction(primary: true)
                    .disabled(request.scope == nil)
                    .smokeRenderedLabel("calendar-new")
            }
            if case .unavailable(let message) = model.connection {
                WorkspaceConnectionRecovery(model: model, message: message, dataID: "calendar-open-data")
            } else if request.scope == nil {
                ProgressView("Открываем хранилище…").controlSize(.small)
            } else if loaded != request {
                ProgressView("Загружаем встречи…").controlSize(.small)
            } else if let error {
                TraceNotice(message: error)
                Button("Повторить") { retry += 1 }
            } else if let items = meetings[selected] {
                ForEach(items) { item in
                    Button {
                        openEntry(EntryDestination(sharedID: item.id, completed: item.completed))
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: TraceSpacing.related) {
                            Text(focusDate(item.at).map { format($0, "HH:mm") } ?? "")
                                .monospacedDigit().fontWeight(.medium)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(TraceMarkdown.summary(item.title.isEmpty ? "Встреча" : item.title))
                                    .lineLimit(2)
                                if let project = item.projectTitle {
                                    Label(project, systemImage: "folder").lineLimit(1)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if !item.scheduled {
                                    Text("По времени создания").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .smokeRenderedLabel("calendar-entry:" + item.id.uuidString)
                    Divider()
                }
            } else {
                Text("Встреч на этот день нет").foregroundStyle(.secondary)
            }
        }
        .tracePanel()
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
