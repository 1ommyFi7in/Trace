import Foundation
import Observation

struct OverviewPriority: Identifiable {
    let entry: TraceEntry
    let group: FocusGroup
    var id: UUID { entry.id }
}

struct OverviewDay: Equatable {
    let scope: SharedSearchScope
    let focusZone: TimeZone
    let month: MeetingMonth
    let start: Date
    let entryChange: Int

    init(scope: SharedSearchScope, now: Date, zone: TimeZone, focusZone: TimeZone, entryChange: Int) {
        self.scope = scope
        self.focusZone = focusZone
        self.entryChange = entryChange
        month = MeetingMonth(containing: now, zone: zone)
        start = month.calendar.startOfDay(for: now)
    }

    func scheduled(in rows: [Date: [CalendarMeeting]]) throws -> [OverviewMeeting] {
        let meetings = try (rows[start] ?? []).filter(\.scheduled).map { meeting in
            guard let date = focusDate(meeting.at), month.calendar.isDate(date, inSameDayAs: start) else {
                throw CoreClientError.protocolViolation
            }
            return OverviewMeeting(meeting: meeting, date: date)
        }
        return meetings.sorted { left, right in
            left.date == right.date ? left.id.uuidString < right.id.uuidString : left.date < right.date
        }
    }
}

struct OverviewMeeting: Identifiable {
    let meeting: CalendarMeeting
    let date: Date
    var id: UUID { meeting.id }

    static func next(in meetings: [Self], at now: Date) -> Self? {
        meetings.first { !$0.meeting.completed && $0.date >= now }
    }

    static func spotlight(in meetings: [Self], at now: Date) -> Self? {
        next(in: meetings, at: now) ?? meetings.last { $0.date < now }
    }
}

enum OverviewFeed<Item> {
    case loading
    case ready([Item])
    case failed(String)

    var items: [Item] {
        if case .ready(let items) = self { return items }
        return []
    }
}

@MainActor @Observable
final class OverviewModel {
    private let client: CoreClient
    private var generation = 0
    private var needsSchedule = false
    private(set) var inboxCount: Int?
    private var countKey: CountKey?
    private(set) var day: OverviewDay?
    private(set) var refreshing = false
    private(set) var priorities = OverviewFeed<OverviewPriority>.loading
    private(set) var recent = OverviewFeed<TraceEntry>.loading
    private(set) var meetings = OverviewFeed<OverviewMeeting>.loading
    private(set) var projects: [UUID: String] = [:]
    private(set) var owners: [UUID: String] = [:]
    private(set) var waiting: [TraceEntry] = []
    private(set) var counts: [FocusGroup: Int] = [:]

    init(client: CoreClient) { self.client = client }

    func show(_ day: OverviewDay, reloadSchedule: Bool = false) {
        if self.day != day {
            if self.day?.scope != day.scope || self.day?.focusZone != day.focusZone {
                priorities = .loading
                recent = .loading
                clearContext()
            }
            self.day = day
            meetings = .loading
            generation += 1
            needsSchedule = true
        } else if reloadSchedule {
            needsSchedule = true
        }
        guard !refreshing else { return }
        refreshing = true
        Task { [weak self] in await self?.load() }
    }

    func hide() {
        day = nil
        generation += 1
        needsSchedule = false
        priorities = .loading
        recent = .loading
        meetings = .loading
        clearContext()
    }

    func reset() {
        hide()
        inboxCount = nil
        countKey = nil
    }

    private func clearContext() {
        projects = [:]
        owners = [:]
        waiting = []
        counts = [:]
    }

    private func load() async {
        defer { refreshing = false }
        while let day {
            let epoch = generation
            let readSchedule = needsSchedule
            needsSchedule = false
            let focus: OverviewFeed<OverviewPriority> = await feed(epoch: epoch) {
                let page = try await self.client.overviewPriorities(timeZone: day.focusZone.identifier)
                guard self.current(epoch) else { return [] }
                self.updateSummary(page)
                return Self.priorities(in: page)
            }
            guard current(epoch) else { continue }
            priorities = focus
            if case .failed = focus {
                waiting = []
                counts = [:]
            }

            let notes = await feed(epoch: epoch) {
                Self.publicEntries(try await self.client.overviewRecent().items)
            }
            guard current(epoch) else { continue }

            if readSchedule {
                let schedule = await feed(epoch: epoch) {
                    let rows = try await self.client.calendarMeetings(in: day.month, on: day.start, background: true)
                    return try day.scheduled(in: rows)
                }
                guard current(epoch) else { continue }
                meetings = schedule
                await loadContext(epoch: epoch, notes: notes.items)
                guard current(epoch) else { continue }
            }
            // The schedule and project risks above recent rows must settle
            // before a new row becomes an interactive target.
            guard !needsSchedule else { continue }
            recent = notes
            return
        }
    }

    private func updateSummary(_ page: FocusPage) {
        var seen = Set<UUID>()
        var waiting: [TraceEntry] = []
        var counts: [FocusGroup: Int] = [:]
        for group in FocusGroup.allCases {
            let entries = Self.publicEntries(page[group]).filter { $0.doneAt == nil && seen.insert($0.id).inserted }
            counts[group] = entries.count
            waiting += entries.filter { $0.kind == "waiting" }
        }
        self.counts = counts
        self.waiting = Array(waiting.prefix(2))
    }

    // Missing directory names do not prevent publication of the other feeds.
    private func loadContext(epoch: Int, notes: [TraceEntry]) async {
        let entries = priorities.items.map(\.entry) + notes + waiting
        let ids = Set(entries.map(\.id)).sorted { $0.uuidString < $1.uuidString }
        let data = await contextData(ids)
        guard current(epoch) else { return }
        projects = Self.names(data?.projects)
        owners = Self.names(data?.owners)
        inboxCount = data?.inboxCount
        countKey = day.map { CountKey(scope: $0.scope, revision: $0.entryChange) }
    }

    struct CountKey: Equatable {
        let scope: SharedSearchScope
        let revision: Int
    }

    private struct Context: Decodable, Sendable {
        let inboxCount: Int
        let projects, owners: [String: String]
    }

    private func contextData(_ ids: [UUID]) async -> Context? {
        try? await client.backgroundRequest("overview.context", params: ["entryIds": ids])
    }

    func updateCount(_ key: CountKey?) async {
        guard let key else {
            countKey = nil
            inboxCount = nil
            return
        }
        guard countKey != key || inboxCount == nil else { return }
        inboxCount = nil
        countKey = key
        let count = await contextData([])?.inboxCount
        guard !Task.isCancelled, countKey == key else { return }
        inboxCount = count
    }

    private static func names(_ names: [String: String]?) -> [UUID: String] {
        (names ?? [:]).reduce(into: [:]) { result, pair in
            if let id = UUID(uuidString: pair.key) { result[id] = pair.value }
        }
    }

    func context(for entry: TraceEntry) -> String {
        [entry.projectId.flatMap { projects[$0] }, entry.ownerId.flatMap { owners[$0] }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var risks: [TraceEntry] {
        let overdue = priorities.items.filter { $0.group == .overdue }.map(\.entry)
        var seen = Set<UUID>()
        return (recent.items.filter { $0.kind == "risk" } + overdue).filter { entry in
            guard entry.doneAt == nil, let id = entry.projectId, projects[id] != nil else { return false }
            return seen.insert(id).inserted
        }
    }

    private func feed<Item>(epoch: Int, fetch: () async throws -> [Item]) async -> OverviewFeed<Item> {
        let deadline = ContinuousClock.now + .seconds(2)
        while current(epoch) {
            do { return .ready(try await fetch()) }
            catch CoreClientError.busy {
                if ContinuousClock.now >= deadline {
                    return .failed("Trace выполняет другое действие. Попробуйте ещё раз.")
                }
                try? await Task.sleep(for: .milliseconds(150))
            } catch {
                return .failed("Не удалось загрузить записи. Проверьте подключение и повторите.")
            }
        }
        return .loading
    }

    private func current(_ epoch: Int) -> Bool { day != nil && generation == epoch }

    static func publicEntries(_ items: [TraceEntry]) -> [TraceEntry] {
        items.filter { !$0.isPrivate }
    }

    static func canComplete(_ entry: TraceEntry, in priorities: [OverviewPriority], day: OverviewDay?,
                            scope: SharedSearchScope?, hasDraft: Bool) -> Bool {
        guard let day, day.scope == scope, !hasDraft, !entry.isPrivate,
              entry.kind == "action", entry.doneAt == nil else { return false }
        return priorities.contains { $0.entry == entry }
    }

    static func priorities(in page: FocusPage) -> [OverviewPriority] {
        var seen = Set<UUID>()
        return Array([FocusGroup.overdue, .today, .followUp].flatMap { group in
            publicEntries(page[group]).filter { $0.doneAt == nil && seen.insert($0.id).inserted }
                .map { OverviewPriority(entry: $0, group: group) }
        }.prefix(4))
    }
}
