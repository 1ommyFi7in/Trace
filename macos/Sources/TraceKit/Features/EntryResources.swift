import Foundation
import Observation

@MainActor @Observable
final class EntryResources {
    private let client: CoreClient
    private(set) var attachments: [TraceAttachment] = []
    private(set) var people: [TracePerson] = []
    private(set) var projects: [TraceProject] = []
    private(set) var parents: [TraceEntry] = []
    private(set) var busy = false
    private(set) var error: String?
    private(set) var catalogError: String?
    private(set) var attachmentCursor: UUID?
    private(set) var peopleCursor: UUID?
    private(set) var projectCursor: UUID?
    private(set) var parentCursor: String?
    private(set) var savedFile: URL?
    private var entry: TraceEntry?
    private var attachmentLoad: UUID?
    private var nextAdd: (url: URL, id: UUID)?
    private var loadedCatalog = false
    private var catalogPrivate = false

    init(client: CoreClient) { self.client = client }

    func setEntry(_ entry: TraceEntry?) {
        if self.entry?.isPrivate != entry?.isPrivate {
            parents = []
            parentCursor = nil
            loadedCatalog = false
        }
        if self.entry?.id != entry?.id || self.entry?.isPrivate != entry?.isPrivate {
            if attachmentLoad != nil {
                attachmentLoad = nil
                busy = false
            }
            attachments = []
            attachmentCursor = nil
            nextAdd = nil
            savedFile = nil
            error = nil
            catalogError = nil
        }
        self.entry = entry
    }

    func reset() {
        setEntry(nil)
        people = []
        projects = []
        parents = []
        peopleCursor = nil
        projectCursor = nil
        parentCursor = nil
        loadedCatalog = false
    }

    func loadAttachments(for entry: TraceEntry, append: Bool = false) async {
        guard stillShows(entry), !append || attachmentCursor != nil, !busy else { return }
        let load = UUID()
        attachmentLoad = load
        busy = true
        error = nil
        defer {
            if attachmentLoad == load {
                attachmentLoad = nil
                busy = false
            }
        }
        do {
            let page = try await loadAttachmentPage(entry, cursor: append ? attachmentCursor : nil, load: load)
            guard attachmentLoad == load else { return }
            if !append { attachments = [] }
            attachments.append(contentsOf: page.items)
            attachmentCursor = page.nextCursor
        } catch is CancellationError {
            return
        } catch {
            if attachmentLoad == load { self.error = directoryMessage(error) }
        }
    }

    private func loadAttachmentPage(_ entry: TraceEntry, cursor: UUID?, load: UUID) async throws -> DirectoryPage<TraceAttachment> {
        let deadline = ContinuousClock.now + .seconds(5)
        while attachmentLoad == load {
            try Task.checkCancellation()
            do {
                return try await client.entryAttachments(entry, cursor: cursor)
            } catch CoreClientError.busy where ContinuousClock.now < deadline {
                // A short request from the same window can take the full RPC read timeout.
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        throw CancellationError()
    }

    func add(_ url: URL, for entry: TraceEntry) async {
        guard stillShows(entry), !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        let id = nextAdd.flatMap { $0.url == url ? $0.id : nil } ?? UUID()
        nextAdd = (url, id)
        do {
            let item = try await client.addAttachment(entry, url: url, id: id)
            guard stillShows(entry) else { return }
            nextAdd = nil
            if !attachments.contains(where: { $0.id == item.id }) { attachments.append(item) }
        } catch {
            if stillShows(entry) { self.error = directoryMessage(error) }
        }
    }

    func save(_ item: TraceAttachment, to url: URL, for entry: TraceEntry) async {
        guard stillShows(entry), !busy, item.entryId == entry.id else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let path = try await client.saveAttachment(entry, item: item, url: url)
            if stillShows(entry) { savedFile = path }
        } catch {
            if stillShows(entry) { self.error = directoryMessage(error) }
        }
    }

    func remove(_ item: TraceAttachment, from entry: TraceEntry) async {
        guard stillShows(entry), !busy, item.entryId == entry.id else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await client.removeAttachment(entry, item: item)
            if stillShows(entry) { attachments.removeAll { $0.id == item.id } }
        } catch {
            if stillShows(entry) { self.error = directoryMessage(error) }
        }
    }

    func loadCatalog() async {
        guard let entry, !busy, !loadedCatalog || catalogPrivate != entry.isPrivate else { return }
        busy = true
        catalogError = nil
        defer { busy = false }
        do {
            let p = try await client.people(.init(includeArchived: true))
            let j = try await client.projects(.init(includeArchived: true))
            let e = try await client.relatedEntries(.init(isPrivate: entry.isPrivate))
            guard stillShows(entry) else { return }
            people = p.items
            peopleCursor = p.nextCursor
            projects = j.items
            projectCursor = j.nextCursor
            parents = e.items
            parentCursor = e.nextCursor
            loadedCatalog = true
            catalogPrivate = entry.isPrivate
        } catch is CancellationError {
            return
        } catch {
            if stillShows(entry) { catalogError = directoryMessage(error) }
        }
    }

    enum Catalog { case people, projects, parents }

    func more(_ catalog: Catalog) async {
        guard let entry, !busy else { return }
        busy = true
        catalogError = nil
        defer { busy = false }
        do {
            switch catalog {
            case .people:
                guard let peopleCursor else { return }
                let page = try await client.people(.init(includeArchived: true, cursor: peopleCursor))
                guard stillShows(entry) else { return }
                people.append(contentsOf: page.items)
                self.peopleCursor = page.nextCursor
            case .projects:
                guard let projectCursor else { return }
                let page = try await client.projects(.init(includeArchived: true, cursor: projectCursor))
                guard stillShows(entry) else { return }
                projects.append(contentsOf: page.items)
                self.projectCursor = page.nextCursor
            case .parents:
                guard let parentCursor else { return }
                let page = try await client.relatedEntries(.init(isPrivate: entry.isPrivate), cursor: parentCursor)
                guard stillShows(entry) else { return }
                parents.append(contentsOf: page.items)
                self.parentCursor = page.nextCursor
            }
        } catch {
            if stillShows(entry) { catalogError = directoryMessage(error) }
        }
    }

    private func stillShows(_ value: TraceEntry) -> Bool {
        entry?.id == value.id && entry?.isPrivate == value.isPrivate
    }
}
