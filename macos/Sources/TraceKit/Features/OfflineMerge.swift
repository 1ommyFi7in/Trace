import Foundation

/// Only these fields can be edited offline. Links, attendees, attachments and results stay in PostgreSQL.
struct OfflineValues: Codable, Equatable, Sendable {
    var body: String = ""
    var dueAt: Date?
    var completed = false

    var valid: Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            body.utf8.count <= 16 * 1024 && !body.utf8.contains(0)
    }

    /// Compose two non-overlapping edits of whole Markdown lines. On an ambiguous boundary
    /// (for example two insertions in the same gap) leave both versions for review.
    static func mergeText(_ base: String, _ local: String, _ remote: String) -> String? {
        if local == base { return remote }
        if remote == base || local == remote { return local }
        let lines = base.components(separatedBy: "\n")
        func edit(_ text: String) -> (range: Range<Int>, replacement: ArraySlice<String>) {
            let next = text.components(separatedBy: "\n")
            let limit = min(lines.count, next.count)
            var prefix = 0, suffix = 0
            while prefix < limit && lines[prefix] == next[prefix] { prefix += 1 }
            while prefix + suffix < limit && lines[lines.count - suffix - 1] == next[next.count - suffix - 1] {
                suffix += 1
            }
            return (prefix..<(lines.count - suffix), next[prefix..<(next.count - suffix)])
        }
        let a = edit(local), b = edit(remote)
        let (first, last) = a.range.lowerBound <= b.range.lowerBound ? (a, b) : (b, a)
        guard first.range.upperBound < last.range.lowerBound ||
              (first.range.upperBound == last.range.lowerBound && !first.range.isEmpty && !last.range.isEmpty)
        else { return nil }
        var result = lines
        result.replaceSubrange(last.range, with: last.replacement)
        result.replaceSubrange(first.range, with: first.replacement)
        let merged = result.joined(separator: "\n")
        return OfflineValues(body: merged).valid ? merged : nil
    }
}

enum OfflineChoice { case local, remote, copy }

struct OfflineConflict: Codable, Equatable, Sendable {
    let remote: OfflineValues?
    let revision: Int64
}

struct OfflineItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let kind: String
    var revision: Int64
    var values: OfflineValues
    var base: OfflineValues?
    var conflict: OfflineConflict?
    // Last payload persisted before sending. A missing reply does not imply a rollback.
    var attempted: OfflineValues?
    var pending: Bool { base != values || conflict != nil || attempted != nil }

    init(id: UUID = UUID(), kind: String, values: OfflineValues) {
        self.id = id
        self.kind = kind
        self.values = values
        self.revision = 0
    }

    init(_ entry: TraceEntry) throws {
        guard !entry.isPrivate, entry.revision > 0 else { throw CoreClientError.protocolViolation }
        var due: Date?
        if let raw = entry.dueAt {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            due = iso.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
            guard due != nil else { throw CoreClientError.protocolViolation }
        }
        self.init(id: entry.id, kind: entry.kind,
                  values: OfflineValues(body: entry.body, dueAt: due, completed: entry.doneAt != nil))
        revision = entry.revision
        base = values
    }

    /// An absent or newly private original must never be recreated under its old UUID.
    func merging(_ online: OfflineItem?) -> OfflineItem? {
        guard pending else { return online }
        var result = self
        guard let online else {
            if base != nil { result.conflict = OfflineConflict(remote: nil, revision: 0) }
            return result
        }
        guard kind == online.kind, id == online.id, online.revision >= revision else {
            result.conflict = OfflineConflict(remote: nil, revision: 0)
            return result
        }
        let remote = online.values
        if values == remote { return online }
        if let attempted, online.revision > revision {
            // If the reply was lost, replay only edits made AFTER that payload. A later
            // revision may have deliberately reverted the write, even back to base.
            guard attempted == remote else {
                result.conflict = OfflineConflict(remote: remote, revision: online.revision)
                return result
            }
            result.base = remote
            result.revision = online.revision
            result.attempted = nil
            result.conflict = nil
            return result
        }
        guard let base, online.revision != revision || remote == base else {
            result.conflict = OfflineConflict(remote: nil, revision: 0)
            return result
        }
        let text = OfflineValues.mergeText(base.body, values.body, remote.body)
        let competingDates = values.dueAt != base.dueAt && remote.dueAt != base.dueAt && values.dueAt != remote.dueAt
        guard let text, !competingDates else {
            result.conflict = OfflineConflict(remote: remote, revision: online.revision)
            return result
        }
        result.values = OfflineValues(body: text, dueAt: values.dueAt == base.dueAt ? remote.dueAt : values.dueAt,
                                      completed: values.completed == base.completed ? remote.completed : values.completed)
        result.base = remote
        result.revision = online.revision
        result.attempted = nil
        result.conflict = nil
        return result
    }
}

struct OfflineApply: Encodable, Sendable {
    let scope: ReminderScope
    let item: OfflineItem
    let originalDate: String?

    enum CodingKeys: String, CodingKey {
        case workspace, database, id, expectedRevision, kind, body, dueAt, completed
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(scope.workspace, forKey: .workspace)
        try c.encode(scope.database, forKey: .database)
        try c.encode(item.id, forKey: .id)
        try c.encode(item.revision, forKey: .expectedRevision)
        try c.encode(item.kind, forKey: .kind)
        try c.encode(item.values.body, forKey: .body)
        // Do not round a server timestamp when only the text or completion changed.
        let due = item.base?.dueAt == item.values.dueAt ? originalDate : LinkedEntryCreation.dateString(item.values.dueAt)
        try c.encode(due, forKey: .dueAt)
        try c.encode(item.values.completed, forKey: .completed)
    }
}
