import Foundation

struct ProjectSummary: Decodable, Sendable {
    struct Meeting: Decodable, Sendable {
        let id: UUID
        let title: String
        let at: String
    }

    struct Item: Decodable, Identifiable, Sendable {
        let id: UUID
        let kind: String
        let title: String
        let ownerId: UUID?
        let ownerName: String?
        let dueAt: String?
        let followUpAt: String?
    }

    let projectId: UUID
    let asOf: String
    let openActions: Int
    let openWaiting: Int
    let overdue: Int
    let nextMeeting: Meeting?
    let items: [Item]
}

extension CoreClient {
    func projectSummary(id: UUID) async throws -> ProjectSummary {
        let summary: ProjectSummary = try await request("projects.summary", params: DirectoryID(id: id))
        guard summary.projectId == id else { throw CoreClientError.protocolViolation }
        return summary
    }
}
