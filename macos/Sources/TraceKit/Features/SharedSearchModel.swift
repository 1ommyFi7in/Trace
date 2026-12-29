import Foundation
import Observation

struct SharedSearchItem: Decodable, Hashable, Sendable {
    enum Kind: String, Decodable, Hashable, Sendable {
        case person, project, entry
    }

    struct Key: Hashable, Sendable {
        let type: Kind
        let id: UUID
    }

    struct Preview: Decodable, Hashable, Sendable {
        struct Link: Decodable, Hashable, Sendable {
            let id: UUID
            let type: Kind
            let title: String
        }

        let text: String
        let related: [Link]
    }

    let id: UUID
    let type: Kind
    let title: String
    let subtitle: String
    let kind: String?
    let completed: Bool
    let preview: Preview?

    init(id: UUID, type: Kind, title: String, subtitle: String, kind: String?, completed: Bool,
         preview: Preview? = nil) {
        self.id = id
        self.type = type
        self.title = title
        self.subtitle = subtitle
        self.kind = kind
        self.completed = completed
        self.preview = preview
    }

    var key: Key { Key(type: type, id: id) }

    var linkedCards: [Self] {
        var seen = Set([key])
        return (preview?.related ?? []).compactMap { link in
            guard link.type != .entry, seen.insert(Key(type: link.type, id: link.id)).inserted else { return nil }
            return Self(id: link.id, type: link.type, title: link.title, subtitle: "", kind: nil, completed: false)
        }
    }
}

struct SharedSearchPage: Decodable, Sendable {
    let items: [SharedSearchItem]
    let nextCursor: String?
}

struct SharedSearchScope: Equatable {
    let workspace: UUID
    let database: String?
}

private struct SharedSearchParams: Encodable, Sendable {
    let query: String
    let cursor: String?
    let preview: Bool?
}

extension CoreClient {
    func sharedSearch(_ query: String, cursor: String?, preview: Bool) async throws -> SharedSearchPage {
        let params = SharedSearchParams(query: query, cursor: cursor, preview: preview ? true : nil)
        do {
            return try await sharedSearchRequest(params)
        } catch let problem as CoreProblem where problem.code == "VALIDATION" && preview && cursor == nil {
            // Older helpers accept the original parameters only. A stale cursor
            // still follows the normal restart path.
            return try await sharedSearchRequest(SharedSearchParams(query: query, cursor: nil, preview: nil))
        }
    }
}

@MainActor @Observable
final class SharedSearchModel {
    private struct Request {
        let generation: Int
        let query: String
        let cursor: String?
        let preview: Bool
    }

    private let fetch: @Sendable (String, String?, Bool) async throws -> SharedSearchPage
    private let debounce: Duration
    private var generation = 0
    private var delay: Task<Void, Never>?
    private var pending: Request?
    private var reading = false

    private(set) var query = ""
    private(set) var scope: SharedSearchScope?
    private(set) var items: [SharedSearchItem] = []
    private(set) var nextCursor: String?
    private(set) var loading = false
    private(set) var error: String?
    private(set) var unsupported = false
    private var restartOnRetry = false

    var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var queryTooLong: Bool { trimmedQuery.unicodeScalars.count > 160 }

    init(client: CoreClient) {
        self.fetch = { try await client.sharedSearch($0, cursor: $1, preview: $2) }
        self.debounce = .milliseconds(250)
    }

    init(debounce: Duration, fetch: @escaping @Sendable (String, String?) async throws -> SharedSearchPage) {
        self.fetch = { query, cursor, _ in try await fetch(query, cursor) }
        self.debounce = debounce
    }

    func setScope(_ scope: SharedSearchScope?) {
        guard scope != self.scope else { return }
        self.scope = scope
        unsupported = false
        reset()
    }

    func reset() {
        query = ""
        invalidate()
    }

    func update(_ value: String) {
        guard value != query else { return }
        query = value
        invalidate()
        guard accepts(value) else { return }
        let request = Request(generation: generation, query: trimmedQuery, cursor: nil, preview: true)
        let debounce = debounce
        loading = true
        delay = Task { [weak self] in
            do { try await Task.sleep(for: debounce) } catch { return }
            self?.enqueue(request)
        }
    }

    func accepts(_ value: String) -> Bool {
        guard scope != nil, !unsupported else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.unicodeScalars.count <= 160 && !trimmed.utf8.contains(0)
    }

    func more() {
        guard let nextCursor, !loading else { return }
        enqueuePage(cursor: nextCursor)
    }

    func retry() {
        guard !loading, !unsupported, scope != nil else { return }
        guard !trimmedQuery.isEmpty, !queryTooLong else { return }
        if restartOnRetry { invalidate() }
        enqueuePage(cursor: nextCursor)
    }

    private func enqueuePage(cursor: String?) {
        enqueue(Request(generation: generation, query: trimmedQuery, cursor: cursor,
                        preview: cursor == nil || items.first?.preview != nil))
    }

    private func invalidate() {
        generation += 1
        delay?.cancel()
        delay = nil
        pending = nil
        items = []
        nextCursor = nil
        loading = false
        error = nil
        restartOnRetry = false
    }

    private func enqueue(_ request: Request) {
        guard request.generation == generation else { return }
        pending = request
        loading = true
        error = nil
        guard !reading else { return }
        reading = true
        Task { [weak self] in await self?.drain() }
    }

    private func drain() async {
        defer { reading = false }
        while let request = pending {
            pending = nil
            await run(request)
        }
    }

    private func run(_ request: Request) async {
        let deadline = ContinuousClock.now + .seconds(2)
        defer {
            if request.generation == generation { loading = false }
        }
        while request.generation == generation {
            do {
                let page = try await fetch(request.query, request.cursor, request.preview)
                guard request.generation == generation else { return }
                var seen = Set(items.map(\.key))
                items += page.items.filter { seen.insert($0.key).inserted }
                nextCursor = page.nextCursor
                return
            } catch CoreClientError.busy where ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(150))
            } catch {
                guard request.generation == generation else { return }
                unsupported = (error as? CoreProblem)?.code == "UNKNOWN_METHOD"
                if request.cursor != nil, (error as? CoreProblem)?.code == "VALIDATION" {
                    restartOnRetry = true
                    nextCursor = nil
                    self.error = "Срок действия страницы истёк. Начните поиск заново."
                } else if !unsupported {
                    self.error = "Не удалось загрузить результаты. Повторите поиск."
                }
                return
            }
        }
    }
}
