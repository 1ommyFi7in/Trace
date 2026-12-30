import Foundation
import XCTest
@testable import TraceKit

final class ManagerReportTests: XCTestCase {
    private let person = UUID()
    private let other = UUID()
    private let project = UUID()
    private let current = "2027-04-04T18:00:00Z"
    private let old = "2026-12-01T10:00:00Z"
    private let completed = "2027-03-16T13:15:00Z"
    private let period = QuarterPeriod(year: 2027, quarter: 1, timeZone: "Europe/Moscow", unit: .month, month: 3)

    private func item(_ title: String, kind: String = "action", id: UUID = UUID(), owner: UUID? = nil,
                      parent: UUID? = nil, projectID: UUID? = nil, created: String? = nil, done: String? = nil,
                      due: String? = nil, hidden: Bool = false, revision: Int64 = 1) -> TraceEntry {
        TraceEntry(id: id, kind: kind, body: title, projectId: projectID ?? project, ownerId: owner,
                   parentId: parent, participants: [person], dueAt: due, followUpAt: nil, doneAt: done,
                   createdAt: created ?? old, updatedAt: done ?? created ?? old, revision: revision,
                   isPrivate: hidden, goalResult: nil)
    }

    private func report(_ kind: ManagerReportKind, _ rows: [TraceEntry], selection: QuarterPeriod? = nil,
                        now: String? = nil, snapshots: [UUID: CommitmentStat.Completion] = [:]) async throws -> ManagerReport {
        let people = [TracePerson(id: person, name: "Координатор", role: "", archivedAt: nil),
                      TracePerson(id: other, name: "Инженер", role: "", archivedAt: nil)]
        let atlas = TraceProject(id: project, title: "Атлас", leadId: person, jiraKey: "ATL", state: "active",
                                 targetDate: "2027-05-01", archivedAt: nil)
        return try await ManagerReport.generate(kind: kind, period: selection ?? period,
                                                now: XCTUnwrap(focusDate(now ?? current)), entries: rows,
                                                people: people, projects: [atlas], stats: { entries in
            XCTAssertTrue(entries.allSatisfy { !$0.isPrivate && ["action", "waiting"].contains($0.kind) })
            return Dictionary(uniqueKeysWithValues: entries.map {
                ($0.id, CommitmentStat(id: $0.id, revision: $0.revision, postponements: 2,
                                       result: $0.doneAt == nil ? nil : "Итог по «\($0.body)»", completion: snapshots[$0.id]))
            })
        })
    }

    func testMonthUsesCompletionTimeAndHalfOpenLocalBoundaries() async throws {
        let shared = item("Протокол встречи", kind: "meeting")
        let rows = [shared, item("Оформить акт", parent: shared.id, done: "2027-02-28T21:00:00Z"),
                    item("До периода", done: "2027-02-28T20:59:59Z"),
                    item("После периода", done: "2027-03-31T21:00:00Z"),
                    item("Открытый план", kind: "waiting", owner: person), item("Секрет", hidden: true),
                    item("Старое решение", kind: "decision"), item("Порядок запуска", kind: "decision", created: completed),
                    item("Риск запуска", kind: "risk"), item("Закрытый риск", kind: "risk", done: completed)]
        let text = try await report(.status, rows).markdown
        for expected in ["01.03.2027 — 31.03.2027", "Итог по «Оформить акт»", "Протокол встречи",
                         "Открытый план", "Порядок запуска", "Риск запуска"] {
            XCTAssertTrue(text.contains(expected), expected)
        }
        for hidden in ["После периода", "До периода", "Секрет", "Старое решение", "Закрытый риск"] {
            XCTAssertFalse(text.contains(hidden), hidden)
        }
    }

    func testWeekStartsOnMondayAndExcludesFutureCompletion() async throws {
        var week = period
        week.unit = .week
        week.week = try XCTUnwrap(focusDate(completed))
        let rows = [item("Воскресенье", done: "2027-03-14T20:59:59Z"),
                    item("Понедельник", done: "2027-03-14T21:00:00Z"),
                    item("Сейчас", done: completed), item("Будущее", done: "2027-03-16T13:15:01Z")]
        let text = try await report(.status, rows, selection: week, now: completed).markdown
        XCTAssertTrue(text.contains("15.03.2027 — 21.03.2027"))
        XCTAssertTrue(text.contains("Понедельник") && text.contains("Сейчас"))
        XCTAssertFalse(text.contains("Воскресенье") || text.contains("Будущее"))
    }

    func testPersonReportsNeverConvertAttendanceToAchievement() async throws {
        var selection = period
        selection.personId = person
        selection.projectId = project
        let rows = [item("Доставить макет", owner: person, done: completed),
                    item("Другая команда", owner: person, projectID: UUID(), done: completed),
                    item("Чужая задача", owner: other, done: completed), item("Моя задача", done: completed),
                    item("Личное", owner: person, done: completed, hidden: true),
                    item("Открытая задача", owner: person)]
        for kind in [ManagerReportKind.achievements, .review, .growth] {
            let text = try await report(kind, rows, selection: selection).markdown
            XCTAssertEqual(text.contains("Доставить макет"), kind != .growth)
            XCTAssertEqual(text.contains("Открытая задача"), kind != .achievements)
            XCTAssertFalse(["Другая команда", "Чужая задача", "Моя задача", "Личное"].contains(where: text.contains))
            if kind == .growth {
                XCTAssertTrue(text.contains("Предложения для обсуждения") && text.contains("Критерий результата — ___"))
            }
        }
    }

    func testReassignmentCannotTransferCreditOrChangeLateness() async throws {
        let reassigned = item("Передано после закрытия", owner: other, done: completed, due: current)
        let mine = item("Без исполнителя при закрытии", owner: person, done: completed, due: old)
        let snapshots: [UUID: CommitmentStat.Completion] = [
            reassigned.id: .init(ownerId: person, dueAt: old),
            mine.id: .init(ownerId: nil, dueAt: nil)
        ]
        let rows = [reassigned, mine]
        var selection = period
        selection.personId = person
        let text = try await report(.achievements, rows, selection: selection, snapshots: snapshots).markdown
        XCTAssertTrue(text.contains(reassigned.body))
        XCTAssertFalse(text.contains(mine.body))
        selection.personId = other
        let review = try await report(.review, rows, selection: selection, snapshots: snapshots).markdown
        XCTAssertFalse(review.contains(reassigned.body))
        let totals = try await report(.commitments, rows, snapshots: snapshots).markdown
        XCTAssertTrue(totals.contains("вовремя — 0, позже — 1, без срока — 1"))
    }

    func testCommitmentsCompareActualCompletionAndKnownDatesInQuarter() async throws {
        var quarter = period
        quarter.unit = .quarter
        let rows = [item("Раннее", done: "2026-12-31T21:00:00Z", due: completed),
                    item("Ровно в срок", done: completed, due: completed),
                    item("Опоздание", done: completed, due: "2027-03-16T13:14:59Z"),
                    item("Без даты", done: completed), item("Открыто", due: completed)]
        let text = try await report(.commitments, rows, selection: quarter).markdown
        XCTAssertTrue(text.contains("01.01.2027 — 31.03.2027"))
        XCTAssertTrue(text.contains("вовремя — 2, позже — 1, без срока — 1"))
        XCTAssertTrue(text.contains("просрочено — 1"))
        XCTAssertTrue(text.contains("переносов за всё время — 2"))
    }

    func testExportComparisonIncludesParentRevisionEvenWhenTextMatches() async throws {
        var selection = period
        selection.projectId = project
        let parent = UUID()
        let child = item("Проверить фильтры", parent: parent, done: completed)
        let first = try await report(.project, [child, item("Источник", kind: "meeting", id: parent)], selection: selection)
        let second = try await report(.project, [item("Источник", kind: "meeting", id: parent, revision: 2), child],
                                      selection: selection)
        XCTAssertTrue(first.markdown.contains("Атлас") && first.markdown.contains("2027-05-01"))
        XCTAssertEqual(first.markdown, second.markdown)
        XCTAssertNotEqual(first, second)
    }

    func testRequiredFiltersCannotFallBackToEveryone() async throws {
        for kind in ManagerReportKind.allCases where kind.needsPerson || kind.needsProject {
            do {
                _ = try await report(kind, [item("Запись")])
                XCTFail("Ожидалась проверка обязательного фильтра")
            } catch {
                XCTAssertEqual((error as? CoreProblem)?.code, "VALIDATION")
            }
        }
    }
}
