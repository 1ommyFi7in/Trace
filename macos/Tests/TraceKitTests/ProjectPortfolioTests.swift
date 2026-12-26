import Foundation
import XCTest
@testable import TraceKit

final class ProjectPortfolioTests: XCTestCase {
    private let atlas = UUID()
    private let other = UUID()
    private let first = UUID()
    private let second = UUID()
    private let now = "2027-03-14T22:30:00Z"
    private let past = "2027-03-14T22:29:59Z"

    private func project(_ id: UUID, target: String? = nil, archived: Bool = false) -> TraceProject {
        TraceProject(id: id, title: id == atlas ? "Атлас" : "Маяк", leadId: first,
                     jiraKey: id == atlas ? "ATL" : nil, state: "active",
                     targetDate: target, archivedAt: archived ? now : nil)
    }

    private func task(_ title: String, project: UUID?, owner: UUID?, due: String? = nil,
                      kind: String = "action", isPrivate: Bool = false, done: String? = nil) -> TraceEntry {
        TraceEntry(id: UUID(), kind: kind, body: title, projectId: project, ownerId: owner,
                   parentId: nil, participants: [], dueAt: due, followUpAt: past, doneAt: done,
                   createdAt: past, updatedAt: past, revision: 1, isPrivate: isPrivate, goalResult: nil)
    }

    private func portfolio(_ entries: [TraceEntry], projects: [TraceProject],
                           zone: String = "Europe/Moscow") throws -> ProjectPortfolio {
        let people = [first, second].map { TracePerson(id: $0, name: "Анна", role: "", archivedAt: nil) }
        let snapshot = try PlannerSnapshot(entries: entries, people: people, projects: projects)
        return ProjectPortfolio(snapshot: snapshot, now: try XCTUnwrap(focusDate(now)),
                                zone: try XCTUnwrap(TimeZone(identifier: zone)))
    }

    func testRiskCountsSearchAndEmptyProjectsAcrossPages() throws {
        let archived = UUID()
        let entries = (0..<105).map { task("Дело \($0)", project: atlas, owner: first, due: now) } + [
            task("Без срока", project: atlas, owner: first, kind: "waiting"),
            task("Просрочка", project: atlas, owner: nil, due: past),
            task("Архив", project: archived, owner: nil, due: past),
            task("Без проекта", project: nil, owner: nil, due: past)
        ]
        let data = try portfolio(entries, projects: [
            project(other, target: "2026-01-01"), project(archived, archived: true), project(atlas)
        ])
        XCTAssertEqual(data.rows.map(\.id), [atlas, other])
        let row = try XCTUnwrap(data.rows.first)
        XCTAssertEqual(row.tasks.count, 107)
        XCTAssertEqual(row.overdue, 1)
        XCTAssertEqual(row.unassigned, 1)
        XCTAssertEqual(row.undated, 1)
        XCTAssertFalse(data.rows[1].needsAttention)
        XCTAssertEqual(data.filtered(query: "   atl ", risksOnly: true).map(\.id), [atlas])
        XCTAssertEqual(data.filtered(query: "маяк", risksOnly: false).map(\.id), [other])
        XCTAssertTrue(data.filtered(query: "маяк", risksOnly: true).isEmpty)
        XCTAssertTrue(try portfolio([], projects: []).rows.isEmpty)
    }

    func testTargetIsDueThroughTheLocalDayAndFollowUpDoesNotCount() throws {
        let entries = [task("Дело", project: atlas, owner: first, due: now)]
        let projects = [project(atlas, target: "2027-03-14")]
        let local = try XCTUnwrap(portfolio(entries, projects: projects).rows.first)
        XCTAssertTrue(local.targetExpired)
        XCTAssertTrue(local.needsAttention)
        let utc = try XCTUnwrap(portfolio(entries, projects: projects, zone: "UTC").rows.first)
        XCTAssertFalse(utc.needsAttention)
        XCTAssertEqual(utc.overdue, 0)
    }

    func testStatusRequestKeepsPeopleAndProjectsSeparateAndProtectsEdits() throws {
        let overdue = task("Проверить макет", project: atlas, owner: first, due: past)
        let waiting = task("Получить ответ", project: atlas, owner: first, due: past, kind: "waiting")
        let future = task("Согласовать", project: atlas, owner: first, due: now)
        let namesake = task("Другая Анна", project: atlas, owner: second)
        let entries = [overdue, waiting, future, namesake,
                       task("Чужой проект", project: other, owner: first, due: past),
                       task("Без владельца", project: atlas, owner: nil, due: past)]
        let row = try XCTUnwrap(portfolio(entries, projects: [project(atlas), project(other)]).rows.first)
        var draft = try XCTUnwrap(ProjectPortfolioRequest(row: row))
        XCTAssertEqual(draft.owner.id, first)
        XCTAssertEqual(draft.selected, [overdue.id, waiting.id])
        XCTAssertTrue(draft.text.contains("Проверить макет"))
        XCTAssertTrue(draft.text.contains("Получить ответ"))
        XCTAssertTrue(draft.text.contains("15.03.2027 01:29"))
        XCTAssertTrue(draft.text.contains("статус"))
        XCTAssertFalse(draft.text.contains("Согласовать"))
        XCTAssertFalse(draft.text.contains("Чужой проект"))
        XCTAssertFalse(draft.text.contains("Без владельца"))
        XCTAssertFalse(draft.text.contains("Другая Анна"))
        draft.toggle(namesake.id)
        XCTAssertEqual(draft.selected, [overdue.id, waiting.id])
        draft.toggle(overdue.id)
        XCTAssertEqual(draft.selected, [waiting.id])
        XCTAssertFalse(draft.text.contains("Проверить макет"))
        XCTAssertTrue(draft.text.contains(" — срок "))
        XCTAssertFalse(draft.text.contains("по оставшимся пунктам"))
        draft.text += "\nСпасибо!"
        XCTAssertTrue(draft.hasUnsavedEdits)
        draft.markCopied()
        XCTAssertFalse(draft.hasUnsavedEdits)
        draft.selectOwner(second)
        XCTAssertEqual(draft.owner.id, second)
        XCTAssertNotEqual(draft.owners.first?.label, draft.owner.label)
        XCTAssertEqual(draft.selected, [namesake.id])
        XCTAssertTrue(draft.text.contains("Другая Анна"))
        XCTAssertTrue(draft.text.contains("без срока"))
        XCTAssertFalse(draft.text.contains("Получить ответ"))
        XCTAssertFalse(draft.text.contains("Спасибо!"))
        draft.toggle(namesake.id)
        XCTAssertTrue(draft.text.isEmpty)
        XCTAssertFalse(draft.canCopy)
    }

    func testStatusRequestRequiresAnAssignedOpenTask() throws {
        let data = try portfolio([task("Без ответственного", project: atlas, owner: nil)],
                                 projects: [project(atlas), project(other)])
        for row in data.rows {
            XCTAssertFalse(row.canRequest)
            XCTAssertNil(ProjectPortfolioRequest(row: row))
        }
    }

    @MainActor
    func testTemporaryDisconnectPreservesEditedRequestAndBlocksActions() throws {
        let scope = SharedSearchScope(workspace: UUID(), database: "a")
        let session = ProjectPortfolioSession(scope: scope)
        let data = try portfolio([task("Макет", project: atlas, owner: first)], projects: [project(atlas)])
        session.receive(data, current: scope)
        session.openRequest(try XCTUnwrap(session.portfolio?.rows.first))
        let editor = try XCTUnwrap(session.editor)
        var edited = editor.draft
        edited.text = "Текст с правкой"
        editor.update(edited)

        session.checkScope(nil)
        XCTAssertFalse(session.isCurrent(nil))
        XCTAssertFalse(session.expired)
        XCTAssertEqual(session.editor?.draft.text, "Текст с правкой")

        session.checkScope(scope)
        XCTAssertTrue(session.isCurrent(scope))
        XCTAssertEqual(session.editor?.draft.text, "Текст с правкой")
        XCTAssertTrue(session.editor?.draft.hasUnsavedEdits == true)
    }

    @MainActor
    func testEditorBindingSurvivesBackAfterCopyAndIgnoresLateWrites() throws {
        let scope = SharedSearchScope(workspace: UUID(), database: "a")
        let session = ProjectPortfolioSession(scope: scope)
        let data = try portfolio([task("Макет", project: atlas, owner: first)], projects: [project(atlas)])
        session.receive(data, current: scope)
        let row = try XCTUnwrap(session.portfolio?.rows.first)
        session.openRequest(row)
        let editor = try XCTUnwrap(session.editor)
        let binding = editor.binding
        binding.wrappedValue.text = "Правка перед копированием"
        session.checkScope(nil)
        session.checkScope(scope)
        XCTAssertTrue(binding.wrappedValue.hasUnsavedEdits)
        binding.wrappedValue.markCopied()
        XCTAssertFalse(binding.wrappedValue.hasUnsavedEdits)
        session.closeRequest(editor)
        XCTAssertNil(session.editor)
        XCTAssertEqual(binding.wrappedValue.text, "Правка перед копированием")
        session.openRequest(row)
        binding.wrappedValue.text = "Поздняя запись"
        session.closeRequest(editor)
        XCTAssertEqual(binding.wrappedValue.text, "Правка перед копированием")
        XCTAssertEqual(session.editor?.draft.text, ProjectPortfolioRequest(row: row)?.text)
    }

    @MainActor
    func testConfirmedDatabaseChangeDropsDraftAndRefusesLateResults() throws {
        let a = SharedSearchScope(workspace: UUID(), database: "a")
        let b = SharedSearchScope(workspace: a.workspace, database: "b")
        let session = ProjectPortfolioSession(scope: a)
        let data = try portfolio([task("Макет", project: atlas, owner: first)], projects: [project(atlas)])
        session.receive(data, current: a)
        session.openRequest(try XCTUnwrap(session.portfolio?.rows.first))
        let editor = try XCTUnwrap(session.editor)
        var edited = editor.draft
        edited.text = "Текст для базы A"
        editor.update(edited)
        session.checkScope(nil)
        session.checkScope(b)

        XCTAssertTrue(session.expired)
        XCTAssertNil(session.editor)
        XCTAssertFalse(editor.isOpen)
        edited.text = "Запоздалая правка"
        editor.update(edited)
        XCTAssertEqual(editor.draft.text, "Текст для базы A")
        XCTAssertNil(session.portfolio)
        XCTAssertFalse(session.isCurrent(b))
        session.receive(data, current: a)
        XCTAssertNil(session.portfolio)
        XCTAssertFalse(session.isCurrent(a))
    }

    @MainActor
    func testInterruptedInitialReadCanResumeOnlyInOriginalScope() throws {
        let scope = SharedSearchScope(workspace: UUID(), database: "a")
        let session = ProjectPortfolioSession(scope: scope)
        let data = try portfolio([], projects: [project(atlas)])
        XCTAssertFalse(session.shouldLoad(nil))
        XCTAssertTrue(session.shouldLoad(scope))
        session.receive(data, current: nil)
        XCTAssertNil(session.portfolio)
        XCTAssertTrue(session.shouldLoad(scope))
        session.receive(data, current: scope)
        XCTAssertEqual(session.portfolio?.rows.map(\.id), [atlas])
        XCTAssertFalse(session.shouldLoad(scope))
    }

    func testPrivateCompletedAndOtherKindsFailBeforeAnyResults() {
        for invalid in [
            task("Личное", project: atlas, owner: first, isPrivate: true),
            task("Готово", project: atlas, owner: first, done: past),
            task("Встреча", project: atlas, owner: first, kind: "meeting")
        ] {
            XCTAssertThrowsError(try portfolio([invalid], projects: [project(atlas)]))
        }
    }
}
