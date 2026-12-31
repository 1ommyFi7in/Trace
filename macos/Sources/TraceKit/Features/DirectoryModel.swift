import Foundation
import Observation

struct DirectoryFilters {
    var query = ""
    var role = ""
    var team = ""
    var state: ProjectState?

    var active: Bool {
        LocalListFilter.active(query) || !role.isEmpty || !team.isEmpty || state != nil
    }

    func matches(_ item: DirectoryItem) -> Bool {
        switch item {
        case .person(let person):
            return (role.isEmpty || role == person.role) && (team.isEmpty || team == person.team)
                && LocalListFilter.includes(query, values: [person.name, person.role, person.team])
        case .project(let project):
            return (state == nil || state?.rawValue == project.state)
                && LocalListFilter.includes(query, values: [project.title, project.jiraKey ?? ""])
        }
    }
}

enum RelatedSection: String, CaseIterable, Identifiable {
    case related, waiting, summary, open, decisions, meetings, members
    var id: Self { self }
    var title: String {
        switch self {
        case .related: "Связанные записи"
        case .waiting: "Ожидания"
        case .summary: "Сводка"
        case .open: "Открытые вопросы"
        case .decisions: "Решения"
        case .meetings: "Встречи"
        case .members: "Люди"
        }
    }

    func filters(id: UUID) -> EntryFilters? {
        switch self {
        case .related: .init(personId: id)
        case .waiting: .init(kind: "waiting", status: .open, personId: id)
        case .open: .init(status: .open, projectId: id)
        case .decisions: .init(kind: "decision", projectId: id)
        case .meetings: .init(kind: "meeting", projectId: id)
        case .summary, .members: nil
        }
    }
}

struct EntryDestination: Hashable, Sendable {
    let id: UUID
    let isPrivate: Bool
    let completed: Bool

    init(_ entry: TraceEntry) {
        id = entry.id
        isPrivate = entry.isPrivate
        completed = entry.doneAt != nil
    }
    init(sharedID: UUID, completed: Bool) {
        id = sharedID
        isPrivate = false
        self.completed = completed
    }

    init(reminder: ReminderOccurrence) {
        id = reminder.payload.entryId
        isPrivate = false
        completed = false
    }

}

@MainActor @Observable
final class DirectoryModel {
    let kind: DirectoryKind
    private let client: CoreClient
    private var generation = 0
    private var pendingNote: LinkedEntryCreation?
    private var pendingCardID: UUID?

    var linkedNotePending: Bool { pendingNote != nil }
    var showArchived = false
    private(set) var tab: RelatedSection
    private(set) var items: [DirectoryItem] = []
    private(set) var selected: DirectoryItem?
    private(set) var summary: ProjectSummary?
    var materials: ProjectMaterials?
    private(set) var linkedEntries: [TraceEntry] = []
    private(set) var members: [TracePerson] = []
    private(set) var leadOptions: [TracePerson] = []
    private(set) var busy = false
    private var loadingRelated = false
    var cardBusy: Bool { busy && !loadingRelated }
    private(set) var error: String?
    private(set) var relatedError: String?
    private(set) var formError: String?
    private(set) var cursor: UUID?
    private(set) var relatedCursor: String?
    private(set) var memberCursor: UUID?
    private(set) var leadCursor: UUID?

    init(kind: DirectoryKind, client: CoreClient) {
        self.kind = kind
        self.client = client
        tab = kind == .people ? .related : .summary
    }

    var tabs: [RelatedSection] {
        kind == .people ? [.related, .waiting] : [.summary, .open, .decisions, .meetings, .members]
    }

    func reset() {
        generation += 1
        pendingNote = nil
        pendingCardID = nil
        busy = false
        loadingRelated = false
        items = []
        selected = nil
        tab = tabs[0]
        clearRelated()
        leadOptions = []
        leadCursor = nil
        cursor = nil
        error = nil
        formError = nil
    }

    func refresh() async {
        guard !busy else { return }
        let started = generation
        busy = true
        defer { if started == generation { busy = false } }
        error = nil
        if tab == .summary { clearRelated() }
        do {
            try await loadDirectory(append: false)
            guard started == generation else { return }
            if let id = selected?.id {
                let item = try await client.directoryItem(kind, id: id)
                guard started == generation else { return }
                selected = item
                await loadRelated(append: false)
            }
        } catch {
            if started == generation { self.error = directoryMessage(error) }
        }
    }

    func loadMore() async {
        guard !busy, cursor != nil else { return }
        busy = true
        defer { busy = false }
        do {
            try await loadDirectory(append: true)
        } catch {
            self.error = directoryMessage(error)
        }
    }

    func choose(_ id: UUID?) async {
        guard !busy else { return }
        selected = items.first { $0.id == id }
        tab = tabs[0]
        clearRelated()
        guard selected != nil else { return }
        let started = generation
        busy = true
        defer { if started == generation { busy = false } }
        await loadRelated(append: false)
    }

    func open(_ id: UUID, clearSelectionOnFailure: Bool = false) async {
        guard !busy else { return }
        let started = generation
        busy = true
        defer { if started == generation { busy = false } }
        do {
            let item = try await client.directoryItem(kind, id: id)
            guard started == generation else { return }
            selected = item
            error = nil
            tab = tabs[0]
            clearRelated()
            await loadRelated(append: false)
        } catch {
            guard started == generation else { return }
            if clearSelectionOnFailure {
                selected = nil
                clearRelated()
            }
            self.error = directoryMessage(error)
        }
    }

    func changeTab(_ tab: RelatedSection) async {
        guard !busy, selected != nil, tabs.contains(tab) else { return }
        self.tab = tab
        clearRelated()
        await updateRelated(append: false)
    }

    func loadMoreRelated() async {
        guard !busy, selected != nil, relatedCursor != nil || memberCursor != nil else { return }
        await updateRelated(append: true)
    }

    private func updateRelated(append: Bool) async {
        let started = generation
        loadingRelated = true
        busy = true
        defer {
            if started == generation {
                busy = false
                loadingRelated = false
            }
        }
        await loadRelated(append: append)
    }

    func loadLeads(append: Bool = false) async {
        guard !busy, !append || leadCursor != nil else { return }
        busy = true
        defer { busy = false }
        formError = nil
        do {
            let page = try await client.people(.init(includeArchived: true, cursor: append ? leadCursor : nil))
            if !append { leadOptions = [] }
            leadOptions.append(contentsOf: page.items)
            leadCursor = page.nextCursor
        } catch {
            formError = directoryMessage(error)
        }
    }

    func prepareForm() { formError = nil }

    func prepareMaterials() {
        guard !busy, case .project(let project) = selected else { return }
        materials = ProjectMaterials(project: project, client: client)
    }

    func discardLinkedNote(for cardID: UUID) {
        guard !busy, pendingCardID == cardID else { return }
        pendingNote = nil
        pendingCardID = nil
    }

    func save(_ draft: DirectoryDraft, newID: UUID, note: String = "", noteID: UUID? = nil) async -> Bool {
        guard !busy else { return false }
        if kind == .people && draft.team.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count > 160 {
            formError = "Название команды должно содержать не больше 160 символов."
            return false
        }
        let wantsNote = draft.id == nil && !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if wantsNote && (!CaptureDraft(body: note).isValid || noteID == nil) {
            formError = "Проверьте длину заметки."
            return false
        }
        busy = true
        let started = generation
        defer { if started == generation { busy = false } }
        formError = nil

        if let pendingNote {
            guard pendingCardID == newID else { return false }
            return await saveLinkedNote(pendingNote, generation: started)
        }

        let saved: DirectoryItem
        do {
            saved = try await client.saveDirectoryItem(kind, draft: draft, newID: newID)
        } catch {
            guard started == generation else { return false }
            // If the response was lost, look up only the original ID and require the same fields.
            if draft.id == nil, let existing = try? await client.directoryItem(kind, id: newID),
               draft.matchesCreated(existing) {
                saved = existing
            } else {
                if started == generation { formError = directoryMessage(error) }
                return false
            }
        }
        guard started == generation, saved.id == (draft.id ?? newID) else { return false }
        if selected?.id != saved.id {
            tab = tabs[0]
            clearRelated()
        }
        selected = saved
        if let i = items.firstIndex(where: { $0.id == saved.id }) {
            items[i] = saved
        } else {
            items.append(saved)
        }
        if wantsNote, let noteID {
            let note = LinkedEntryCreation(id: noteID, kind: "inbox", body: note,
                                           projectId: kind == .projects ? saved.id : nil,
                                           participants: kind == .people ? [saved.id] : [])
            pendingCardID = saved.id
            pendingNote = note
            return await saveLinkedNote(note, generation: started)
        }
        await refreshAfterSave(generation: started)
        return true
    }

    private func saveLinkedNote(_ note: LinkedEntryCreation, generation started: Int) async -> Bool {
        do {
            let version = try await client.createLinkedEntry(note)
            guard started == generation else { return false }
            guard version.id == note.id else { throw CoreClientError.protocolViolation }
            pendingNote = nil
            pendingCardID = nil
            await refreshAfterSave(generation: started)
            return true
        } catch {
            if started == generation {
                formError = "Карточка сохранена. Не удалось подтвердить сохранение заметки. Повтор использует тот же идентификатор. "
                    + directoryMessage(error)
            }
            return false
        }
    }

    private func refreshAfterSave(generation started: Int) async {
        do {
            try await loadDirectory(append: false)
        } catch {
            if started == generation { self.error = directoryMessage(error) }
        }
        if started == generation { await loadRelated(append: false) }
    }
    func archive() async {
        guard !busy, let id = selected?.id else { return }
        let started = generation
        busy = true
        defer { if started == generation { busy = false } }
        do {
            let archived = try await client.directoryItem(kind, id: id, archive: true)
            guard started == generation else { return }
            selected = archived
            try await loadDirectory(append: false)
        } catch {
            if started == generation { self.error = directoryMessage(error) }
        }
        if started == generation, selected?.archived == true, tab == .summary {
            await loadRelated(append: false)
        }
    }

    private func loadDirectory(append: Bool) async throws {
        let started = generation
        let params = DirectoryListParams(includeArchived: showArchived, cursor: append ? cursor : nil)
        switch kind {
        case .people:
            let page = try await client.people(params)
            guard started == generation else { return }
            cursor = page.nextCursor
            if !append { items = [] }
            items.append(contentsOf: page.items.map(DirectoryItem.person))
        case .projects:
            let page = try await client.projects(params)
            guard started == generation else { return }
            cursor = page.nextCursor
            if !append { items = [] }
            items.append(contentsOf: page.items.map(DirectoryItem.project))
        }
    }

    private func clearRelated() {
        materials = nil
        summary = nil
        linkedEntries = []
        members = []
        relatedCursor = nil
        memberCursor = nil
        relatedError = nil
    }

    private func loadRelated(append: Bool) async {
        guard let selected else { return }
        let started = generation
        relatedError = nil
        do {
            if tab == .summary {
                summary = nil
                let result = try await client.projectSummary(id: selected.id)
                guard started == generation else { return }
                summary = result
            } else if tab == .members {
                let page = try await client.people(.init(includeArchived: true,
                                                        cursor: append ? memberCursor : nil, projectId: selected.id))
                guard started == generation else { return }
                if !append { members = [] }
                members.append(contentsOf: page.items)
                memberCursor = page.nextCursor
            } else if let filters = tab.filters(id: selected.id) {
                let page = try await client.relatedEntries(filters, cursor: append ? relatedCursor : nil)
                guard started == generation else { return }
                if !append { linkedEntries = [] }
                linkedEntries.append(contentsOf: page.items)
                relatedCursor = page.nextCursor
            }
        } catch {
            if started == generation { relatedError = directoryMessage(error) }
        }
    }
}

func directoryMessage(_ error: Error) -> String {
    if let problem = error as? CoreProblem { return problem.message }
    if let error = error as? CoreClientError, let message = error.errorDescription { return message }
    return "Не удалось получить данные."
}
