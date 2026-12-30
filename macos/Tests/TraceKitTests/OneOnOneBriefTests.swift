import Foundation
import XCTest
@testable import TraceKit

final class OneOnOneBriefTests: XCTestCase {
    private let person = TracePerson(id: UUID(), name: "Координатор", role: "", archivedAt: nil)
    private let other = UUID()
    private let start = "2027-01-03T08:00:00Z"
    private let end = "2027-01-10T08:00:00Z"
    private let future = "2027-01-10T08:00:01Z"
    private var now: Date { focusDate(end)! }

    private func entry(_ kind: String, _ body: String = "Макет", owner: UUID? = nil, parent: UUID? = nil,
                       people: [UUID]? = nil, project: UUID? = nil, type: String? = nil, due: String? = nil,
                       follow: String? = nil, done: String? = nil, created: String = "2027-01-01T10:00:00Z",
                       hidden: Bool = false) -> TraceEntry {
        TraceEntry(id: UUID(), kind: kind, body: body, projectId: project, ownerId: owner, parentId: parent,
                   participants: people ?? [person.id], dueAt: due, followUpAt: follow, doneAt: done,
                   createdAt: created, updatedAt: created, revision: 6, isPrivate: hidden, goalResult: nil,
                   meetingType: type)
    }

    private func prepare(_ records: [TraceEntry], excluding: UUID? = nil) async throws -> OneOnOneBrief {
        try await OneOnOneBrief.prepare(personID: person.id, now: now, excluding: excluding,
                                        entries: { _ in .init(items: records, nextCursor: nil) },
                                        history: { _, _ in .init(items: [], nextCursor: nil) })
    }

    func testTimeWindowExcludesCurrentFutureAndNonPersonalMeetings() async throws {
        let previous = entry("meeting", type: "oneOnOne", due: start)
        let current = entry("meeting", due: end)
        let done = entry("action", done: end)
        let records = [
            entry("meeting", created: "2027-01-02T10:00:00Z"), previous, current,
            entry("meeting", due: future), entry("meeting", due: end, hidden: true),
            entry("meeting", people: [person.id, other], type: "oneOnOne", due: end),
            entry("meeting", people: [other], due: end), entry("meeting", project: UUID(), due: end),
            entry("meeting", type: "planning", due: end),
            entry("action", done: start), done, entry("action", done: future),
            entry("action", done: end, hidden: true), entry("action", owner: other, done: end)
        ]
        let past = try await prepare(records, excluding: current.id)
        XCTAssertEqual(past.previous, previous)
        XCTAssertEqual(past.completed, [done])
        let after = try await prepare(records)
        XCTAssertEqual(after.previous, current)
        XCTAssertTrue(after.completed.isEmpty)
    }

    func testPeopleOwnershipParentAndQuestionsAcrossPages() async throws {
        let meeting = entry("meeting", created: start)
        let group = entry("meeting", people: [person.id, other])
        let later = entry("meeting", due: future)
        let mine = entry("action", "Мой срок", parent: meeting.id, people: [], due: start)
        let contact = entry("waiting", "Проверка", owner: person.id, follow: end)
        let theirs = entry("action", "Прототип", owner: person.id, parent: group.id, people: [])
        let risk = entry("risk", "Узкое место", parent: meeting.id, people: [])
        let question = entry("inbox", "Какие критерии?", created: start)
        let first = [
            mine, contact, theirs, risk, question,
            entry("action", owner: other, parent: meeting.id), entry("action", people: [other]),
            entry("action", parent: group.id, people: []), entry("action", parent: later.id, people: []),
            entry("action", hidden: true), entry("risk", created: future), entry("risk", done: start),
            entry("inbox", "Ответ"), entry("inbox", "Закрыто?", done: end), entry("inbox", "Личное?", hidden: true)
        ]
        let brief = try await OneOnOneBrief.prepare(personID: person.id, now: now, entries: { cursor in
            if cursor == nil { return .init(items: first, nextCursor: "more") }
            XCTAssertEqual(cursor, "more")
            return .init(items: [meeting, group, later, theirs], nextCursor: nil)
        }, history: { _, _ in
            XCTFail("Не должно быть запроса результатов без завершённых действий")
            return .init(items: [], nextCursor: nil)
        })
        XCTAssertEqual(brief.previous, meeting)
        XCTAssertEqual(brief.mine, [mine])
        XCTAssertEqual(brief.theirs, [contact, theirs])
        XCTAssertEqual(brief.questions, [question, risk])
        XCTAssertTrue(brief.suggestions.contains { $0.contains("Срок прошёл") && $0.contains("Мой срок") })
        XCTAssertTrue(brief.suggestions.contains { $0.contains("Проверка") })
        XCTAssertTrue(brief.suggestions.contains { $0.contains("Прототип") })
    }

    func testReadsOnlyTenRecentResultsAndStopsAtLatestCompletionEvenWithoutText() async throws {
        let records = (10...20).map { entry("action", done: "2027-01-08T\($0):00:00Z") }
        let newest = records.last!.id
        let oldest = records.first!.id
        let date = start
        let brief = try await OneOnOneBrief.prepare(personID: person.id, now: now, entries: { _ in
            .init(items: records, nextCursor: nil)
        }, history: { id, cursor in
            XCTAssertNotEqual(id, oldest)
            func event(_ revision: Int64, _ kind: String, _ result: String? = nil) -> CommitmentEvent {
                .init(revision: revision, at: date, event: kind, fromDueAt: nil, dueAt: nil,
                      fromFollowUpAt: nil, followUpAt: nil, fromOwnerId: nil, ownerId: nil, result: result)
            }
            if cursor == nil { return .init(items: [event(6, "changed")], nextCursor: "older") }
            XCTAssertEqual(cursor, "older")
            return .init(items: [event(5, "completed", id == newest ? nil : "Новый итог"),
                                 event(4, "reopened"), event(3, "completed", "Старый итог")], nextCursor: nil)
        })
        XCTAssertEqual(brief.completed, Array(records.reversed()))
        XCTAssertNil(brief.results[newest])
        XCTAssertEqual(brief.results.count, 9)
        XCTAssertTrue(brief.results.values.allSatisfy { $0 == "Новый итог" })
    }

    func testDraftFitsWithRoomForNotesAndDoesNotNestPastAgendas() async throws {
        let zone = TimeZone(secondsFromGMT: 3 * 3600)!
        let empty = try await prepare([])
        XCTAssertFalse(empty.suggestions.isEmpty)
        let oldBody = empty.markdown(person: person, zone: zone) + "Старый текст отдельной беседы"
        let long = String(repeating: "Описание макета\n", count: 300)
        var entries = [entry("meeting", oldBody, due: start)]
        for _ in 0..<8 {
            entries.append(entry("action", long, due: end))
            entries.append(entry("waiting", long, owner: person.id, follow: end))
            entries.append(entry("risk", long))
            entries.append(entry("action", long, done: end))
        }
        let records = entries
        let brief = try await OneOnOneBrief.prepare(personID: person.id, now: now, entries: { _ in
            .init(items: records, nextCursor: nil)
        }, history: { _, _ in
            let event = CommitmentEvent(revision: 6, at: "", event: "completed", fromDueAt: nil, dueAt: nil,
                                        fromFollowUpAt: nil, followUpAt: nil, fromOwnerId: nil, ownerId: nil,
                                        result: "Проверили макет\n" + String(repeating: "🟠", count: 1500))
            return .init(items: [event], nextCursor: nil)
        })
        let text = brief.markdown(person: person, zone: zone)
        XCTAssertTrue(text.contains("03.01.2027 11:00"))
        XCTAssertTrue(text.contains("Проверили макет"))
        XCTAssertTrue(text.hasSuffix("## Итоги\n\n"))
        XCTAssertFalse(text.contains("Старый текст"))
        XCTAssertEqual(text.components(separatedBy: "# 1:1 ·").count, 2)
        XCTAssertLessThan(text.utf8.count, 8 * 1024)
    }

    func testRepeatedCursorFailsInsteadOfLooping() async throws {
        let record = entry("action")
        do {
            _ = try await OneOnOneBrief.prepare(personID: person.id, now: now, entries: { _ in
                .init(items: [record], nextCursor: "same")
            }, history: { _, _ in .init(items: [], nextCursor: nil) })
            XCTFail("Ожидалась ошибка повторного курсора")
        } catch {
            XCTAssertEqual(error as? CoreClientError, .protocolViolation)
        }
    }
}
