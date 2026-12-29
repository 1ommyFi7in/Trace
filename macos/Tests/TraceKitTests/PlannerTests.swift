import Foundation
import XCTest
@testable import TraceKit

final class PlannerTests: XCTestCase {
    private let owner = UUID()
    private let project = UUID()

    private func entry(kind: String = "action", due: String? = nil, owner: UUID? = nil, project: UUID? = nil,
                       done: String? = nil, isPrivate: Bool = false, minutes: Int? = nil) -> TraceEntry {
        TraceEntry(id: UUID(), kind: kind, body: "Проверить макет", projectId: project, ownerId: owner,
                   parentId: nil, participants: [], dueAt: due, followUpAt: "2027-03-18T15:00:00Z", doneAt: done,
                   createdAt: "2027-03-01T09:00:00Z", updatedAt: "2027-03-01T09:00:00Z", revision: 4,
                   isPrivate: isPrivate, goalResult: nil, durationMinutes: minutes)
    }

    func testWeekUsesLocalDaysAndInstantForOverdueAcrossSpringClockChange() throws {
        let now = try XCTUnwrap(focusDate("2027-03-14T08:00:00Z"))
        let before = entry(due: "2027-03-08T04:59:59Z")
        let monday = entry(due: "2027-03-08T05:00:00Z")
        let sunday = entry(due: "2027-03-14T07:59:59Z")
        let next = entry(due: "2027-03-15T04:00:00Z")
        let undated = entry(kind: "waiting")
        let snapshot = try PlannerSnapshot(entries: [undated, next, sunday, monday, before], people: [], projects: [])
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let week = PlannerWeek(snapshot: snapshot, filters: .init(), anchor: now, now: now, zone: zone)
        XCTAssertEqual(week.days.first, focusDate("2027-03-08T05:00:00Z"))
        XCTAssertEqual(week.tasks(in: .week).map(\.id), [monday.id, sunday.id])
        XCTAssertEqual(week.tasks(in: .day(6)).map(\.id), [sunday.id])
        XCTAssertEqual(week.overdue.map(\.id), [before.id, monday.id, sunday.id])
        XCTAssertEqual(week.undated.map(\.id), [undated.id])
        let utc = PlannerWeek(snapshot: snapshot, filters: .init(), anchor: now, now: now,
                              zone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        XCTAssertEqual(utc.byDay[0].map(\.id), [before.id, monday.id])
    }

    func testBoardIncludesAllOpenTasksOnceAcrossLocalMidnightAndClockChange() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try XCTUnwrap(focusDate("2027-03-14T08:00:00Z"))
        let overdue = entry(due: "2027-03-14T07:59:59Z")
        let current = entry(due: "2027-03-14T08:00:00Z")
        let evening = entry(due: "2027-03-15T03:59:59Z")
        let midnight = entry(due: "2027-03-15T04:00:00Z")
        let distant = entry(due: "2028-01-15T04:00:00Z")
        let unassigned = entry(kind: "waiting")
        let snapshot = try PlannerSnapshot(entries: [distant, unassigned, evening, current, overdue, midnight],
                                           people: [], projects: [])
        let board = PlannerBoard(snapshot: snapshot, filters: .init(), now: now, zone: zone)
        XCTAssertEqual(board.total, 6)
        XCTAssertEqual(board[.overdue].map(\.id), [overdue.id])
        XCTAssertEqual(board[.today].map(\.id), [current.id, evening.id])
        XCTAssertEqual(board[.later].map(\.id), [midnight.id, distant.id])
        XCTAssertEqual(board[.undated].map(\.id), [unassigned.id])
        let utc = PlannerBoard(snapshot: snapshot, filters: .init(), now: now,
                               zone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        XCTAssertEqual(utc[.today].map(\.id), [current.id])
        let filtered = PlannerBoard(snapshot: snapshot, filters: .init(kind: .waiting), now: now, zone: zone)
        XCTAssertEqual(filtered.total, 1)
        XCTAssertEqual(filtered[.undated].map(\.id), [unassigned.id])
        let empty = PlannerBoard(snapshot: snapshot, filters: .init(query: "Нет совпадений"), now: now, zone: zone)
        XCTAssertEqual(empty.total, 0)
        XCTAssertTrue(PlannerLane.allCases.allSatisfy { empty[$0].isEmpty })
    }

    func testSavedFiltersRoundTripAndDoNotWidenMissingReferences() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = SharedSearchScope(workspace: UUID(), database: "../test")
        let store = PlannerSavedFilter.store(scope: scope, directory: root)
        let filters = PlannerFilters(kind: .waiting, owner: owner, project: project, query: "  макет ")
        let saved = PlannerSavedFilter(name: "  Мои ожидания ", filters: filters)
        XCTAssertEqual(saved.name, "Мои ожидания")
        XCTAssertTrue(saved.valid)
        let different = PlannerSavedFilter(name: "МОИ ОЖИДАНИЯ", filters: .init(query: "другой"))
        XCTAssertTrue(different.conflicts(with: [saved]))
        XCTAssertThrowsError(try store.save([saved, different], replacing: []))
        XCTAssertThrowsError(try store.save([.init(name: "Пусто", filters: .init())], replacing: []))
        try store.save([saved], replacing: [])
        let reopened = PlannerSavedFilter.store(scope: scope, directory: root)
        let restored = try XCTUnwrap(reopened.load().first)
        XCTAssertEqual(restored, saved)
        XCTAssertThrowsError(try reopened.save([], replacing: []))
        for isolated in [SharedSearchScope(workspace: UUID(), database: scope.database),
                         SharedSearchScope(workspace: scope.workspace, database: "other")] {
            XCTAssertTrue(try PlannerSavedFilter.store(scope: isolated, directory: root).load().isEmpty)
        }
        let task = entry(kind: "waiting", owner: owner, project: project)
        let person = TracePerson(id: owner, name: "Анна", role: "", archivedAt: nil)
        let project = TraceProject(id: project, title: "Атлас", leadId: nil, jiraKey: nil, state: "active",
                                   targetDate: nil, archivedAt: nil)
        for (people, projects) in [([person], []), ([], [project])] {
            let snapshot = try PlannerSnapshot(entries: [task], people: people, projects: projects)
            XCTAssertFalse(restored.filters.available(in: snapshot))
            XCTAssertFalse(restored.filters.matches(snapshot.tasks[0], in: snapshot))
        }
        let present = try PlannerSnapshot(entries: [task], people: [person], projects: [project])
        XCTAssertTrue(restored.filters.matches(present.tasks[0], in: present))
        try reopened.save([], replacing: [saved])
        XCTAssertTrue(try store.load().isEmpty)
    }

    func testSavedFiltersRejectIncompleteOrUnknownDataWithoutOverwriting() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = SharedSearchScope(workspace: UUID(), database: nil)
        let store = PlannerSavedFilter.store(scope: scope, directory: root)
        let item = PlannerSavedFilter(name: "Проект", filters: .init(project: project))
        try store.save([item], replacing: [])
        let empty = PlannerSavedFilter.store(scope: .init(workspace: scope.workspace, database: ""), directory: root)
        XCTAssertTrue(try empty.load().isEmpty)
        for fields in [#""kind":null,"project":null"#, #""kind":"other","owner":null,"project":null"#] {
            let content = """
                [{"id":"\(item.id)","name":"Проект","filters":{"query":"макет",\(fields)}}]
                """
            let data = Data(content.utf8)
            try data.write(to: store.file)
            XCTAssertThrowsError(try store.load())
            XCTAssertThrowsError(try store.save([], replacing: []))
            XCTAssertEqual(try Data(contentsOf: store.file), data)
        }
    }

    func testFiltersAndWorkloadDistinguishNamesakesAndUnassignedTasks() throws {
        let other = UUID()
        let people = [owner, other].map { TracePerson(id: $0, name: "Анна", role: "", archivedAt: nil) }
        let projects = [TraceProject(id: project, title: "Атлас", leadId: nil, jiraKey: nil, state: "active",
                                     targetDate: nil, archivedAt: nil)]
        let target = entry(kind: "waiting", owner: owner, project: project)
        let snapshot = try PlannerSnapshot(entries: [target, entry(owner: owner), entry(owner: other), entry()],
                                           people: people, projects: projects)
        let now = Date()
        let week = PlannerWeek(snapshot: snapshot, filters: .init(), anchor: now, now: now, zone: .current)
        let groups = week.workload(in: .undated, snapshot: snapshot)
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups.first?.id, owner)
        XCTAssertEqual(groups.first?.tasks.count, 2)
        XCTAssertNotEqual(snapshot.owner(owner), snapshot.owner(other))
        XCTAssertTrue(groups.contains { $0.id == nil })
        let filters = PlannerFilters(kind: .waiting, owner: owner, project: project, query: "  АТЛАС  ")
        let filtered = PlannerWeek(snapshot: snapshot, filters: filters, anchor: now, now: now, zone: .current)
        XCTAssertEqual(filtered.undated.map(\.id), [target.id])
        XCTAssertTrue(PlannerFilters(query: "МАКЕТ").matches(filtered.undated[0], in: snapshot))
        XCTAssertFalse(PlannerFilters(query: "протокол").matches(filtered.undated[0], in: snapshot))
    }

    func testWorkloadSumsOnlyEstimatesForSelectedOwnerDayAndQueue() throws {
        let monday = "2027-03-08T10:00:00Z"
        let tuesday = "2027-03-09T10:00:00Z"
        let now = try XCTUnwrap(focusDate(monday))
        let entries = [
            entry(due: monday, owner: owner, minutes: 45),
            entry(kind: "waiting", due: monday, owner: owner, minutes: 90),
            entry(due: monday, owner: owner),
            entry(due: monday, minutes: 60),
            entry(due: tuesday, owner: owner, minutes: 360),
            entry(owner: owner, minutes: 10080),
        ]
        let snapshot = try PlannerSnapshot(entries: entries, people: [], projects: [])
        let zone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let week = PlannerWeek(snapshot: snapshot, filters: .init(), anchor: now, now: now, zone: zone)
        let groups = week.workload(in: .week, snapshot: snapshot)
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(group.id, owner)
        XCTAssertEqual(group.estimate.minutes, 495)
        XCTAssertEqual(group.estimate.unestimated, 1)
        XCTAssertEqual(PlannerEstimate(week.tasks(for: group, on: 0)).label, "2 ч 15 мин, Без оценки · 1")
        XCTAssertEqual(PlannerEstimate(week.tasks(for: group, on: 1)).label, "6 ч")
        XCTAssertEqual(PlannerEstimate(week.tasks(for: group, on: 2)).label, "—")
        XCTAssertEqual(groups.last?.estimate.duration, "1 ч")
        XCTAssertEqual(week.workload(in: .undated, snapshot: snapshot).first?.estimate.duration, "168 ч")
        let waiting = PlannerWeek(snapshot: snapshot, filters: .init(kind: .waiting),
                                  anchor: now, now: now, zone: zone)
        XCTAssertEqual(waiting.workload(in: .week, snapshot: snapshot).first?.estimate.duration, "1 ч 30 мин")
        let unknown = try PlannerTask(entry(owner: owner))
        XCTAssertEqual(PlannerEstimate([unknown]).label, "Без оценки · 1")
        XCTAssertEqual(PlannerEstimate([try PlannerTask(entry(minutes: 1))]).duration, "1 мин")
    }

    func testRejectsInvalidRowsBeforePublishingAnyCounts() {
        for invalid in [entry(isPrivate: true), entry(done: "2027-03-01T09:00:00Z"),
                        entry(kind: "meeting"), entry(due: "invalid"), entry(minutes: 0), entry(minutes: 10081)] {
            XCTAssertThrowsError(try PlannerSnapshot(entries: [entry(), invalid], people: [], projects: []))
        }
    }

    @MainActor
    func testSelectionClearsWhenChangingQueueFilterWeekOrWorkspace() {
        let model = PlannerModel(client: CoreClient(executable: URL(fileURLWithPath: "/usr/bin/false")))
        model.selection.insert(owner)
        model.filters.project = project
        XCTAssertTrue(model.selection.isEmpty)
        model.selection.insert(owner)
        model.queue = .overdue
        XCTAssertTrue(model.selection.isEmpty)
        model.selection.insert(owner)
        model.moveWeek(1, calendar: Calendar(identifier: .gregorian))
        XCTAssertEqual(model.queue, .week)
        XCTAssertTrue(model.selection.isEmpty)
        model.selection.insert(owner)
        model.workload = true
        XCTAssertTrue(model.selection.isEmpty)
        model.selection.insert(owner)
        model.showBoard = true
        model.lane = .today
        XCTAssertTrue(model.selection.isEmpty)
        model.savedFilters = [.init(name: "Мои", filters: .init(owner: owner))]
        model.reset()
        XCTAssertEqual(model.filters, PlannerFilters())
        XCTAssertFalse(model.workload)
        XCTAssertFalse(model.showBoard)
        XCTAssertNil(model.lane)
        XCTAssertTrue(model.savedFilters.isEmpty)
    }

    private let plannerScript = #"""
        a=00000000-0000-4000-8000-000000000001
        b=00000000-0000-4000-8000-000000000002
        c=00000000-0000-4000-8000-000000000003
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        entry() {
            printf '{"id":"%s","body":"Task","kind":"%s","participants":[],"revision":%s,"private":false,"createdAt":"2027-03-01T00:00:00Z","updatedAt":"2027-03-01T00:00:00Z","followUpAt":"2027-03-18T15:00:00Z"%s}' "$1" "$2" "$3" "$4"
        }
        while IFS= read -r line; do
            id=$(field id) || exit 10
            case "$(field method)" in
                hello) data='{"protocol":1,"profile":"dev","build":"test"}' ;;
                health)
                    checks=$((${checks:-0} + 1))
                    case "$checks" in
                        1|3) data='{"profile":"dev","connected":false,"error":{"code":"DB_UNAVAILABLE","message":"Сбой","retryable":true}}' ;;
                        2|4) data='{"profile":"dev","connected":true,"schema":3,"workspace":"'"$a"'","database":"one"}' ;;
                        5) data='{"profile":"dev","connected":true,"schema":3,"workspace":"'"$a"'","database":"two"}' ;;
                        *) exit 24 ;;
                    esac ;;
                entries.list)
                    [ "$(field params.filters.private)" = false ] || exit 11
                    [ "$(field params.filters.status)" = open ] || exit 12
                    case "$(field params.filters.kind):$(field params.cursor)" in
                        action:) data='{"items":['"$(entry "$a" action 4)"'],"nextCursor":"page2"}' ;;
                        action:page2) data='{"items":['"$(entry "$b" action 4)"']}' ;;
                        waiting:) data='{"items":['"$(entry "$c" waiting 4)"']}' ;;
                        *) exit 13 ;;
                    esac ;;
                people.list|projects.list) data='{"items":[]}' ;;
                entries.update)
                    [ "$(field params.expectedRevision)" = 4 ] || exit 14
                    [ "$(field params.patch.dueAt)" = "2027-03-16T18:00:00.000Z" ] || exit 15
                    if field params.patch.followUpAt; then exit 16; fi
                    case "$(field params.id)" in
                        "$a") data=$(entry "$a" action 5 ',"dueAt":"2027-03-16T18:00:00Z"') ;;
                        "$b")
                            printf '{"v":1,"id":"%s","ok":false,"error":{"code":"CONFLICT","message":"Changed","retryable":false}}\n' "$id"
                            continue ;;
                        *) exit 17 ;;
                    esac ;;
                entries.complete)
                    [ "$(field params.expectedRevision)" = 4 ] || exit 18
                    if [ -n "$1" ]; then
                        task=$(field params.id) || exit 21
                        printf '%s\n' "$task" >> "$1" || exit 22
                        case "$task" in
                            "$a") code=CONFLICT ;;
                            "$b") code=DB_UNAVAILABLE ;;
                            *) exit 23 ;;
                        esac
                        printf '{"v":1,"id":"%s","ok":false,"error":{"code":"%s","message":"Changed","retryable":true}}\n' "$id" "$code"
                        continue
                    fi
                    [ "$(field params.id)" = "$c" ] || exit 19
                    data=$(entry "$c" waiting 5 ',"doneAt":"2027-03-17T10:00:00Z"') ;;
                *) exit 20 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#

    @MainActor
    func testUnavailableConnectionRecoversFiltersOnlyForOriginalDatabase() async throws {
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", plannerScript])
        let workspace = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        let model = workspace.planner
        await workspace.refresh()
        await model.refresh(scope: workspace.sharedSearchScope)
        guard case .recovery("Сбой") = model.presentation(in: workspace) else {
            return XCTFail("Планировщик должен предложить повтор подключения.")
        }
        await workspace.refresh()
        await model.refresh(scope: workspace.sharedSearchScope)
        let scope = try XCTUnwrap(model.scope)
        guard case .content(let snapshot) = model.presentation(in: workspace) else {
            return XCTFail("После подключения должны быть показаны поручения.")
        }
        let filters = PlannerFilters(kind: .waiting, query: "Task")
        model.showBoard = true
        model.lane = .undated
        model.filters = filters
        model.savedFilters = [.init(name: "Ожидания", filters: filters)]
        model.selection.insert(snapshot.tasks[0].id)
        let reconnect = Task { await workspace.refresh() }
        let deadline = ContinuousClock.now + .seconds(2)
        while !workspace.isChecking && workspace.sharedSearchScope == scope && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertTrue(workspace.isChecking)
        guard case .loading = model.presentation(in: workspace) else {
            return XCTFail("При проверке подключения предыдущий снимок должен скрыться.")
        }
        await model.refresh(scope: workspace.sharedSearchScope)
        await reconnect.value
        await model.refresh(scope: workspace.sharedSearchScope)
        XCTAssertNil(model.scope)
        XCTAssertNil(model.snapshot)
        XCTAssertTrue(model.selection.isEmpty)
        guard case .recovery("Сбой") = model.presentation(in: workspace) else {
            return XCTFail("После сбоя необходим экран восстановления.")
        }
        await workspace.refresh()
        await model.refresh(scope: workspace.sharedSearchScope)
        XCTAssertEqual(model.scope, scope)
        XCTAssertEqual(model.filters, filters)
        XCTAssertEqual(model.lane, .undated)
        XCTAssertTrue(model.showBoard)
        XCTAssertEqual(model.savedFilters.count, 1)
        await workspace.refresh()
        await model.refresh(scope: workspace.sharedSearchScope)
        XCTAssertEqual(model.scope?.database, "two")
        XCTAssertEqual(model.filters, PlannerFilters())
        XCTAssertFalse(model.showBoard)
        XCTAssertNil(model.lane)
        XCTAssertTrue(model.savedFilters.isEmpty)
        await workspace.close()
    }

    @MainActor
    func testPagedReadsRevisionCheckedBulkUpdatesAndDraftProtection() async throws {
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", plannerScript])
        let model = PlannerModel(client: client)
        let scope = SharedSearchScope(workspace: UUID(), database: "test")
        await model.refresh(scope: scope)
        XCTAssertNil(model.error)
        let tasks = try XCTUnwrap(model.snapshot?.tasks)
        XCTAssertEqual(tasks.count, 3)
        let present = PlannerSavedFilter(name: "Ожидания", filters: .init(kind: .waiting, query: "Task"))
        let missing = PlannerSavedFilter(name: "Ответственный", filters: .init(owner: owner))
        model.savedFilters = [present, missing]
        XCTAssertTrue(model.restore(present, scope: scope))
        model.selection.insert(tasks[2].id)
        XCTAssertFalse(model.restore(missing, scope: scope))
        XCTAssertFalse(model.restore(present, scope: .init(workspace: scope.workspace, database: "other")))
        XCTAssertEqual(model.filters, present.filters)
        XCTAssertEqual(model.selection, [tasks[2].id])
        let move = PlannerChange(scope: scope, tasks: tasks, due: try XCTUnwrap(focusDate("2027-03-16T18:00:00Z")))
        let result = await model.apply(move, protecting: tasks[2].id)
        XCTAssertEqual(result?.changed, 1)
        XCTAssertEqual(result?.failures.count, 2)
        XCTAssertEqual(result?.failures.first?.message, "Changed")
        XCTAssertEqual(result?.failures.map(\.id), [tasks[1].id, tasks[2].id])
        XCTAssertEqual(result?.uncertain, false)
        let complete = PlannerChange(scope: scope, tasks: [tasks[2]], due: nil)
        let completed = await model.apply(complete, protecting: nil)
        XCTAssertEqual(completed?.changed, 1)
        model.reset()
        let stale = await model.apply(move, protecting: nil)
        XCTAssertNil(stale)
        await client.close()
    }

    @MainActor
    func testConflictThenUnknownOutcomeStopsBatchWithoutRetry() async throws {
        let requests = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: requests) }
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"),
                                arguments: ["-c", plannerScript, "planner", requests.path])
        let model = PlannerModel(client: client)
        let scope = SharedSearchScope(workspace: UUID(), database: "test")
        await model.refresh(scope: scope)
        let tasks = try XCTUnwrap(model.snapshot?.tasks)
        XCTAssertEqual(tasks.count, 3)
        let change = PlannerChange(scope: scope, tasks: tasks, due: nil)
        let applied = await model.apply(change, protecting: nil)
        let result = try XCTUnwrap(applied)
        XCTAssertEqual(result.changed, 0)
        XCTAssertTrue(result.uncertain)
        XCTAssertEqual(result.failures.map(\.title), ["Task · 00000001", "Task · 00000002"])
        XCTAssertEqual(result.failures.map(\.message), ["Changed", "Исход неизвестен. Проверьте запись перед повтором."])
        XCTAssertEqual(result.skipped.map(\.title), ["Task · 00000003"])
        await model.refresh(scope: scope, preservingResult: true)
        XCTAssertEqual(model.result?.skipped.count, 1)
        let sent = try String(contentsOf: requests, encoding: .utf8).split(whereSeparator: \.isNewline)
        XCTAssertEqual(sent.map(String.init), tasks.prefix(2).map { $0.id.uuidString })
        await model.refresh(scope: SharedSearchScope(workspace: UUID(), database: "other"), preservingResult: true)
        XCTAssertNil(model.result)
        await client.close()
    }
}
