import Foundation
import Observation

private struct OfflineBook: Codable, Equatable {
    var scope: ReminderScope?
    var items: [OfflineItem] = []
    var lastSync: Date?
    var paused = false
}

private enum OfflineError: LocalizedError {
    case storage, invalid, stale, scope
    var errorDescription: String? {
        switch self {
        case .storage: "Не удалось сохранить офлайн-копию. Проверьте права и свободное место."
        case .invalid: "Укажите текст до 16 КиБ без нулевых символов."
        case .stale: "Запись изменилась. Выберите её заново или сохраните отдельную копию."
        case .scope: "База сменилась. Локальные изменения остались в исходном пространстве."
        }
    }
}

@MainActor @Observable
final class OfflineWorkspace {
    var presented = false
    // Keep an unsaved editor in its source book even if PostgreSQL comes back on a new database.
    @ObservationIgnored var editingDraft = false {
        didSet { if !editingDraft && oldValue { connect(connectedScope) } }
    }
    var scope: ReminderScope? { book.scope }
    private(set) var isSyncing = false
    private(set) var message: String?
    private(set) var storageError: String?
    private(set) var connectedScope: ReminderScope?
    private let profile: String
    private let store: ScopedLocalStore<OfflineBook>?
    private var books: [OfflineBook] = []
    @ObservationIgnored var onChange: (() -> Void)?

    // The first book is the last selected database. Keep pending edits in other databases
    // isolated, even after a restore replaced the database within the same workspace.
    private var book: OfflineBook { books.first ?? OfflineBook() }
    var items: [OfflineItem] { book.items }
    var hasScope: Bool { book.scope != nil }
    var needsBinding: Bool { isConnected && !hasScope && !items.isEmpty }
    var isConnected: Bool { connectedScope != nil }
    var isPaused: Bool { book.paused }
    var lastSync: Date? { book.lastSync }
    var pendingCount: Int { items.lazy.filter(\.pending).count }
    var conflictCount: Int { items.lazy.filter { $0.conflict != nil }.count }
    var enabled: Bool { store != nil }
    var otherPendingCount: Int { books.dropFirst().reduce(0) { $0 + $1.items.count } }

    init(profile: String, directory: URL?) {
        self.profile = profile
        store = directory.map { directory in
            ScopedLocalStore(directory: directory, key: "offline-v1:" + profile) { (books: [OfflineBook]) in
                Set(books.map(\.scope)).count == books.count && books.allSatisfy { book in
                    (book.scope == nil || book.scope?.profile == profile) &&
                    Set(book.items.map(\.id)).count == book.items.count &&
                    book.items.allSatisfy { item in
                        ["inbox", "action", "waiting", "meeting", "decision", "risk"].contains(item.kind) &&
                        item.values.valid && ((item.revision == 0 && item.base == nil &&
                            ["action", "inbox"].contains(item.kind)) ||
                            (book.scope != nil && item.revision > 0 && item.base?.valid == true))
                    }
                }
            }
        }
        do { books = try store?.load() ?? [] }
        catch { storageError = "Не удалось открыть локальную копию. Исходный файл сохранён." }
    }

    private func persist(_ next: [OfflineBook]) throws {
        guard let store else { throw OfflineError.storage }
        do {
            try store.save(next, replacing: books)
            books = next
            storageError = nil
        } catch {
            storageError = "Копия недоступна или изменена в другом окне. Сохраните текст и переоткройте Trace."
            throw OfflineError.storage
        }
    }

    private func replace(_ value: OfflineBook) throws {
        try persist([value] + books.dropFirst())
    }

    // An upgrade first launched without Docker has its own new scope.
    // Only migrate an old journal once the helper has verified and merged
    // the exact original peer. Leave every unrelated book untouched.
    func recover(from peer: ReminderScope, into local: ReminderScope) {
        guard peer.profile == profile, local.profile == profile, peer != local,
              !editingDraft, !isSyncing, let source = books.first(where: { $0.scope == peer }),
              source.items.contains(where: \.pending),
              !books.contains(where: { $0.scope == local && $0.items.contains(where: \.pending) }) else { return }
        var migrated = source
        migrated.items.removeAll { !$0.pending }
        migrated.scope = local
        migrated.lastSync = nil
        do {
            try persist([migrated] + books.filter { $0.scope != peer && $0.scope != local })
        } catch { return }
        connectedScope = local
    }

    func connect(_ scope: ReminderScope?) {
        guard enabled, let scope, scope.profile == profile, !scope.database.isEmpty else {
            connectedScope = nil
            return
        }
        if book.scope != scope && (hasScope || items.isEmpty) && !editingDraft {
            var next = books.first { $0.scope == scope } ?? OfflineBook(scope: scope)
            let previous = books.filter { $0.scope != scope }.compactMap { old -> OfflineBook? in
                var old = old
                old.items.removeAll { !$0.pending }
                return old.items.isEmpty ? nil : old
            }
            next.lastSync = nil
            do { try persist([next] + previous) }
            catch { connectedScope = nil; return }
            message = previous.isEmpty ? nil : "В другой базе остались правки. Они будут доступны при возврате к ней."
        }
        connectedScope = scope
    }

    func bind(to scope: ReminderScope) throws {
        guard needsBinding, !isSyncing, scope == connectedScope else { throw OfflineError.scope }
        var bound = book
        bound.scope = scope
        bound.paused = false
        try replace(bound)
    }

    func pause() {
        guard !isSyncing else { return }
        var next = book
        next.paused = true
        do {
            try replace(next)
            message = "Изменения сохраняются только на этом Mac до следующей синхронизации."
        } catch { message = error.localizedDescription }
    }

    @discardableResult
    func save(id: UUID?, kind: String, values: OfflineValues, in scope: ReminderScope?) throws -> UUID {
        guard scope == book.scope else { throw OfflineError.scope }
        guard !isSyncing else { throw CoreClientError.busy }
        var values = values
        values.body = TraceMarkdown.canonicalSource(values.body)
        // The wire representation is millisecond precision. Compare the same value after a retry.
        if let raw = LinkedEntryCreation.dateString(values.dueAt) {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = formatter.date(from: raw) else { throw OfflineError.invalid }
            values.dueAt = date
        }
        guard values.valid else { throw OfflineError.invalid }
        var next = book
        var item: OfflineItem
        if let id {
            guard let index = next.items.firstIndex(where: { $0.id == id && $0.kind == kind && $0.conflict == nil })
            else { throw OfflineError.stale }
            item = next.items.remove(at: index)
            item.values = values
        } else {
            guard kind == "inbox" || kind == "action" else { throw OfflineError.invalid }
            item = OfflineItem(kind: kind, values: values)
        }
        next.items.insert(item, at: 0)
        try replace(next)
        message = "Сохранено на этом Mac."
        onChange?()
        return item.id
    }

    func resolve(id: UUID, choice: OfflineChoice) throws -> UUID? {
        guard !isSyncing else { throw CoreClientError.busy }
        var next = book
        guard let index = next.items.firstIndex(where: { $0.id == id }),
              let conflict = next.items[index].conflict else { throw OfflineError.stale }
        var local = next.items.remove(at: index)
        var selected: UUID?
        if let remote = conflict.remote {
            if choice == .local, let base = local.base {
                // A conflict in one field must not undo an independent server edit.
                if local.values.dueAt == base.dueAt { local.values.dueAt = remote.dueAt }
                if local.values.completed == base.completed { local.values.completed = remote.completed }
                if let text = OfflineValues.mergeText(base.body, local.values.body, remote.body) {
                    local.values.body = text
                }
            }
            local.attempted = nil
            local.revision = conflict.revision
            local.base = remote
            local.conflict = nil
            var restored = local
            if choice != .local { restored.values = remote }
            next.items.insert(restored, at: index)
            selected = id
        } else if choice == .local {
            throw OfflineError.stale
        }
        if choice == .copy {
            let copy = OfflineItem(kind: "inbox", values: local.values)
            next.items.insert(copy, at: 0)
            selected = copy.id
        }
        try replace(next)
        message = "Выбор сохранён на этом Mac."
        onChange?()
        return selected
    }

    private func checkpoint(_ item: OfflineItem) throws {
        var next = book
        guard let i = next.items.firstIndex(where: { $0.id == item.id }) else { throw OfflineError.stale }
        next.items[i] = item
        try replace(next)
    }

    /// A failed read of any page leaves the previous complete snapshot and journal intact.
    func sync(client: CoreClient, explicit: Bool = false, journalOnly: Bool = false) async -> Bool {
        guard !isSyncing, let scope = connectedScope, book.scope == scope,
              explicit || !isPaused, storageError == nil else { return false }
        isSyncing = true
        defer { isSyncing = false }
        var wrote = false
        do {
            if isPaused {
                var next = book
                next.paused = false
                try replace(next)
            }
            let entries = try await snapshot(client, scope: scope)
            var remaining = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            var merged: [OfflineItem] = []
            var deferred = false
            for row in items where row.pending {
                let current = remaining.removeValue(forKey: row.id)
                guard var item = try row.merging(current.map(OfflineItem.init)) else { continue }
                if item.pending && item.conflict == nil {
                    try verify(scope)
                    item.attempted = item.values
                    try checkpoint(item)
                    let operation = OfflineApply(scope: scope, item: item, originalDate: current?.dueAt)
                    do {
                        let saved: TraceEntry = try await client.request("offline.apply", params: operation)
                        try verify(scope)
                        guard saved.id == item.id, saved.kind == item.kind, saved.revision > item.revision
                        else { throw CoreClientError.protocolViolation }
                        item = try OfflineItem(saved)
                        wrote = true
                        try checkpoint(item)
                    } catch let problem as CoreProblem where ["CONFLICT", "NOT_FOUND", "VALIDATION"].contains(problem.code) {
                        // Never advance the local base to a version we could not commit.
                        item = row
                        if current == nil && problem.code == "CONFLICT" {
                            item.conflict = OfflineConflict(remote: nil, revision: 0)
                        } else {
                            deferred = true
                        }
                        try checkpoint(item)
                    }
                }
                merged.append(item)
            }
            for entry in entries where remaining[entry.id] != nil {
                merged.append(try OfflineItem(entry))
            }
            try verify(scope)
            var next = book
            next.items = journalOnly ? merged.filter(\.pending) : merged
            if next.items != book.items || explicit || lastSync.map({ Date().timeIntervalSince($0) >= 120 }) != false {
                next.lastSync = Date()
                try replace(next)
            }
            if deferred {
                message = "Часть записей изменилась во время обмена. Правки на Mac сохранены. Повторите синхронизацию."
            } else if conflictCount > 0 {
                message = "Есть расхождения. Сравните версии в разделе «Конфликты»."
            } else {
                message = "Синхронизация завершена. Личные записи не копируются."
            }
        } catch CoreClientError.busy {
            message = "База занята. Правки на Mac сохранены, обмен повторится автоматически."
        } catch {
            if (error as? CoreProblem)?.code == "DB_UNAVAILABLE" { connectedScope = nil }
            message = "Обмен прерван. Локальные правки сохранены. Проверьте подключение и повторите синхронизацию."
        }
        return wrote
    }

    private func verify(_ scope: ReminderScope) throws {
        try Task.checkCancellation()
        guard scope == connectedScope, scope == book.scope else { throw OfflineError.scope }
    }

    private func snapshot(_ client: CoreClient, scope: ReminderScope) async throws -> [TraceEntry] {
        var entries: [TraceEntry] = []
        var ids = Set<UUID>()
        var cursor: String?
        repeat {
            try verify(scope)
            let page = try await client.meetingHistoryPage(.init(isPrivate: false), cursor: cursor)
            try verify(scope)
            guard page.items.allSatisfy({ !$0.isPrivate && ids.insert($0.id).inserted }),
                  page.nextCursor == nil || !page.items.isEmpty else { throw CoreClientError.protocolViolation }
            entries.append(contentsOf: page.items)
            cursor = page.nextCursor
        } while cursor != nil
        let actual = try await client.reminderHealth()
        guard actual.connected, actual.workspace == scope.workspace, actual.profile == scope.profile,
              actual.database == scope.database, actual.schema == 3 else { throw OfflineError.scope }
        return entries
    }
}
