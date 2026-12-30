#if !TRACE_RELEASE_SMOKE
import CryptoKit
import EventKit
import Foundation

// EventKit objects never leave this actor. The store is created on explicit connection only.
actor SystemAppleCalendarStore: AppleCalendarStore {
    // Keep only local revision metadata for the selection, never EventKit objects or notes.
    private struct Version: Equatable {
        let identifier: String
        let modified: Date?
        let end: Date?

        init(_ event: EKEvent) {
            identifier = event.calendarItemIdentifier
            modified = event.lastModifiedDate
            end = event.endDate
        }
    }

    private lazy var store = EKEventStore()
    private var calendarIDs = Set<String>()
    private var versions: [String: Version] = [:]
    private var connecting = false

    func connect() async throws -> [AppleCalendarSource] {
        guard !connecting else { throw AppleCalendarError.unavailable }
        connecting = true
        defer { connecting = false }
        calendarIDs.removeAll()
        versions.removeAll()
        try Task.checkCancellation()
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .notDetermined || status == .writeOnly {
            let granted: Bool
            do { granted = try await store.requestFullAccessToEvents() }
            catch {
                try requireAccess()
                throw AppleCalendarError.unavailable
            }
            guard granted else {
                try requireAccess()
                throw AppleCalendarError.denied
            }
        }
        try Task.checkCancellation()
        try requireAccess()
        let calendars = store.calendars(for: .event)
        let labels = calendars.map { [$0.title, $0.source?.title].compactMap { $0 }.joined(separator: " · ") }
        let counts = Dictionary(grouping: labels, by: { $0.lowercased() })
        let sources = zip(calendars, labels).map { calendar, label in
            let id = calendar.calendarIdentifier
            let unique = counts[label.lowercased()]?.count == 1 ? label : label + " · " + id.suffix(6)
            return AppleCalendarSource(id: id, title: unique, writable: calendar.allowsContentModifications)
        }
        calendarIDs = Set(sources.map(\.id))
        return sources.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private func requireAccess() throws {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return
        case .restricted: throw AppleCalendarError.restricted
        case .notDetermined, .denied, .writeOnly: throw AppleCalendarError.denied
        @unknown default: throw AppleCalendarError.unavailable
        }
    }

    private func selectedCalendar(_ id: String) throws -> EKCalendar {
        try Task.checkCancellation()
        try requireAccess()
        guard calendarIDs.contains(id), let calendar = store.calendar(withIdentifier: id),
              calendar.allowedEntityTypes.contains(.event) else { throw AppleCalendarError.unavailable }
        return calendar
    }

    private func fetch(_ calendar: EKCalendar, from start: Date, until end: Date) -> [EKEvent] {
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: [calendar])
        return store.events(matching: predicate).filter {
            $0.calendar?.calendarIdentifier == calendar.calendarIdentifier
        }
    }

    func events(calendarID: String, during interval: DateInterval) throws -> [AppleAppointment] {
        guard interval.duration > 0, interval.duration <= 32 * 86400 else { throw AppleCalendarError.invalid }
        let calendar = try selectedCalendar(calendarID)
        var items: [AppleAppointment] = []
        var observed: [String: Version] = [:]
        for event in fetch(calendar, from: interval.start, until: interval.end) {
            try Task.checkCancellation()
            guard let start = event.startDate, start >= interval.start, start < interval.end,
                  let item = appointment(event, calendar: calendar) else { continue }
            guard observed.updateValue(Version(event), forKey: item.id) == nil else { throw AppleCalendarError.duplicate }
            items.append(item)
        }
        try requireAccess()
        versions = observed
        return items.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
    }

    private func key(_ event: EKEvent, calendarID: String) -> String {
        let external = event.calendarItemExternalIdentifier ?? ""
        let itemID = external.isEmpty ? event.calendarItemIdentifier : external
        // occurrenceDate retains the original slot of a moved exception. A one-off
        // appointment must keep its key when its start changes, even across months.
        let recurring = event.hasRecurrenceRules || event.isDetached
        let date = recurring ? (event.occurrenceDate ?? event.startDate) : nil
        let slot = date.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? ""
        let identity = "\(calendarID.utf8.count):\(calendarID)\(itemID.utf8.count):\(itemID)\(slot)"
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func firstLine(_ value: String?) -> String {
        value?.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    private func appointment(_ event: EKEvent, calendar: EKCalendar) -> AppleAppointment? {
        guard !event.isAllDay, event.status != .canceled, let start = event.startDate, let end = event.endDate,
              start.timeIntervalSinceReferenceDate.isFinite, end > start else { return nil }
        let duration = (end.timeIntervalSince(start) / 60).rounded()
        guard (1...10080).contains(duration) else { return nil }
        let title = firstLine(event.title)
        guard !title.isEmpty else { return nil }
        var participants = event.attendees ?? []
        if let organizer = event.organizer { participants.append(organizer) }
        var names = Set<String>()
        for person in participants {
            if person.isCurrentUser && person.participantStatus == .declined { return nil }
            guard !person.isCurrentUser, person.participantStatus != .declined,
                  person.participantType == .person || person.participantType == .unknown else { continue }
            let name = firstLine(person.name)
            if !name.isEmpty, !name.contains("@"), !name.contains(":") { names.insert(name) }
        }
        let editable = event.title == title && calendar.allowsContentModifications && !event.isDetached && !event.hasRecurrenceRules &&
            !event.hasAttendees && event.organizer?.isCurrentUser != false
        return AppleAppointment(id: key(event, calendarID: calendar.calendarIdentifier), title: title,
                                start: start, minutes: Int(duration), attendees: names.sorted(), editable: editable)
    }

    func save(_ content: AppleCalendarContent, calendarID: String,
              replacing expected: AppleAppointment?) throws -> AppleAppointment {
        let title = firstLine(content.title)
        guard !title.isEmpty, !title.utf8.contains(0), (1...10080).contains(content.minutes),
              content.start.timeIntervalSinceReferenceDate.isFinite else { throw AppleCalendarError.invalid }
        let calendar = try selectedCalendar(calendarID)
        guard calendar.allowsContentModifications else { throw AppleCalendarError.readOnly }
        let event: EKEvent
        if let expected {
            guard expected.editable else { throw AppleCalendarError.readOnly }
            guard expected.start.timeIntervalSinceReferenceDate.isFinite,
                  versions[expected.id] != nil else { throw AppleCalendarError.changed }
            let originals = fetch(calendar, from: expected.start, until: expected.start.addingTimeInterval(1))
                .filter { key($0, calendarID: calendarID) == expected.id }
            guard originals.count <= 1 else { throw AppleCalendarError.duplicate }
            guard let original = originals.first else { throw AppleCalendarError.changed }
            event = original
        } else {
            event = EKEvent(eventStore: store)
            event.calendar = calendar
        }

        // Re-read the destination even for an update. A different duration does
        // not make an otherwise identical appointment a separate meeting.
        for other in fetch(calendar, from: content.start, until: content.start.addingTimeInterval(1)) {
            guard let item = appointment(other, calendar: calendar) else { continue }
            if let expected, item.id == expected.id,
               other.calendarItemIdentifier == event.calendarItemIdentifier,
               item.start == expected.start { continue }
            if item.id == expected?.id || (item.start == content.start &&
                item.title.localizedCaseInsensitiveCompare(title) == .orderedSame) {
                throw AppleCalendarError.duplicate
            }
        }
        try Task.checkCancellation()
        try requireAccess()
        if let expected {
            guard event.refresh(), event.calendar?.calendarIdentifier == calendarID,
                  versions[expected.id] == Version(event),
                  appointment(event, calendar: calendar) == expected else { throw AppleCalendarError.changed }
        }
        event.title = title
        event.startDate = content.start
        event.endDate = content.start.addingTimeInterval(TimeInterval(content.minutes * 60))
        do {
            try store.save(event, span: .thisEvent, commit: true)
        } catch {
            store.reset()
            try requireAccess()
            throw AppleCalendarError.unavailable
        }
        guard let saved = appointment(event, calendar: calendar) else { throw AppleCalendarError.unavailable }
        if let expected { versions[expected.id] = nil }
        versions[saved.id] = Version(event)
        return saved
    }
}
#endif
