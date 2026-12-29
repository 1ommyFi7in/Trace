import Foundation
import XCTest
@testable import TraceKit

final class FocusCreationTests: XCTestCase {
    func testEstimateCanBeClearedAndIsValidatedBeforeSubmission() throws {
        var draft = FocusCreationDraft(kind: .action, body: "Проверка")
        for value in ["0", "10081", "1.5", "час"] {
            draft.estimateText = value
            XCTAssertFalse(draft.valid)
        }
        draft.estimateText = "10080"
        XCTAssertTrue(draft.valid)
        XCTAssertEqual(draft.submission.durationMinutes, 10080)
        draft.estimateText = ""
        XCTAssertTrue(draft.valid)
        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft.submission)) as? [String: Any]
        XCTAssertNil(payload?["durationMinutes"])
    }

    func testTomorrowPreservesLocalTimeAcrossDSTAndKeepsFollowUp() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let parser = ISO8601DateFormatter()
        let now = try XCTUnwrap(parser.date(from: "2030-03-09T16:00:00Z"))
        let old = try XCTUnwrap(parser.date(from: "2030-03-09T15:30:00Z"))
        let next = try XCTUnwrap(focusRescheduledDate(original: old, daysFromToday: 1, now: now, zone: zone))
        XCTAssertEqual(parser.string(from: next), "2030-03-10T14:30:00Z")
        let defaultDate = try XCTUnwrap(focusRescheduledDate(original: nil, daysFromToday: 1, now: now, zone: zone))
        XCTAssertEqual(parser.string(from: defaultDate), "2030-03-10T22:00:00Z")
        let today = try XCTUnwrap(focusRescheduledDate(original: old, daysFromToday: 0, now: now, zone: zone))
        XCTAssertEqual(parser.string(from: today), "2030-03-10T04:59:59Z")
        let data = try JSONEncoder().encode(FocusDatesPatch(due: .date(next), followUp: .unchanged))
        let patch = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertNil(patch["followUpAt"])
    }

    func testWaitingCreationEncodesMarkdownAndBothRelations() throws {
        let person = UUID()
        let project = UUID()
        var draft = FocusCreationDraft(kind: .waiting, body: "## Запуск\n- [ ] Проверить")
        XCTAssertFalse(draft.valid)
        draft.ownerId = person
        draft.projectId = project
        draft.hasDue = true
        draft.hasFollowUp = true
        draft.estimateText = "25"
        XCTAssertTrue(draft.valid)
        let data = try JSONEncoder().encode(draft.submission)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["id"] as? String, draft.id.uuidString)
        XCTAssertEqual(payload["kind"] as? String, "waiting")
        XCTAssertEqual(payload["body"] as? String, draft.body)
        XCTAssertEqual(payload["projectId"] as? String, project.uuidString)
        XCTAssertEqual(payload["ownerId"] as? String, person.uuidString)
        XCTAssertNotNil(payload["dueAt"])
        XCTAssertNotNil(payload["followUpAt"])
        XCTAssertEqual(payload["durationMinutes"] as? Int, 25)
    }

    func testFutureListDoesNotDuplicateActiveOrExposePrivateEntries() throws {
        let parser = ISO8601DateFormatter()
        let now = try XCTUnwrap(parser.date(from: "2030-03-09T16:00:00Z"))
        let dayEnd = try XCTUnwrap(parser.date(from: "2030-03-10T05:00:00Z"))
        func input(due: String?, followUp: String?, isPrivate: Bool) throws -> TraceEntry {
            let row: [String: Any] = [
                "id": UUID().uuidString, "kind": "action", "body": "Test",
                "participants": [], "private": isPrivate, "revision": 1,
                "createdAt": "2030-03-09T00:00:00Z", "updatedAt": "2030-03-09T00:00:00Z",
                "dueAt": due as Any? ?? NSNull(), "followUpAt": followUp as Any? ?? NSNull(),
            ]
            return try JSONDecoder().decode(TraceEntry.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let future = "2030-03-10T10:00:00Z"
        XCTAssertNil(focusUpcomingDate(try input(due: future, followUp: nil, isPrivate: true), now: now, dayEnd: dayEnd))
        XCTAssertNil(focusUpcomingDate(try input(due: future, followUp: "2030-03-09T14:00:00Z", isPrivate: false),
                                       now: now, dayEnd: dayEnd))
        XCTAssertEqual(focusUpcomingDate(try input(due: future, followUp: nil, isPrivate: false),
                                         now: now, dayEnd: dayEnd), parser.date(from: future))
    }
}
