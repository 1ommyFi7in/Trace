import Foundation
import Observation

@MainActor @Observable
final class InboxModel {
    private let client: CoreClient
    let resources: EntryResources
    private(set) var items: [TraceEntry] = []
    private(set) var selected: TraceEntry?
    private(set) var nextCursor: String?
    private(set) var error: String?
    private(set) var editError: String?
    private(set) var conflictingVersion: TraceEntry?
    private(set) var busy = false
    private(set) var savingEdit = false
    private var savedRevision: Int64?
    private var savedEntry: UUID?
    private var generation = 0
    var onMutation: (@MainActor () -> Void)?
    var selection: UUID?
    var status = InboxStatus.open
    var privateScope = false
    var editor = CaptureDraft()
    var links: EntryLinksDraft?

    init(client: CoreClient) {
        self.client = client
        self.resources = EntryResources(client: client)
    }

    var hasChanges: Bool {
        guard let selected else { return false }
        return editor.body != selected.body || editor.isPrivate != selected.isPrivate || links != EntryLinksDraft(selected)
    }

    var didSaveEdit: Bool {
        guard let selected else { return false }
        return selected.id == savedEntry && selected.revision == savedRevision
    }

    func reset() {
        savedEntry = nil
        savedRevision = nil
        generation += 1
        items = []
        selection = nil
        selected = nil
        editor = CaptureDraft()
        links = nil
        resources.setEntry(nil)
        nextCursor = nil
        error = nil
        editError = nil
        conflictingVersion = nil
        busy = false
    }

    func changeFilter() async {
        reset()
        await refresh()
    }

    func refresh() async {
        await load(append: false)
    }

    func loadMore() async {
        guard nextCursor != nil else { return }
        await load(append: true)
    }

    func reveal(id: UUID, isPrivate: Bool, completed: Bool = false) async {
        reset()
        status = completed ? .completed : .open
        privateScope = isPrivate
        selection = id
        await refresh()
    }

    func choose(_ id: UUID?) {
        guard id != selected?.id else { return }
        selected = items.first { $0.id == id }
        editor = CaptureDraft(body: selected?.body ?? "", isPrivate: selected?.isPrivate ?? false)
        links = selected.map(EntryLinksDraft.init)
        resources.setEntry(selected)
        editError = nil
        conflictingVersion = nil
    }

    func saveEdit() async {
        guard let selected, editor.isValid, hasChanges, !savingEdit, !busy else { return }
        savingEdit = true
        defer { savingEdit = false }
        let draft = editor
        let changes = links
        await mutate(selected) { try await self.client.editEntry(selected, draft: draft, links: changes) }
        if let updated = self.selected, updated.id == selected.id, updated.revision > selected.revision, editError == nil {
            savedEntry = updated.id
            savedRevision = updated.revision
        }
    }

    func toggleCompleted() async {
        guard let selected, !hasChanges else { return }
        await mutate(selected) { try await self.client.markEntry(selected, completed: selected.doneAt == nil) }
    }

    func reloadSelected() async {
        guard !busy, let id = selection else { return }
        let current = generation
        busy = true
        defer { if current == generation { busy = false } }
        do {
            let refreshed = try await client.readEntry(id: id, isPrivate: privateScope)
            guard current == generation, selection == id else { return }
            if hasChanges {
                conflictingVersion = refreshed
            } else {
                show(refreshed)
                editError = nil
            }
        } catch {
            if current == generation { editError = message(for: error) }
        }
    }

    func chooseConflictVersion(keepDraft: Bool) {
        guard let latest = conflictingVersion, latest.id == selection else { return }
        if keepDraft, let previous = selected {
            if let links {
                var merged = EntryLinksDraft(latest)
                let baseline = EntryLinksDraft(previous)
                if links.kind != baseline.kind { merged.kind = links.kind }
                if links.ownerID != baseline.ownerID { merged.ownerID = links.ownerID }
                if links.projectID != baseline.projectID { merged.projectID = links.projectID }
                if links.parentID != baseline.parentID { merged.parentID = links.parentID }
                if links.participantIDs != baseline.participantIDs { merged.participantIDs = links.participantIDs }
                self.links = merged
            }
            selected = latest
            resources.setEntry(latest)
        } else {
            show(latest)
        }
        conflictingVersion = nil
        editError = nil
    }

    private func load(append: Bool) async {
        guard !busy else { return }
        let current = generation
        busy = true
        error = nil
        defer { if current == generation { busy = false } }

        do {
            let page = try await client.inboxPage(status: status, isPrivate: privateScope,
                                                  cursor: append ? nextCursor : nil)
            guard current == generation else { return }
            if append {
                let existing = Set(items.map(\.id))
                items.append(contentsOf: page.items.filter { !existing.contains($0.id) })
            } else {
                items = page.items
            }
            nextCursor = page.nextCursor
            if let id = selection, !hasChanges {
                if let entry = items.first(where: { $0.id == id }) {
                    show(entry)
                } else {
                    do {
                        let entry = try await client.readEntry(id: id, isPrivate: privateScope)
                        if current == generation, selection == id { show(entry) }
                    } catch let problem as CoreProblem where problem.code == "NOT_FOUND" {
                        if current == generation, selection == id {
                            selection = nil
                            choose(nil)
                        }
                    }
                }
            }
        } catch is CancellationError {
            return
        } catch {
            if current == generation { self.error = message(for: error) }
        }
    }

    private func mutate(_ original: TraceEntry, _ operation: () async throws -> TraceEntry) async {
        guard !busy else { return }
        let current = generation
        busy = true
        editError = nil
        conflictingVersion = nil
        do {
            let updated = try await operation()
            guard current == generation else { return }
            if selection == original.id {
                status = updated.doneAt == nil ? .open : .completed
                privateScope = updated.isPrivate
                show(updated)
            }
            busy = false
            await refresh()
            onMutation?()
        } catch {
            if current == generation {
                editError = message(for: error)
                if let problem = error as? CoreProblem, problem.code == "CONFLICT",
                   let latest = try? await client.readEntry(id: original.id, isPrivate: original.isPrivate),
                   current == generation, selection == original.id {
                    conflictingVersion = latest
                }
                if current == generation { busy = false }
            }
        }
    }

    private func show(_ entry: TraceEntry) {
        selected = entry
        editor = CaptureDraft(body: entry.body, isPrivate: entry.isPrivate)
        links = EntryLinksDraft(entry)
        resources.setEntry(entry)
    }

    private func message(for error: Error) -> String {
        if let problem = error as? CoreProblem { return problem.message }
        if let problem = error as? CoreClientError, let message = problem.errorDescription { return message }
        return "Не удалось обновить записи."
    }
}
