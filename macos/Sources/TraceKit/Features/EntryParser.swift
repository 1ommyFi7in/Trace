import Foundation
import Observation

@MainActor @Observable
final class EntryParser {
    private let fetch: @Sendable (EntryParseParams) async throws -> EntrySuggestion
    private let debounce: Duration
    private var source = CaptureDraft()
    private var scope: SharedSearchScope?
    private(set) var timeZone = TimeZone.autoupdatingCurrent.identifier
    private(set) var generation = 0
    private(set) var suggestion: EntrySuggestion?
    private(set) var failed = false

    init(debounce: Duration = .milliseconds(350),
         fetch: @escaping @Sendable (EntryParseParams) async throws -> EntrySuggestion) {
        self.debounce = debounce
        self.fetch = fetch
    }

    func update(_ draft: CaptureDraft, scope: SharedSearchScope?, timeZone: String) {
        guard !draft.body.utf8.elementsEqual(source.body.utf8) || source.isPrivate != draft.isPrivate ||
                self.scope != scope || self.timeZone != timeZone else { return }
        source = CaptureDraft(body: draft.body, isPrivate: draft.isPrivate)
        self.scope = scope
        self.timeZone = timeZone
        invalidate()
    }

    func invalidate() {
        generation += 1
        suggestion = nil
        failed = false
    }

    func parse() async {
        guard scope != nil, source.isValid, suggestion == nil else { return }
        let current = generation
        do { try await Task.sleep(for: debounce) } catch { return }
        let deadline = ContinuousClock.now + .seconds(2)
        while generation == current && !Task.isCancelled {
            let params = EntryParseParams(body: source.canonicalBody, timeZone: timeZone)
            do {
                // Cancelling a running request would terminate the helper and interrupt queued writes.
                let result = try await Task.detached(priority: .utility) { [fetch] in
                    try await fetch(params)
                }.value
                guard generation == current, !Task.isCancelled else { return }
                suggestion = result
                return
            } catch CoreClientError.busy where ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            } catch {
                if generation == current && !Task.isCancelled { failed = true }
                return
            }
        }
    }
}
