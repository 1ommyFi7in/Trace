#if TRACE_RELEASE_SMOKE
import Foundation

// Signed test builds cannot reach EventKit. The first request exercises the denial path.
public actor SyntheticAppleCalendar: AppleCalendarStore {
    public static let shared = SyntheticAppleCalendar()
    private var requested = false
    private var original: AppleAppointment?
    private var saved: AppleAppointment?
    public private(set) var writes = 0

    func connect() throws -> [AppleCalendarSource] {
        guard requested else {
            requested = true
            throw AppleCalendarError.denied
        }
        return [.init(id: "test", title: "Стенд · На Mac", writable: true)]
    }

    func events(calendarID: String, during interval: DateInterval) throws -> [AppleAppointment] {
        guard requested, calendarID == "test", interval.duration <= 32 * 86400 else { throw AppleCalendarError.invalid }
        if original == nil {
            original = .init(id: "demo", title: "Проверка прототипа", start: interval.start.addingTimeInterval(18 * 86400 + 36000),
                             minutes: 45, attendees: ["Автор макета", "Нет карточки"], editable: false)
        }
        return [original, saved].compactMap { $0 }
    }

    public func move() {
        guard let old = original else { return }
        original = .init(id: old.id, title: "Сверка прототипа", start: old.start.addingTimeInterval(3600),
                         minutes: old.minutes + 5, attendees: old.attendees, editable: false)
    }

    func save(_ content: AppleCalendarContent, calendarID: String, replacing expected: AppleAppointment?) throws -> AppleAppointment {
        guard calendarID == "test", expected == saved, content.title == "Рабочая сессия",
              content.minutes == 40 else { throw AppleCalendarError.invalid }
        let event = AppleAppointment(id: "copy", title: content.title, start: content.start,
                                     minutes: content.minutes, attendees: [], editable: true)
        writes += 1
        saved = event
        return event
    }
}
#endif
