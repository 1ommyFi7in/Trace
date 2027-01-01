import Foundation
import Observation

@MainActor @Observable
final class AppleCalendarModel: Identifiable {
    let month: MeetingMonth
    private let workspace: WorkspaceModel
    private let scope: SharedSearchScope
    private let store: any AppleCalendarStore
    private var operation: Task<Void, Never>?
    private var closed = false
    private(set) var sources = [AppleCalendarSource]()
    private(set) var connected = false
    private(set) var selectedID: String?
    private(set) var denied = false
    private(set) var ready = false
    private(set) var message: String?
    private(set) var error: String?
    private(set) var lastApplied: String?
    private(set) var incoming = [AppleTransfer]()
    private(set) var outgoing = [AppleTransfer]()
    var selected: AppleCalendarSource? { sources.first { $0.id == selectedID } }
    var busy: Bool { operation != nil }

    init(workspace: WorkspaceModel, scope: SharedSearchScope, month: MeetingMonth) {
        self.workspace = workspace
        self.scope = scope
        self.month = month
        #if TRACE_RELEASE_SMOKE
        store = SyntheticAppleCalendar.shared
        #else
        store = SystemAppleCalendarStore()
        #endif
    }

    func close() {
        closed = true
        operation?.cancel()
        reset()
    }

    private func reset() {
        sources = []
        connected = false
        selectedID = nil
        clearPlan()
    }

    private func clearPlan() {
        incoming = []
        outgoing = []
        ready = false
    }

    private func checkScope() throws {
        try Task.checkCancellation()
        guard !closed, workspace.sharedSearchScope == scope else { throw AppleCalendarError.changed }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, !closed else { return }
        error = nil
        message = nil
        denied = false
        lastApplied = nil
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
                try checkScope()
                try await action()
            } catch {
                guard !closed else { return }
                clearPlan()
                switch error as? AppleCalendarError {
                case .denied, .restricted:
                    reset()
                    denied = true
                case .duplicate:
                    self.error = "Обнаружено совпадение. Обновите список перед переносом."
                case .changed:
                    self.error = "Встреча или источник изменились. Обновите список и проверьте данные."
                case .readOnly:
                    self.error = "В этот календарь нельзя записывать события. Выберите другой."
                case .unavailable:
                    reset()
                    self.error = "Календарь недоступен. Проверьте подключение и повторите выбор."
                case .invalid:
                    self.error = "Проверьте заголовок, время и длительность встречи."
                case nil:
                    self.error = "Обновите список и проверьте состояние встречи в Orbit перед повтором."
                }
            }
        }
    }

    func connect() {
        run {
            self.reset()
            let calendars = try await self.store.connect()
            try self.checkScope()
            self.sources = calendars
            self.connected = true
        }
    }

    func select(_ id: String) {
        guard !busy, connected, sources.contains(where: { $0.id == id }) else { return }
        clearPlan()
        selectedID = id
        refresh()
    }

    func refresh() {
        guard let source = selected else { return }
        run { try await self.reload(source) }
    }

    private func plan(_ source: AppleCalendarSource, links: AppleCalendarLinks) async throws -> AppleTransferPlan {
        let client = workspace.client
        let people: [TracePerson] = try await client.quarterDirectory("people.list")
        let days = try await client.calendarMeetings(in: month)
        var meetings = [CalendarMeeting]()
        for item in days.values.joined() {
            // meeting.calendar limits titles to 160 PostgreSQL characters.
            if item.title.unicodeScalars.count == 160 {
                let full = try await client.readEntry(id: item.id, isPrivate: false)
                guard let summary = Self.summary(full) else { throw AppleCalendarError.changed }
                meetings.append(summary)
            } else {
                meetings.append(item)
            }
        }
        let events = try await store.events(calendarID: source.id, during: month.interval)
        // An Apple event may have moved into a new month. Only follow known links to shared meetings.
        let loaded = Set(meetings.map(\.id))
        for event in events {
            guard let id = links.items[event.id]?.meetingID, !loaded.contains(id) else { continue }
            do {
                let record = try await client.readEntry(id: id, isPrivate: false)
                if let summary = Self.summary(record) { meetings.append(summary) }
            } catch let problem as CoreProblem where problem.code == "NOT_FOUND" { continue }
        }
        try checkScope()
        return AppleTransferPlan(source: source, month: month, events: events, meetings: meetings,
                                 people: people, links: links.items)
    }

    private func reload(_ source: AppleCalendarSource) async throws {
        let result = try await plan(source, links: AppleCalendarLinks(scope: scope, calendarID: source.id))
        incoming = result.incoming
        outgoing = result.outgoing
        ready = true
    }

    static func summary(_ entry: TraceEntry) -> CalendarMeeting? {
        guard !entry.isPrivate, entry.kind == "meeting", let date = entry.dueAt else { return nil }
        let line = entry.body.prefix { !$0.isNewline }
        let title = String(line)
        return .init(id: entry.id, title: title, projectTitle: nil, at: date, scheduled: true,
                     completed: entry.doneAt != nil, durationMinutes: entry.durationMinutes)
    }

    func apply(_ row: AppleTransfer) {
        guard let source = selected, ready, !busy, row.actionTitle != nil,
              (row.direction == .incoming ? incoming : outgoing).contains(row) else { return }
        guard workspace.canPrepareMeeting(row.meetingID) else {
            error = "Завершите редактирование текущей встречи и повторите попытку."
            return
        }
        run {
            guard self.workspace.canPrepareMeeting(row.meetingID) else { throw AppleCalendarError.changed }
            self.workspace.importBusy = true
            defer { self.workspace.importBusy = false }
            var links = AppleCalendarLinks(scope: self.scope, calendarID: source.id)
            let current = try await self.plan(source, links: links)
            guard (row.direction == .incoming ? current.incoming : current.outgoing).contains(row)
            else { throw AppleCalendarError.changed }
            try await self.transfer(row, source: source, links: &links)
            self.clearPlan()
            self.lastApplied = row.id
            self.message = row.direction == .incoming ? "Встреча сохранена в Orbit." : "Событие сохранено в Apple Calendar."
            try await self.reload(source)
        }
    }

    private func transfer(_ row: AppleTransfer, source: AppleCalendarSource, links: inout AppleCalendarLinks) async throws {
        let client = workspace.client
        let id = row.meetingID
        switch row.direction {
        case .incoming:
            guard let event = row.event, let date = LinkedEntryCreation.dateString(row.start) else {
                throw AppleCalendarError.invalid
            }
            if let previous = row.previous {
                let entry = try await client.readEntry(id: id, isPrivate: false)
                guard let summary = Self.summary(entry), !summary.completed,
                      AppleCalendarContent(summary) == previous else { throw AppleCalendarError.changed }
                let body = AppleMeetingChange.body(entry.body, title: row.title)
                try checkScope()
                let updated: TraceEntry = try await client.request("entries.update", params: AppleMeetingChange(
                    id: id, expectedRevision: entry.revision,
                    patch: .init(body: body, dueAt: date, durationMinutes: row.minutes)))
                guard updated.id == id else { throw CoreClientError.protocolViolation }
            } else {
                try checkScope()
                let created = try await client.createLinkedEntry(.init(
                    id: id, kind: "meeting", body: row.title, participants: row.participants,
                    dueAt: date, durationMinutes: row.minutes))
                guard created.id == id else { throw CoreClientError.protocolViolation }
            }
            workspace.preparedMeetingDidChange()
            try links.record(event, meeting: id, created: links.items[event.id]?.createdByTrace == true)
        case .outgoing:
            let entry = try await client.readEntry(id: id, isPrivate: false)
            guard let actual = Self.summary(entry), !actual.completed, AppleCalendarContent(actual) == row.content
            else { throw AppleCalendarError.changed }
            try checkScope()
            let event = try await store.save(row.content, calendarID: source.id, replacing: row.event)
            try links.record(event, meeting: id, created: true)
        }
    }
}

struct AppleMeetingChange: Encodable, Sendable {
    struct Patch: Encodable, Sendable {
        let body: String
        let dueAt: String
        let durationMinutes: Int
    }
    let id: UUID
    let expectedRevision: Int64
    let patch: Patch

    static func body(_ body: String, title: String) -> String {
        let first = body.prefix { !$0.isNewline }
        if first.trimmingCharacters(in: .whitespaces) == title { return body }
        return title + body[first.endIndex...]
    }
}
