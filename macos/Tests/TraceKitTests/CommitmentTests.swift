import Foundation
import XCTest
@testable import TraceKit

final class CommitmentTests: XCTestCase {
    private func entry(kind: String = "action", due: String? = nil, follow: String? = nil,
                       owner: UUID? = nil, done: String? = nil, isPrivate: Bool = false) -> TraceEntry {
        TraceEntry(id: UUID(), kind: kind, body: "Проверить прототип", projectId: nil, ownerId: owner,
                   parentId: nil, participants: [], dueAt: due, followUpAt: follow, doneAt: done,
                   createdAt: "2027-03-01T09:00:00Z", updatedAt: "2027-03-01T09:00:00Z",
                   revision: 4, isPrivate: isPrivate, goalResult: nil)
    }

    func testListSortsByNextContactOrDeadlineThenUndatedAndNewestCompletion() throws {
        let late = "2027-03-01T09:00:00Z"
        let future = "2027-03-19T09:00:00Z"
        let owner = UUID()
        let call = entry(kind: "waiting", due: future, follow: late, owner: owner)
        let mine = entry(due: future)
        let undated = entry()
        let done = entry(done: future)
        let old = entry(done: late)
        let snapshot = try CommitmentSnapshot(entries: [undated, old, done, mine, call], people: [],
                                              projects: [], personID: nil)
        XCTAssertEqual(snapshot.rows.map(\.id), [call.id, mine.id, undated.id, done.id, old.id])
        XCTAssertEqual(snapshot.rows.map(\.side), [.delegated, .mine, .mine, .mine, .mine])
        XCTAssertThrowsError(try Commitment(entry(isPrivate: true)))
        XCTAssertThrowsError(try Commitment(entry(kind: "meeting")))
    }

    func testCompletionUsesExpectedRevisionAndOptionalUnicodeMarkdown() throws {
        let item = entry()
        let blank = try CommitmentCompletion(entry: item, result: "\n ")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(blank)) as? [String: Any])
        XCTAssertNil(object["result"])
        XCTAssertEqual(object["expectedRevision"] as? Int, 4)
        let result = String(repeating: "🙂", count: 2_000)
        XCTAssertEqual(try CommitmentCompletion(entry: item, result: result).result, result)
        XCTAssertThrowsError(try CommitmentCompletion(entry: item, result: result + "\u{301}"))
        XCTAssertThrowsError(try CommitmentCompletion(entry: entry(isPrivate: true), result: "Текст"))
    }

    func testHistoryRetainsPreviousDeadlineAndCompletionResult() throws {
        let json = """
        {"items":[{"revision":7,"at":"2027-03-20T08:03:00Z","event":"completed","result":"**Готово**"},
        {"revision":6,"at":"2027-03-18T08:00:00Z","event":"changed",
        "fromDueAt":"2027-03-18T08:00:00Z","dueAt":"2027-03-20T08:00:00Z"}],"nextCursor":"older"}
        """
        let page = try JSONDecoder().decode(CommitmentHistoryPage.self, from: Data(json.utf8))
        XCTAssertEqual(page.items.map(\.id), [7, 6])
        XCTAssertEqual(page.items.first?.result, "**Готово**")
        XCTAssertEqual(page.items.last?.fromDueAt, "2027-03-18T08:00:00Z")
        XCTAssertEqual(page.nextCursor, "older")
    }
}
