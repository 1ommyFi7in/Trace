import Foundation
import Observation

enum CommitmentSide: String, CaseIterable {
    case all = "Все"
    case mine = "На мне"
    case delegated = "Поручено"
}

struct Commitment: Identifiable, Sendable {
    let entry: TraceEntry
    let due: Date?
    let followUp: Date?
    let completed: Date?
    var id: UUID { entry.id }
    var nextDate: Date { min(due ?? .distantFuture, followUp ?? .distantFuture) }
    var status: InboxStatus { completed == nil ? .open : .completed }
    var side: CommitmentSide { entry.ownerId == nil ? .mine : .delegated }

    init(_ entry: TraceEntry) throws {
        self.entry = entry
        due = focusDate(entry.dueAt)
        followUp = focusDate(entry.followUpAt)
        completed = focusDate(entry.doneAt)
        guard !entry.isPrivate, FocusCompletedKind(rawValue: entry.kind) != nil,
              entry.dueAt == nil || due != nil, entry.followUpAt == nil || followUp != nil,
              entry.doneAt == nil || completed != nil else { throw CoreClientError.protocolViolation }
    }

    static func ordered(_ left: Self, _ right: Self) -> Bool {
        if left.completed != right.completed {
            return (left.completed ?? .distantFuture) > (right.completed ?? .distantFuture)
        }
        if left.nextDate != right.nextDate { return left.nextDate < right.nextDate }
        return left.id.uuidString < right.id.uuidString
    }
}

struct CommitmentSnapshot: Sendable {
    private(set) var rows: [Commitment]
    let people: [UUID: String]
    let projects: [UUID: String]
    let personIDs: [UUID]
    let personID: UUID?

    init(entries: [TraceEntry], people: [TracePerson], projects: [TraceProject], personID: UUID?) throws {
        self.personID = personID
        rows = try entries.map(Commitment.init).sorted(by: Commitment.ordered)
        let names = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.pickerLabel(in: people)) })
        self.people = names
        self.projects = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.pickerLabel(in: projects)) })
        personIDs = people.map(\.id)
    }

    func owner(_ id: UUID?) -> String {
        guard let id else { return "На мне" }
        return people[id] ?? "Человек · " + id.uuidString.suffix(8)
    }

    mutating func update(_ item: Commitment) {
        rows.removeAll { $0.id == item.id }
        rows.append(item)
        rows.sort(by: Commitment.ordered)
    }
}

@MainActor @Observable
final class CommitmentModel {
    private(set) var snapshot: CommitmentSnapshot?
    private(set) var selected: Commitment?
    private(set) var source: TraceEntry?
    private(set) var events: [CommitmentEvent] = []
    private(set) var cursor: String?
    private(set) var loading = false
    private(set) var saving = false
    private(set) var error: String?
    private(set) var sourceError: String?
    private(set) var version = 0
    var status: InboxStatus = .open
    var side: CommitmentSide = .all
    var personID: UUID?
    var result = ""
    var busy: Bool { loading || saving }

    func show(_ item: Commitment?) {
        selected = item
        source = nil
        sourceError = nil
        events = []
        cursor = nil
        result = ""
        error = nil
        refresh()
    }

    func refresh() {
        version += 1
        loading = true
    }

    func load(_ client: CoreClient, more: Bool = false) async {
        let start = version
        loading = true
        error = nil
        defer { if start == version { loading = false } }
        do {
            guard let selected else {
                let fresh = try await client.commitmentSnapshot(personID: personID)
                guard start == version, !Task.isCancelled else { return }
                snapshot = fresh
                if let personID, !fresh.personIDs.contains(personID) { self.personID = nil }
                return
            }
            if !more {
                events = []
                cursor = nil
                source = nil
                sourceError = nil
                let current = try await client.readEntry(id: selected.id, isPrivate: false)
                guard start == version, !Task.isCancelled else { return }
                guard current.id == selected.id else { throw CoreClientError.protocolViolation }
                try update(current)
                if let parent = current.parentId {
                    do {
                        let linked = try await client.readEntry(id: parent, isPrivate: false)
                        guard start == version, !Task.isCancelled else { return }
                        guard linked.id == parent, !linked.isPrivate else { throw CoreClientError.protocolViolation }
                        source = linked
                    } catch {
                        guard start == version, !Task.isCancelled else { return }
                        sourceError = directoryMessage(error)
                    }
                }
            }
            let page = try await client.commitmentHistory(id: selected.id, cursor: cursor)
            guard start == version, !Task.isCancelled else { return }
            if let last = events.last, let first = page.items.first, first.revision >= last.revision {
                throw CoreClientError.protocolViolation
            }
            events += page.items
            cursor = page.nextCursor
        } catch {
            guard start == version, !Task.isCancelled else { return }
            if (error as? CoreProblem)?.code == "NOT_FOUND" {
                self.selected = nil
                snapshot = nil
                source = nil
                events = []
                result = ""
            }
            self.error = directoryMessage(error)
        }
    }

    func changeStatus(_ focus: FocusModel) async -> Bool {
        guard let selected, !busy else { return false }
        let start = version
        saving = true
        error = nil
        defer { saving = false }
        do {
            let updated = try await selected.status == .open
                ? focus.client.completeCommitment(selected.entry, result: result)
                : focus.client.markEntry(selected.entry, completed: false)
            guard start == version, !Task.isCancelled else { return false }
            guard updated.id == selected.id, (updated.doneAt != nil) == (selected.status == .open)
            else { throw CoreClientError.protocolViolation }
            try update(updated)
            result = ""
            focus.onMutation?()
            refresh()
            return true
        } catch {
            if start == version { self.error = directoryMessage(error) }
            return false
        }
    }

    private func update(_ entry: TraceEntry) throws {
        let current = try Commitment(entry)
        selected = current
        status = current.status
        snapshot?.update(current)
    }
}
