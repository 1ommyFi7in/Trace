import Foundation
import Observation

struct OverviewPriority: Identifiable {
    let entry: TraceEntry
    let group: FocusGroup
    var id: UUID { entry.id }
}

enum OverviewFeed<Item> {
    case loading
    case ready([Item])
    case failed(String)
}

@MainActor @Observable
final class OverviewModel {
    private let client: CoreClient
    private var generation = 0
    private var visible = false
    private(set) var refreshing = false
    private(set) var priorities = OverviewFeed<OverviewPriority>.loading
    private(set) var recent = OverviewFeed<TraceEntry>.loading

    init(client: CoreClient) { self.client = client }

    func show(timeZone: String) {
        visible = true
        refresh(timeZone: timeZone)
    }

    func hide() {
        visible = false
        generation += 1
        refreshing = false
        priorities = .loading
        recent = .loading
    }

    func reset() { hide() }

    func refresh(timeZone: String) {
        guard visible, !refreshing else { return }
        let epoch = generation
        refreshing = true
        Task { [weak self] in
            await self?.load(timeZone: timeZone, epoch: epoch)
        }
    }

    private func load(timeZone: String, epoch: Int) async {
        defer {
            if generation == epoch { refreshing = false }
        }
        let focus = await feed(epoch: epoch) {
            let page = try await self.client.overviewPriorities(timeZone: timeZone)
            return Self.priorities(in: page)
        }
        guard current(epoch) else { return }
        priorities = focus

        let notes = await feed(epoch: epoch) {
            Self.publicEntries(try await self.client.overviewRecent().items)
        }
        if current(epoch) { recent = notes }
    }

    private func feed<Item>(epoch: Int, fetch: () async throws -> [Item]) async -> OverviewFeed<Item> {
        let deadline = ContinuousClock.now + .seconds(2)
        while current(epoch) {
            do { return .ready(try await fetch()) }
            catch CoreClientError.busy {
                if ContinuousClock.now >= deadline {
                    return .failed("Trace выполняет другое действие. Попробуйте ещё раз.")
                }
                try? await Task.sleep(for: .milliseconds(150))
            } catch {
                return .failed("Не удалось загрузить записи. Проверьте подключение и повторите.")
            }
        }
        return .loading
    }

    private func current(_ epoch: Int) -> Bool { visible && generation == epoch }

    static func publicEntries(_ items: [TraceEntry]) -> [TraceEntry] {
        items.filter { !$0.isPrivate }
    }

    static func priorities(in page: FocusPage) -> [OverviewPriority] {
        var seen = Set<UUID>()
        return Array([FocusGroup.overdue, .today, .followUp].flatMap { group in
            publicEntries(page[group]).filter { $0.doneAt == nil && seen.insert($0.id).inserted }
                .map { OverviewPriority(entry: $0, group: group) }
        }.prefix(4))
    }
}
