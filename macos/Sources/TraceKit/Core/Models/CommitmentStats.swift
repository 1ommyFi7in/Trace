import Foundation

struct CommitmentStat: Decodable, Sendable {
    struct Completion: Decodable, Sendable {
        let ownerId: UUID?
        let dueAt: String?
    }

    let id: UUID
    let revision: Int64
    let postponements: Int
    let result: String?
    var completion: Completion?
}

private struct StatsRequest: Encodable, Sendable {
    let ids: [UUID]
}

private struct StatsResponse: Decodable, Sendable {
    let items: [CommitmentStat]
}

extension CoreClient {
    func commitmentStats(for entries: [TraceEntry]) async throws -> [UUID: CommitmentStat] {
        let batchSize = 64
        var output = [UUID: CommitmentStat]()
        for start in stride(from: 0, to: entries.count, by: batchSize) {
            try Task.checkCancellation()
            let batch = entries[start..<min(start + batchSize, entries.count)]
            guard batch.allSatisfy({ !$0.isPrivate && ($0.kind == "action" || $0.kind == "waiting") }) else {
                throw CoreClientError.protocolViolation
            }
            let request = StatsRequest(ids: batch.map(\.id))
            let page: StatsResponse = try await backgroundRequest("entries.commitmentStats", params: request)
            for item in page.items {
                guard item.postponements >= 0, output[item.id] == nil,
                      let entry = batch.first(where: { $0.id == item.id }),
                      entry.doneAt != nil || (item.result == nil && item.completion == nil),
                      item.completion?.dueAt.map({ focusDate($0) != nil }) != false
                else { throw CoreClientError.protocolViolation }
                output[item.id] = item
            }
            guard batch.allSatisfy({ output[$0.id]?.revision == $0.revision }) else {
                throw CoreProblem(code: "CONFLICT", message: "Договорённости изменились. Обновите данные.", retryable: true)
            }
        }
        return output
    }
}
