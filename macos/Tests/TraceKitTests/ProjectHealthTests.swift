import Foundation
import XCTest
@testable import TraceKit

final class ProjectHealthTests: XCTestCase {
    private let atlas = UUID()
    private let beacon = UUID()
    private let person = UUID()
    private let now = "2027-03-14T22:30:00Z"
    private let week = "2027-03-07T22:30:00Z"
    private let recent = "2027-03-07T22:30:01Z"
    private let utc = TimeZone(secondsFromGMT: 0)!

    private func project(_ id: UUID, key: String = "ATL", target: String? = nil, archived: Bool = false) -> TraceProject {
        TraceProject(id: id, title: id == atlas ? "Атлас" : "Маяк", leadId: nil, jiraKey: key,
                     state: "active", targetDate: target, archivedAt: archived ? now : nil)
    }

    private func record(_ kind: String = "action", _ text: String = "Макет", project: UUID? = nil,
                        owner: UUID? = nil, parent: UUID? = nil, due: String? = nil, updated: String? = nil,
                        done: Bool = false, hidden: Bool = false) -> TraceEntry {
        TraceEntry(id: UUID(), kind: kind, body: text, projectId: project ?? atlas, ownerId: owner,
                   parentId: parent, participants: [], dueAt: due, followUpAt: nil, doneAt: done ? now : nil,
                   createdAt: week, updatedAt: updated ?? now, revision: 5, isPrivate: hidden, goalResult: nil)
    }

    private func health(_ records: [TraceEntry], projects: [TraceProject]? = nil, zone: TimeZone? = nil,
                        moved: [UUID: Int] = [:]) throws -> [ProjectHealth] {
        let stats = Dictionary(uniqueKeysWithValues: moved.map {
            ($0.key, CommitmentStat(id: $0.key, revision: 5, postponements: $0.value, result: nil))
        })
        let owner = TracePerson(id: person, name: "Координатор", role: "", archivedAt: nil)
        return try ProjectHealth.calculate(projects: projects ?? [project(atlas)], people: [owner], entries: records,
                                           stats: stats, now: XCTUnwrap(focusDate(now)), zone: zone ?? utc)
    }

    func testSignalsKeepTheirOwnSourcesAndThresholdsInsideAnActiveProject() throws {
        let late = record("waiting", owner: person, due: week, updated: week)
        let fresh = record(owner: person, due: now, updated: recent)
        let decision = record("decision")
        let risk = record("risk")
        let rows = [late, fresh, decision, risk, record(owner: person), record(owner: person), record(owner: person),
                    record("meeting"), record("action", due: week, updated: week, done: true)]
        let result = try health(rows, moved: [late.id: 2, fresh.id: 1])[0]
        XCTAssertEqual(result.level, "Критично")
        XCTAssertEqual(result.openCount, 5)
        XCTAssertEqual(result.signals.map(\.kind), ["overdue", "blocker", "postponed", "load", "stale", "decision"])
        XCTAssertEqual(result.signals.map(\.source.id), [late.id, risk.id, late.id, late.id, late.id, decision.id])
        XCTAssertTrue(result.signals[3].detail.contains("Координатор"))
        XCTAssertEqual(Set(result.signals.map(\.id)).count, result.signals.count)
        XCTAssertTrue(result.forecast.contains("не задана"))
    }

    func testDependencyUsesOnlyExplicitKeysOrParentsAndRejectsSelfNegationAndAmbiguity() throws {
        let source = record("meeting", project: beacon)
        let child = record(parent: source.id)
        let linked = record("action", "Релиз зависит от MJK-42 и зависит от MJK")
        let projects = [project(atlas), project(beacon, key: "MJK")]
        let entries = [source, child, linked, record("action", "MJK упоминается. Не зависит от MJK"),
                       record("action", "Зависит от ATL"), record("action", "Зависит от MJK2")]
        let result = try health(entries, projects: projects)[0]
        XCTAssertEqual(result.level, "Внимание")
        // The five unassigned actions also cross the threshold for my own workload.
        XCTAssertEqual(result.signals.map(\.kind), ["load", "dependency", "dependency"])
        XCTAssertTrue(result.signals[0].detail.contains("На мне"))
        XCTAssertEqual(result.signals[0].source.id, entries.dropFirst().map(\.id).min { $0.uuidString < $1.uuidString })
        let dependencies = result.signals.filter { $0.kind == "dependency" }
        XCTAssertEqual(Set(dependencies.map(\.source.id)), [child.id, linked.id])
        XCTAssertTrue(dependencies.allSatisfy { $0.detail.contains("Маяк") })
        let ambiguous = try health([linked], projects: projects + [project(UUID(), key: "mjk")])
        XCTAssertTrue(ambiguous.allSatisfy { $0.signals.isEmpty })
    }

    func testOnlySharedFollowUpClosesTheQuestionAboutADecision() throws {
        let supported = record("decision")
        let missing = record("decision")
        let blocked = record("action", "Блокер: требуется доступ")
        let result = try health([supported, missing, blocked, record("action", "Не заблокировано"),
                                 record(parent: supported.id, done: true), record(parent: missing.id, hidden: true),
                                 record("risk", done: true), record("risk", hidden: true)])[0]
        XCTAssertEqual(result.signals.map(\.source.id), [blocked.id, missing.id])
        XCTAssertFalse(result.signals.last?.detail.contains("не выполнено") == true)
        XCTAssertEqual(result.openCount, 2)
    }

    func testTargetUsesLocalDaysAndAvoidsPercentages() throws {
        let projects = [project(atlas, target: "2027-03-14")]
        let task = record(due: now)
        let today = try health([task], projects: projects)[0]
        let expired = try health([task], projects: projects, zone: TimeZone(identifier: "Europe/Moscow"))[0]
        let late = try health([record(due: "2027-03-15T00:00:00Z")], projects: projects)[0]
        XCTAssertEqual(today.level, "Внимание")
        XCTAssertTrue(today.forecast.contains("сегодня"))
        XCTAssertEqual(expired.level, "Критично")
        XCTAssertTrue(expired.forecast.contains("прошла"))
        XCTAssertTrue(late.forecast.contains("позже 14.03.2027"))
        XCTAssertTrue([today, expired, late].allSatisfy { !$0.forecast.contains("%") })
        XCTAssertTrue(today.signals.isEmpty)
    }

    func testEmptyAndArchivedProjectsAndFourTasksPerOwner() throws {
        let archive = UUID()
        let rows = (0..<4).map { _ in record(owner: person) } +
            [record("risk", project: archive), record("risk", project: beacon, hidden: true)]
        let board = try health(rows, projects: [project(beacon, key: "MJK"), project(archive, archived: true), project(atlas)])
        XCTAssertEqual(board.map(\.id), [atlas, beacon])
        XCTAssertEqual(board.map(\.level), ["Спокойно", "Нет данных"])
        XCTAssertTrue(board.allSatisfy { $0.signals.isEmpty })
    }
}
