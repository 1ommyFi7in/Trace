import Foundation
import Observation

enum FocusMode: String, CaseIterable, Identifiable {
    case active, upcoming, completed
    var id: Self { self }
    var title: String {
        switch self {
        case .active: "Актуальные"
        case .upcoming: "Будущие"
        case .completed: "Завершённые"
        }
    }
}

enum FocusCompletedKind: String, CaseIterable, Identifiable {
    case action, waiting
    var id: Self { self }
    var title: String { self == .action ? "Действия" : "Ожидания" }
}

@MainActor @Observable
final class FocusModel {
    private let client: CoreClient
    let parser: EntryParser
    private let preferences: UserDefaults?
    private var generation = 0
    private var needsRefresh = false
    private var loadedOptions = false
    private(set) var busy = false
    private(set) var didLoad = false
    private(set) var error: String?
    private(set) var editError: String?
    private(set) var moveNotice: String?
    private(set) var optionsError: String?
    private(set) var groups: [FocusGroup: [TraceEntry]] = [:]
    private(set) var completed: [FocusCompletedKind: [TraceEntry]] = [:]
    private(set) var upcoming: [TraceEntry] = []
    private(set) var projects: [TraceProject] = []
    private(set) var people: [TracePerson] = []
    private(set) var projectCursor: UUID?
    private(set) var personCursor: UUID?
    private var nextCursor: String?
    private var listCursors: [FocusCompletedKind: String] = [:]
    private var showing: Selection?
    var mode = FocusMode.active
    var activeFilter = FocusFilterChoice.all
    var filters = FocusFilters()
    var onMutation: (@MainActor () -> Void)?
    var onTimeZoneChange: (@MainActor (TimeZone) -> Void)?
    var zone: String? {
        didSet {
            preferences?.set(zone, forKey: "trace.focus.timeZone")
            onTimeZoneChange?(calendarZone)
        }
    }

    private struct Selection: Equatable {
        let mode: FocusMode
        let filters: FocusFilters
        let zone: String
    }

    init(client: CoreClient, preferences: UserDefaults?) {
        self.client = client
        self.parser = EntryParser { try await client.parseEntry($0) }
        self.preferences = preferences
        zone = preferences?.string(forKey: "trace.focus.timeZone")
            .flatMap { TimeZone(identifier: $0) == nil ? nil : $0 }
    }

    var calendarZone: TimeZone {
        let name = zone ?? TimeZone.autoupdatingCurrent.identifier
        if name == "UTC" || name == "GMT" || TimeZone.knownTimeZoneIdentifiers.contains(name),
           let calendar = TimeZone(identifier: name) {
            return calendar
        }
        return TimeZone(secondsFromGMT: 0)!
    }

    private var selection: Selection {
        Selection(mode: mode, filters: filters, zone: calendarZone.identifier)
    }

    var canLoadMore: Bool { mode == .active ? nextCursor != nil : !listCursors.isEmpty }

    func reset() {
        activeFilter = .all
        parser.invalidate()
        generation += 1
        needsRefresh = false
        loadedOptions = false
        groups = [:]
        completed = [:]
        upcoming = []
        projects = []
        people = []
        projectCursor = nil
        personCursor = nil
        nextCursor = nil
        listCursors = [:]
        showing = nil
        didLoad = false
        error = nil
        editError = nil
        moveNotice = nil
        optionsError = nil
    }

    func refresh() async {
        if let showing, showing != selection {
            groups = [:]
            completed = [:]
            upcoming = []
            nextCursor = nil
            listCursors = [:]
            self.showing = nil
            didLoad = false
        }
        if busy {
            needsRefresh = true
            return
        }
        repeat {
            needsRefresh = false
            await load(append: false)
        } while needsRefresh && !Task.isCancelled
    }

    func loadMore() async {
        guard !busy, canLoadMore else { return }
        await load(append: showing == selection)
        await drainRefresh()
    }

    private func load(append: Bool) async {
        busy = true
        error = nil
        let before = selection
        let started = generation
        defer { busy = false }

        do {
            if before.mode == .active {
                let page = try await client.focusPage(timeZone: before.zone, filters: before.filters,
                                                      cursor: append ? nextCursor : nil)
                guard selection == before, generation == started else { return }
                let oldIDs = Set((append ? groups.values.flatMap { $0 } : []).map(\.id))
                for group in FocusGroup.allCases {
                    if !append { groups[group] = [] }
                    groups[group, default: []].append(contentsOf: page[group].filter { !oldIDs.contains($0.id) })
                }
                nextCursor = page.nextCursor
            } else {
                let kinds = FocusCompletedKind.allCases.filter { !append || listCursors[$0] != nil }
                var fetched: [FocusCompletedKind: InboxPage] = [:]
                for kind in kinds {
                    let query = EntryFilters(kind: kind.rawValue, status: before.mode == .completed ? .completed : .open,
                                             projectId: before.filters.projectId, ownerId: before.filters.ownerId)
                    fetched[kind] = try await client.relatedEntries(query, cursor: append ? listCursors[kind] : nil)
                }
                guard selection == before, generation == started else { return }
                if before.mode == .upcoming {
                    let now = Date()
                    var calendar = Calendar(identifier: .gregorian)
                    calendar.timeZone = calendarZone
                    let dayEnd = calendar.dateInterval(of: .day, for: now)?.end ?? now
                    let old = append ? upcoming : []
                    var existing = Set(old.map(\.id))
                    let current = fetched.values.flatMap(\.items).filter { existing.insert($0.id).inserted }
                    upcoming = (old + current).compactMap { entry in
                        focusUpcomingDate(entry, now: now, dayEnd: dayEnd).map { (entry, $0) }
                    }.sorted { left, right in
                        (left.1, left.0.id.uuidString) < (right.1, right.0.id.uuidString)
                    }.map(\.0)
                } else {
                    for (kind, page) in fetched {
                        if !append { completed[kind] = [] }
                        let oldIDs = Set(completed[kind, default: []].map(\.id))
                        completed[kind, default: []].append(contentsOf: page.items.filter { !oldIDs.contains($0.id) })
                    }
                }
                for (kind, page) in fetched { listCursors[kind] = page.nextCursor }
            }
            showing = before
            didLoad = true
        } catch is CancellationError {
            return
        } catch {
            if generation == started, selection == before { self.error = directoryMessage(error) }
        }
    }

    func loadFilterOptions(projectsOnly: Bool? = nil) async {
        guard !busy else { return }
        busy = true
        optionsError = nil
        let started = generation
        do {
            if projectsOnly != false {
                let page = try await client.projects(.init(includeArchived: true, cursor: projectsOnly == true ? projectCursor : nil))
                if generation == started {
                    if projectsOnly == nil { projects = [] }
                    let ids = Set(page.items.map(\.id))
                    projects.removeAll { ids.contains($0.id) }
                    projects.append(contentsOf: page.items)
                    projectCursor = page.nextCursor
                }
            }
            if projectsOnly != true {
                let page = try await client.people(.init(includeArchived: true, cursor: projectsOnly == false ? personCursor : nil))
                if generation == started {
                    if projectsOnly == nil { people = [] }
                    let ids = Set(page.items.map(\.id))
                    people.removeAll { ids.contains($0.id) }
                    people.append(contentsOf: page.items)
                    personCursor = page.nextCursor
                }
            }
            if generation == started, projectsOnly == nil { loadedOptions = true }
        } catch is CancellationError {
        } catch {
            if generation == started { optionsError = directoryMessage(error) }
        }
        busy = false
        await drainRefresh()
    }

    func prepareCreationOptions() async {
        let started = generation
        do {
            while busy && started == generation { try await Task.sleep(for: .milliseconds(30)) }
            try Task.checkCancellation()
        } catch { return }
        guard started == generation, !loadedOptions else { return }
        await loadFilterOptions()
    }

    func resolve(_ choice: FocusSuggestion) async -> Bool {
        guard !busy else { return false }
        busy = true
        let request = parser.generation
        defer { busy = false }
        optionsError = nil
        do {
            var project: TraceProject?
            var owner: TracePerson?
            if let match = choice.project { project = try await client.matchedProject(match) }
            guard request == parser.generation else { return false }
            if let match = choice.owner { owner = try await client.matchedPerson(match) }
            guard request == parser.generation else { return false }
            if let project {
                projects.removeAll { $0.id == project.id }
                projects.append(project)
            }
            if let owner {
                people.removeAll { $0.id == owner.id }
                people.append(owner)
            }
            return true
        } catch {
            if request == parser.generation { optionsError = "Проверьте людей и проект в справочнике." }
            return false
        }
    }

    func create(_ entry: LinkedEntryCreation) async -> Bool {
        await mutate {
            let version = try await self.client.createLinkedEntry(entry)
            guard version.id == entry.id else { throw CoreClientError.protocolViolation }
        }
    }

    func moveDue(_ entry: TraceEntry, daysFromToday: Int, now: Date = Date()) async {
        guard let date = focusRescheduledDate(original: focusDate(entry.dueAt),
                                              daysFromToday: daysFromToday, now: now, zone: calendarZone) else { return }
        if await saveDates(entry, patch: .init(due: .date(date), followUp: .unchanged)) {
            moveNotice = daysFromToday == 0 ? "Срок перенесён на сегодня" : "Срок перенесён на завтра"
        }
    }

    func saveDates(_ entry: TraceEntry, patch: FocusDatesPatch) async -> Bool {
        guard !patch.isEmpty else { return true }
        return await mutate { _ = try await self.client.updateFocusDates(entry, patch: patch) }
    }

    func toggleDone(_ entry: TraceEntry) async {
        _ = await mutate { _ = try await self.client.markEntry(entry, completed: entry.doneAt == nil) }
    }

    func prepareDates() { editError = nil }

    private func mutate(_ operation: () async throws -> Void) async -> Bool {
        guard !busy else { return false }
        busy = true
        editError = nil
        moveNotice = nil
        let started = generation
        do {
            try await operation()
            busy = false
            if generation == started {
                await refresh()
                onMutation?()
            }
            return true
        } catch {
            if generation == started { editError = directoryMessage(error) }
            busy = false
            await drainRefresh()
            return false
        }
    }

    private func drainRefresh() async {
        if needsRefresh && !Task.isCancelled { await refresh() }
    }
}
