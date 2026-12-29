import Foundation
import Observation

@MainActor @Observable
final class MeetingCalendarAvailabilityRead {
    enum Result {
        case loading
        case available([CalendarMeeting])
        case failed(String)
    }

    private(set) var result: Result = .loading

    func load(isCurrent: () -> Bool, read: () async throws -> [CalendarMeeting]) async {
        guard !Task.isCancelled else { return }
        result = .loading
        guard isCurrent() else { return }
        do {
            let meetings = try await read()
            guard !Task.isCancelled, isCurrent() else { return }
            result = .available(meetings)
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            result = .failed(directoryMessage(error))
        }
    }
}

extension CoreClient {
    func meetingsForAvailability(on day: Date, zone: TimeZone) async throws -> [CalendarMeeting] {
        let month = MeetingMonth(containing: day, zone: zone)
        let start = month.calendar.startOfDay(for: day)
        // A meeting can span seven days, including the preceding calendar month.
        let earliest = start.addingTimeInterval(-TimeInterval(MeetingTiming.durationRange.upperBound * 60))
        let first = month.calendar.startOfDay(for: earliest)
        let rows = try await calendarMeetings(in: month)
        var result = rows.filter { first <= $0.key && $0.key <= start }.flatMap(\.value)
        if first < month.interval.start {
            let earlier = try await calendarMeetings(in: MeetingMonth(containing: first, zone: zone))
            result += earlier.filter { $0.key >= first }.flatMap(\.value)
        }
        return result
    }
}

struct MeetingCalendarAvailability {
    struct Settings: Equatable {
        var startHour = 9
        var endHour = 18
        var duration = 30
        var assumption = 30
    }

    struct Busy: Identifiable {
        let meeting: CalendarMeeting
        let interval: DateInterval
        var id: UUID { meeting.id }
    }

    let work: DateInterval
    let busy: [Busy]
    let conflicts: Set<UUID>
    let overlaps: [DateInterval]
    let slots: [DateInterval]

    init?(day: Date, calendar: Calendar, meetings: [CalendarMeeting], settings: Settings) {
        guard (0..<24).contains(settings.startHour), (1...24).contains(settings.endHour),
              settings.startHour < settings.endHour,
              (1...1440).contains(settings.duration), (1...1440).contains(settings.assumption),
              let bounds = calendar.dateInterval(of: .day, for: day) else { return nil }

        // A missing wall-clock hour advances to the first valid instant. An hour repeated
        // at the end of daylight saving time belongs to the day twice.
        func boundary(_ hour: Int, repeated: Calendar.RepeatedTimePolicy) -> Date? {
            if hour == 0 { return bounds.start }
            if hour == 24 { return bounds.end }
            return calendar.nextDate(after: bounds.start.addingTimeInterval(-1),
                                     matching: DateComponents(hour: hour, minute: 0, second: 0),
                                     matchingPolicy: .nextTime, repeatedTimePolicy: repeated)
        }
        guard let start = boundary(settings.startHour, repeated: .first),
              let end = boundary(settings.endHour, repeated: .last),
              start < end, start >= bounds.start, end <= bounds.end else { return nil }
        work = DateInterval(start: start, end: end)

        let appointments: [Busy] = meetings.compactMap { meeting in
            guard meeting.scheduled, let start = focusDate(meeting.at),
                  let end = MeetingTiming.end(start: start, minutes: meeting.durationMinutes ?? settings.assumption)
            else { return nil }
            guard start < bounds.end, end > bounds.start else { return nil }
            return Busy(meeting: meeting, interval: DateInterval(start: start, end: end))
        }.sorted { $0.interval.start < $1.interval.start }
        busy = appointments

        // A long meeting can cover multiple shorter meetings. Keep the latest end,
        // including after an embedded appointment has already finished.
        var conflicts = Set<UUID>()
        var overlaps: [DateInterval] = []
        var latest: Busy?
        for item in appointments {
            if let previous = latest, item.interval.start < previous.interval.end {
                conflicts.insert(previous.id)
                conflicts.insert(item.id)
                overlaps.append(DateInterval(start: item.interval.start, end: min(previous.interval.end, item.interval.end)))
                if item.interval.end <= previous.interval.end { continue }
            }
            latest = item
        }
        self.conflicts = conflicts
        self.overlaps = overlaps

        let seconds = TimeInterval(settings.duration * 60)
        var slots: [DateInterval] = []
        var index = 0
        var candidate = start
        while candidate.addingTimeInterval(seconds) <= end {
            while index < appointments.count && appointments[index].interval.end <= candidate {
                index += 1
            }
            let slot = DateInterval(start: candidate, duration: seconds)
            if index == appointments.count || slot.end <= appointments[index].interval.start {
                slots.append(slot)
            }
            candidate.addTimeInterval(15 * 60)
        }
        self.slots = slots
    }
}
