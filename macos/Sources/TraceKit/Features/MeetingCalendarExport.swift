import Foundation

struct MeetingCalendarExport {
    private let events: [(meeting: CalendarMeeting, date: Date)]

    var count: Int { events.count }

    init(rows: [Date: [CalendarMeeting]], month: MeetingMonth, day: Date? = nil) {
        let calendar = month.calendar
        let selected = day.map { calendar.startOfDay(for: $0) }
        var ids = Set<UUID>()
        events = rows.keys.sorted().flatMap { key in
            (rows[key] ?? []).compactMap { meeting in
                guard meeting.scheduled, let date = focusDate(meeting.at),
                      date >= month.interval.start, date < month.interval.end,
                      selected == nil || calendar.startOfDay(for: date) == selected,
                      ids.insert(meeting.id).inserted else { return nil }
                return (meeting, date)
            }
        }
    }

    func data(at now: Date) -> Data {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stamp = format.string(from: now)
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Trace//Meeting Calendar//RU",
                     "CALSCALE:GREGORIAN"]
        for (meeting, date) in events {
            let title = String(TraceMarkdown.summary(meeting.title).characters)
            lines.append(contentsOf: [
                "BEGIN:VEVENT",
                "UID:\(meeting.id.uuidString.lowercased())@trace.local",
                "DTSTAMP:\(stamp)",
                "DTSTART:\(format.string(from: date))"
            ])
            if let end = MeetingTiming.end(start: date, minutes: meeting.durationMinutes) {
                lines.append("DTEND:" + format.string(from: end))
            }
            lines.append(contentsOf: [
                "SUMMARY:" + Self.escape(title.isEmpty ? "Встреча" : title),
                "END:VEVENT"
            ])
        }
        lines.append("END:VCALENDAR")
        return Data((lines.map(Self.fold).joined(separator: "\r\n") + "\r\n").utf8)
    }

    private static func escape(_ value: String) -> String {
        var result = ""
        for character in value {
            if character.isNewline {
                result += "\\n"
            } else if character == "\\" || character == "," || character == ";" {
                result += "\\" + String(character)
            } else if character.unicodeScalars.contains(where: {
                $0.value < 0x20 || (0x7f...0x9f).contains($0.value)
            }) {
                result += " "
            } else {
                result.append(character)
            }
        }
        return result
    }

    // RFC 5545. Лимит включает пробел продолжения и измеряется в байтах UTF-8.
    private static func fold(_ line: String) -> String {
        var result = ""
        var width = 0
        for scalar in line.unicodeScalars {
            let length = scalar.utf8.count
            if width + length > 75 {
                result += "\r\n "
                width = 1
            }
            result.unicodeScalars.append(scalar)
            width += length
        }
        return result
    }
}
