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
        let previous = start.addingTimeInterval(-1)
        let previousDay = month.calendar.startOfDay(for: previous)
        let rows = try await calendarMeetings(in: month)
        // A late meeting can extend into this day, including across a month boundary.
        let earlier = previous >= month.interval.start
            ? rows
            : try await calendarMeetings(in: MeetingMonth(containing: previous, zone: zone))
        return (earlier[previousDay] ?? []) + (rows[start] ?? [])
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

        let assumedSeconds = TimeInterval(settings.assumption * 60)
        let appointments: [Busy] = meetings.compactMap { meeting in
            guard meeting.scheduled, let start = focusDate(meeting.at) else { return nil }
            let end = start.addingTimeInterval(assumedSeconds)
            guard start < bounds.end, end > bounds.start else { return nil }
            return Busy(meeting: meeting, interval: DateInterval(start: start, end: end))
        }.sorted { $0.interval.start < $1.interval.start }
        busy = appointments

        // All meetings have the same assumed duration. Their ends are therefore
        // sorted too, so checking consecutive pairs finds every affected meeting.
        var conflicts = Set<UUID>()
        var overlaps: [DateInterval] = []
        for (left, right) in zip(appointments, appointments.dropFirst()) {
            guard right.interval.start < left.interval.end else { continue }
            conflicts.insert(left.id)
            conflicts.insert(right.id)
            overlaps.append(DateInterval(start: right.interval.start, end: left.interval.end))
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
