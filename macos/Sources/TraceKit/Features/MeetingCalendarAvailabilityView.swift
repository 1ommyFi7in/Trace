import SwiftUI

struct MeetingCalendarAvailabilityView: View {
    let client: CoreClient
    let day: Date
    let calendar: Calendar
    let compact: Bool
    let isCurrent: () -> Bool
    let choose: (Date, Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var settings = MeetingCalendarAvailability.Settings()
    @State private var snapshot = MeetingCalendarAvailabilityRead()
    @State private var retry = 0

    private var zone: TimeZone { calendar.timeZone }

    private struct Request: Equatable {
        let current: Bool
        let retry: Int
    }

    var body: some View {
        let request = Request(current: isCurrent(), retry: retry)
        VStack(alignment: .leading, spacing: compact ? TraceSpacing.inline : TraceSpacing.related) {
            HStack(spacing: TraceSpacing.related) {
                Text("Подобрать время")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Закрыть") { dismiss() }
                    .traceAction()
                    .keyboardShortcut(.cancelAction)
                    .smokeRenderedLabel("calendar-availability-close")
            }
            Text(header + " · Локальное расписание")
                .font(.callout)
                .foregroundStyle(TraceTheme.muted)
            Divider()
            if !request.current {
                ProgressView("Ждём освобождения хранилища…").controlSize(.small)
            } else if case .available(let meetings) = snapshot.result {
                options
                if let plan = MeetingCalendarAvailability(day: day, calendar: calendar,
                                                           meetings: meetings, settings: settings) {
                    results(plan)
                } else {
                    TraceNotice(message: "В этот день выбранные часы недоступны. Измените границы рабочего дня.")
                }
            } else if case .failed(let error) = snapshot.result {
                TraceNotice(message: error).smokeRenderedLabel("calendar-availability-error")
                Button("Повторить") { retry += 1 }
            } else {
                ProgressView("Проверяем встречи…").controlSize(.small)
            }
        }
        .padding(compact ? TraceSpacing.related : TraceSpacing.section)
        .task(id: request) {
            await snapshot.load(isCurrent: isCurrent) {
                try await client.meetingsForAvailability(on: day, zone: zone)
            }
        }
    }

    private var header: String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMMM yyyy"
        return formatter.string(from: day) + " · " + zone.identifier
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack {
                Picker("Рабочий день с", selection: $settings.startHour) {
                    ForEach(0..<settings.endHour, id: \.self) { hour in
                        Text(String(format: "%02d:00", hour)).tag(hour)
                    }
                }
                .smokeRenderedLabel("calendar-work-start")
                Picker("до", selection: $settings.endHour) {
                    ForEach((settings.startHour + 1)...24, id: \.self) { hour in
                        Text(String(format: "%02d:00", hour)).tag(hour)
                    }
                }
                .smokeRenderedLabel("calendar-work-end")
            }
            HStack {
                duration("Новая встреча", minutes: $settings.duration)
                    .smokeRenderedLabel("calendar-duration")
                duration("Без длительности", minutes: $settings.assumption)
                    .smokeRenderedLabel("calendar-assumption")
            }
            Text("Для встреч без длительности используется выбранная оценка.")
                .font(.callout)
                .foregroundStyle(TraceTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .pickerStyle(.menu)
    }

    private func duration(_ title: String, minutes: Binding<Int>) -> some View {
        Picker(title, selection: minutes) {
            ForEach([15, 30, 45, 60, 90, 120, 180], id: \.self) { value in
                Text("\(value) мин").tag(value)
            }
        }
    }

    private func results(_ plan: MeetingCalendarAvailability) -> some View {
        let clock = clockFormat(plan)
        return VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            timeline(plan)
            HStack {
                Text("Свободные интервалы").font(.headline)
                Spacer()
                Text("Шаг 15 мин").foregroundStyle(.secondary)
            }
            .smokeRenderedLabel("calendar-availability-ready")
            if plan.slots.isEmpty {
                Text("Нет свободного времени на \(settings.duration) мин")
                    .foregroundStyle(.secondary)
                    .smokeRenderedLabel("calendar-availability-empty")
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: clock.dateFormat == "HH:mm" ? 112 : 190),
                                                 spacing: 6)], spacing: 6) {
                        ForEach(plan.slots, id: \.start) { slot in
                            Button {
                                if isCurrent() { choose(slot.start, settings.duration) }
                            } label: {
                                Text(clock.string(from: slot.start) + "–" + clock.string(from: slot.end))
                                    .monospacedDigit()
                                    .frame(maxWidth: .infinity)
                            }
                            .traceAction(primary: slot.start == plan.slots.first?.start)
                            .help("Открыть черновик на \(clock.string(from: slot.start))–\(clock.string(from: slot.end))")
                            .smokeRenderedLabel("calendar-slot:" + clock.string(from: slot.start))
                        }
                    }
                }
                .frame(minHeight: 34)
            }
            if !plan.conflicts.isEmpty {
                Divider()
                Label("Пересекаются встречи", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(plan.busy.filter { plan.conflicts.contains($0.id) }) { item in
                            HStack {
                                Text(clock.string(from: item.interval.start) + "–" + clock.string(from: item.interval.end))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Text(TraceMarkdown.summary(item.meeting.title.isEmpty ? "Встреча" : item.meeting.title))
                                    .lineLimit(1)
                            }
                            .help(item.meeting.title)
                            .smokeRenderedLabel("calendar-conflict:" + item.id.uuidString)
                        }
                    }
                }
                .frame(minHeight: 38, maxHeight: compact ? 42 : 64)
            }
        }
    }

    private func clockFormat(_ plan: MeetingCalendarAvailability) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.timeZone = zone
        let changes = zone.secondsFromGMT(for: plan.work.start) != zone.secondsFromGMT(for: plan.work.end)
        formatter.dateFormat = changes ? "HH:mm xxx" : "HH:mm"
        return formatter
    }

    private func timeline(_ plan: MeetingCalendarAvailability) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Canvas { context, size in
                func draw(_ interval: DateInterval, color: Color) {
                    let start = max(plan.work.start, interval.start)
                    let end = min(plan.work.end, interval.end)
                    guard start < end else { return }
                    let scale = size.width / plan.work.duration
                    let rect = CGRect(x: start.timeIntervalSince(plan.work.start) * scale, y: 0,
                                      width: end.timeIntervalSince(start) * scale, height: size.height)
                    context.fill(Path(rect), with: .color(color))
                }
                for item in plan.busy { draw(item.interval, color: .secondary) }
                for overlap in plan.overlaps { draw(overlap, color: .orange) }
            }
            .background(TraceTheme.ocean)
            .clipShape(.capsule)
            .frame(height: 9)
            .accessibilityHidden(true)
            HStack(spacing: TraceSpacing.related) {
                Label("Свободно", systemImage: "circle.fill").foregroundStyle(TraceTheme.ocean)
                Label("Занято", systemImage: "circle.fill").foregroundStyle(.secondary)
                Label("Пересечение", systemImage: "circle.fill").foregroundStyle(.orange)
            }
            .font(.caption)
        }
    }
}
