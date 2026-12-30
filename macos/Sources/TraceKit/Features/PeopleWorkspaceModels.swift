import Foundation
import Observation

// Generation tokens prevent late RPC replies from repopulating a closed area.
@MainActor @Observable
final class MeetingModel {
    private let client: CoreClient
    let parser: EntryParser
    let isPrivate: Bool
    private(set) var active: Bool
    private var generation = 0
    private var formGeneration = 0
    private(set) var people: [TracePerson] = []
    private(set) var groups: [AgendaGroup: [TraceEntry]] = [:]
    private(set) var cursor: String?
    private(set) var peopleCursor: UUID?
    private(set) var projects: [TraceProject] = []
    private(set) var projectsCursor: UUID?
    private(set) var projectError: String?
    private(set) var person: UUID?
    private(set) var busy = false
    private(set) var error: String?
    private(set) var formError: String?
    var preparation: OneOnOnePreparation?

    init(client: CoreClient, isPrivate: Bool) {
        self.client = client
        self.parser = EntryParser { try await client.parseEntry($0) }
        self.isPrivate = isPrivate
        active = !isPrivate
    }

    func open() { active = true }

    func reset() {
        generation += 1
        active = !isPrivate
        people = []
        groups = [:]
        cursor = nil
        peopleCursor = nil
        person = nil
        preparation = nil
        busy = false
        error = nil
        prepareForm()
    }

    func loadPeople(append: Bool = false) async {
        guard !append || peopleCursor != nil else { return }
        await execute {
            let page = try await self.client.people(.init(includeArchived: true, cursor: append ? self.peopleCursor : nil))
            return {
                let pageIDs = Set(page.items.map(\.id))
                self.people.removeAll { pageIDs.contains($0.id) || (!append && $0.id != self.person) }
                self.people.append(contentsOf: page.items)
                self.peopleCursor = page.nextCursor
            }
        }
    }

    func select(_ id: UUID?) async {
        guard active else { return }
        if busy || id == person { return }
        changePerson(to: id)
        await load()
    }

    func load(append: Bool = false) async {
        guard let person, !append || cursor != nil else { return }
        await execute {
            let page = try await self.client.agenda(person: person, isPrivate: self.isPrivate,
                                                    cursor: append ? self.cursor : nil)
            guard AgendaGroup.allCases.allSatisfy({ group in
                page[group].allSatisfy { $0.isPrivate == self.isPrivate }
            }) else { throw CoreClientError.protocolViolation }
            return {
                for group in AgendaGroup.allCases {
                    if !append { self.groups[group] = [] }
                    let seen = Set(self.groups[group, default: []].map(\.id))
                    self.groups[group, default: []].append(contentsOf: page[group].filter { !seen.contains($0.id) })
                }
                self.cursor = page.nextCursor
            }
        }
    }

    func prepareForm(project: TraceProject? = nil) {
        parser.invalidate()
        formGeneration += 1
        formError = nil
        projectError = nil
        projects = project.map { [$0] } ?? []
        projectsCursor = nil
    }

    func resolve(_ suggestion: EntrySuggestion) async -> [TracePerson]? {
        guard let epoch = begin() else { return nil }
        let form = formGeneration
        let request = parser.generation
        defer { if current(epoch) { busy = false } }
        formError = nil
        do {
            var matches = [TracePerson]()
            for match in suggestion.people {
                guard current(epoch), form == formGeneration, request == parser.generation else { return nil }
                matches.append(try await client.matchedPerson(match))
            }
            var project: TraceProject?
            if let match = suggestion.project {
                guard current(epoch), form == formGeneration, request == parser.generation else { return nil }
                let item = try await client.matchedProject(match)
                guard item.state == ProjectState.active.rawValue else {
                    throw CoreClientError.protocolViolation
                }
                project = item
            }
            guard current(epoch), form == formGeneration, request == parser.generation else { return nil }
            let ids = Set(matches.map(\.id))
            people.removeAll { ids.contains($0.id) }
            people += matches
            if let project {
                projects.removeAll { $0.id == project.id }
                projects.append(project)
            }
            return matches
        } catch {
            if current(epoch), form == formGeneration, request == parser.generation {
                formError = "Проверьте людей и проект в справочнике."
            }
            return nil
        }
    }

    func loadFormOptions(includeProjects: Bool) async {
        let epoch = generation
        let form = formGeneration
        do {
            while busy && current(epoch) && form == formGeneration {
                try await Task.sleep(for: .milliseconds(30))
            }
            try Task.checkCancellation()
        } catch { return }
        guard current(epoch), form == formGeneration else { return }
        if people.isEmpty { await loadPeople() }
        guard !Task.isCancelled, current(epoch), form == formGeneration, includeProjects else { return }
        await loadProjects()
    }

    func loadProjects(append: Bool = false) async {
        guard !isPrivate, !append || projectsCursor != nil, let epoch = begin() else { return }
        let form = formGeneration
        projectError = nil
        defer { if current(epoch) { busy = false } }
        do {
            let page = try await client.projects(.init(cursor: append ? projectsCursor : nil))
            try Task.checkCancellation()
            guard current(epoch), form == formGeneration else { return }
            let activeProjects = page.items.filter { $0.archivedAt == nil && $0.state == ProjectState.active.rawValue }
            let updatedIDs = Set(page.items.map(\.id))
            projects.removeAll { updatedIDs.contains($0.id) }
            projects.append(contentsOf: activeProjects)
            projectsCursor = page.nextCursor
        } catch is CancellationError {
        } catch {
            if current(epoch), form == formGeneration { projectError = directoryMessage(error) }
        }
    }

    func canCreate(_ draft: MeetingDraft, invitedPerson: TracePerson? = nil) -> Bool {
        guard active, !busy, draft.canSave else { return false }
        if let invitedPerson {
            return !isPrivate && !draft.isProjectMeeting && draft.projectId == nil && invitedPerson.archivedAt == nil
        }
        if draft.isProjectMeeting {
            return !isPrivate && projects.contains { $0.id == draft.projectId }
        }
        return person != nil && draft.projectId == nil
    }

    func create(_ draft: MeetingDraft, invitedPerson: TracePerson? = nil) async -> Bool {
        guard canCreate(draft, invitedPerson: invitedPerson), let epoch = begin() else { return false }
        let participant = draft.isProjectMeeting ? nil : invitedPerson?.id ?? person
        formError = nil
        do {
            let meeting = try await client.createMeeting(person: participant, draft: draft, isPrivate: isPrivate)
            try Task.checkCancellation()
            guard current(epoch) else { return false }
            guard meeting.meetingId == draft.id && meeting.actionIds == draft.actions.map(\.id) else {
                throw CoreClientError.protocolViolation
            }
            if let invitedPerson {
                preparation = nil
                if !people.contains(where: { $0.id == invitedPerson.id }) {
                    people.append(invitedPerson)
                }
                changePerson(to: invitedPerson.id)
            }
            busy = false
            await load()
            return current(epoch)
        } catch is CancellationError {
            if current(epoch) { busy = false }
            return false
        } catch {
            if current(epoch) {
                busy = false
                formError = directoryMessage(error)
            }
            return false
        }
    }

    private func changePerson(to id: UUID?) {
        guard id != person else { return }
        person = id
        groups = [:]
        cursor = nil
    }

    private func begin() -> Int? {
        guard active, !busy else { return nil }
        busy = true
        return generation
    }

    private func current(_ epoch: Int) -> Bool { active && generation == epoch }

    private func execute(_ operation: () async throws -> () -> Void) async {
        guard let epoch = begin() else { return }
        error = nil
        defer { if current(epoch) { busy = false } }
        do {
            let apply = try await operation()
            if current(epoch) { apply() }
        } catch is CancellationError {
        } catch {
            if current(epoch) { self.error = directoryMessage(error) }
        }
    }
}

@MainActor @Observable
final class PersonalModel {
    private let client: CoreClient
    private var generation = 0
    private(set) var active = false
    private(set) var busy = false
    private(set) var rows: [TraceEntry] = []
    private(set) var people: [TracePerson] = []
    private(set) var nextCursor: String?
    private(set) var peopleCursor: UUID?
    private(set) var selection: TraceEntry?
    private(set) var person: UUID?
    private(set) var error: String?
    private(set) var formError: String?

    init(client: CoreClient) { self.client = client }

    func open() { active = true }

    func reset() {
        generation += 1
        active = false
        busy = false
        rows = []
        people = []
        nextCursor = nil
        peopleCursor = nil
        selection = nil
        person = nil
        error = nil
        formError = nil
    }

    func loadPeople(append: Bool = false) async {
        guard !append || peopleCursor != nil else { return }
        await perform {
            let page = try await self.client.people(.init(includeArchived: true, cursor: append ? self.peopleCursor : nil))
            return {
                if !append { self.people = [] }
                self.people.append(contentsOf: page.items)
                self.peopleCursor = page.nextCursor
            }
        }
    }

    func filter(_ id: UUID?) async {
        guard active, !busy else { return }
        person = id
        selection = nil
        rows = []
        nextCursor = nil
        await load()
    }

    func load(append: Bool = false) async {
        guard !append || nextCursor != nil else { return }
        await perform {
            let page = try await self.client.relatedEntries(.init(isPrivate: true, personId: self.person),
                                                            cursor: append ? self.nextCursor : nil)
            guard page.items.allSatisfy(\.isPrivate) else { throw CoreClientError.protocolViolation }
            return {
                if !append { self.rows = [] }
                let seen = Set(self.rows.map(\.id))
                self.rows.append(contentsOf: page.items.filter { !seen.contains($0.id) })
                self.nextCursor = page.nextCursor
            }
        }
    }

    func select(_ item: TraceEntry?) {
        guard active, item?.isPrivate != false else { return }
        selection = item
        formError = nil
    }

    func create(_ draft: PersonalDraft, kind: PersonalNoteKind, person: UUID) async -> Bool {
        await write {
            let id = try await self.client.createPersonal(draft, kind: kind, person: person)
            let item = try await self.client.readEntry(id: id, isPrivate: true)
            guard item.isPrivate else { throw CoreClientError.protocolViolation }
            return item
        }
    }

    func update(_ entry: TraceEntry, draft: PersonalDraft) async -> Bool {
        await write {
            let item = try await self.client.updatePersonal(entry, draft: draft)
            guard item.isPrivate else { throw CoreClientError.protocolViolation }
            return item
        }
    }

    private func perform(_ operation: () async throws -> () -> Void) async {
        guard active, !busy else { return }
        busy = true
        error = nil
        let epoch = generation
        defer { if generation == epoch { busy = false } }
        do {
            let apply = try await operation()
            if generation == epoch { apply() }
        } catch is CancellationError {
        } catch {
            if generation == epoch { self.error = directoryMessage(error) }
        }
    }

    private func write(_ operation: () async throws -> TraceEntry) async -> Bool {
        guard active, !busy else { return false }
        busy = true
        formError = nil
        let epoch = generation
        do {
            let item = try await operation()
            guard generation == epoch else { return false }
            selection = item
            busy = false
            await load()
            return generation == epoch
        } catch {
            if generation == epoch {
                busy = false
                formError = directoryMessage(error)
            }
            return false
        }
    }
}

@MainActor @Observable
final class QuarterModel {
    private let client: CoreClient
    let isPrivate: Bool
    var period = QuarterPeriod.current() {
        didSet {
            if oldValue != period { invalidate() }
        }
    }
    var selected = Set<UUID>() {
        didSet { if selected != oldValue { preview = nil } }
    }
    private(set) var active: Bool
    private(set) var rows: [TraceEntry] = []
    private(set) var people: [TracePerson] = []
    private(set) var projects: [TraceProject] = []
    private(set) var directoryError: String?
    private var directoryGeneration = 0
    private(set) var cursor: String?
    private(set) var preview: QuarterPreview?
    private(set) var saved: URL?
    private(set) var error: String?
    private(set) var busy = false
    private var generation = 0
    private var needsLoad = false

    init(client: CoreClient, isPrivate: Bool) {
        self.client = client
        self.isPrivate = isPrivate
        self.active = !isPrivate
    }

    func open() { active = true }

    func reset() {
        active = !isPrivate
        needsLoad = false
        directoryGeneration += 1
        people = []
        projects = []
        directoryError = nil
        period.personId = nil
        period.projectId = nil
        invalidate()
    }

    func refresh() async {
        await load()
        guard active, !Task.isCancelled else { return }
        directoryGeneration += 1
        let epoch = directoryGeneration
        do {
            let people: [TracePerson] = try await client.quarterDirectory("people.list")
            let projects: [TraceProject] = try await client.quarterDirectory("projects.list")
            guard active, epoch == directoryGeneration, !Task.isCancelled else { return }
            self.people = people
            self.projects = projects
            directoryError = nil
        } catch is CancellationError {
        } catch {
            if active, epoch == directoryGeneration, !Task.isCancelled { directoryError = directoryMessage(error) }
        }
    }

    private func invalidate() {
        generation += 1
        rows = []
        cursor = nil
        selected = []
        preview = nil
        saved = nil
        error = nil
    }

    func load(append: Bool = false) async {
        guard active, !append || cursor != nil else { return }
        if !append { preview = nil }
        if busy {
            if !append { needsLoad = true }
            return
        }
        _ = await execute {
            let page = try await self.client.quarter(self.period, isPrivate: self.isPrivate,
                                                     cursor: append ? self.cursor : nil)
            guard page.items.allSatisfy({ $0.isPrivate == self.isPrivate }) else {
                throw CoreClientError.protocolViolation
            }
            return {
                if !append {
                    self.rows = []
                    self.selected.formIntersection(page.items.map(\.id))
                }
                let seen = Set(self.rows.map(\.id))
                self.rows.append(contentsOf: page.items.filter { !seen.contains($0.id) })
                self.cursor = page.nextCursor
            }
        }
    }

    func makePreview() async {
        guard !selected.isEmpty else { return }
        let selection = selected
        _ = await execute {
            let rendered = try await self.client.quarterPreview(self.period, isPrivate: self.isPrivate,
                                                                ids: Array(selection))
            return {
                if !self.needsLoad && selection == self.selected { self.preview = rendered }
            }
        }
    }

    func export(to url: URL, confirmedPrivate: Bool, fingerprint supplied: String) async -> Bool {
        guard let preview, supplied == preview.fingerprint, !isPrivate || confirmedPrivate else { return false }
        return await execute {
            let url = try await self.client.exportQuarter(
                self.period, isPrivate: self.isPrivate, ids: Array(self.selected),
                destination: QuarterExportDestination(directory: url.deletingLastPathComponent().path,
                                                      filename: url.lastPathComponent,
                                                      fingerprint: preview.fingerprint,
                                                      confirmedPrivate: confirmedPrivate)
            )
            return { self.saved = url }
        }
    }

    private func execute(_ operation: () async throws -> () -> Void) async -> Bool {
        guard active, !busy else { return false }
        busy = true
        error = nil
        let epoch = generation
        defer {
            busy = false
            if active && needsLoad {
                needsLoad = false
                Task { await load() }
            }
        }
        do {
            let apply = try await operation()
            guard generation == epoch else { return false }
            apply()
            return true
        } catch is CancellationError {
        } catch {
            if generation == epoch { self.error = directoryMessage(error) }
        }
        return false
    }
}
