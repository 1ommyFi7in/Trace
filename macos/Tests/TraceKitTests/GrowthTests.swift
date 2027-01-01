import AppKit
import XCTest
@testable import TraceKit

@MainActor
final class GrowthTests: XCTestCase {
    private let target = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!

    func testLegacyGrowthRequiresGradesAndValidatesTrimmedByteLimits() throws {
        let json = """
        {"id":"\(target)","personId":"\(target)","status":"draft","link":"","notes":"","materials":"","revision":1,"updatedAt":""}
        """
        var item = try JSONDecoder().decode(GrowthRequest.self, from: Data(json.utf8))
        XCTAssertEqual([item.gradeFrom, item.gradeTo, item.professionFrom, item.professionTo], ["", "", "", ""])
        XCTAssertTrue(item.missingGrades)
        XCTAssertNotNil(item.validation)
        item.gradeFrom = "  " + String(repeating: "Я", count: 64)
        item.gradeTo = " \n "
        XCTAssertNotNil(item.validation)
        item.gradeTo = "Ведущий"
        item.professionFrom = "  " + String(repeating: "Я", count: 256)
        XCTAssertNil(item.validation)
        item.professionTo = item.professionFrom + "я"
        XCTAssertNotNil(item.validation)
        item.professionFrom = ""
        item.professionTo = "Разработчик"
        XCTAssertNil(item.validation)
        item.gradeFrom += "я"
        XCTAssertNotNil(item.validation)
        item.gradeFrom = "Старший"
        XCTAssertEqual(item.transition, "Старший → Разработчик · Ведущий")
    }

    func testLockedRowDiscardsAllFieldsExceptID() throws {
        let json = """
        {"items":[
          {"id":"\(target)","type":"growth","title":"","subtitle":"","completed":false},
          {"id":"\(target)","type":"growth","title":"Скрыто","subtitle":"Скрыто","kind":"review",
           "completed":true,"preview":{"text":"Скрыто","related":[]}}
        ]}
        """
        let page = try JSONDecoder().decode(SharedSearchPage.self, from: Data(json.utf8))
        let item = try XCTUnwrap(page.items.first)
        XCTAssertEqual(item, page.items.last)
        XCTAssertEqual(item.id, target)
        XCTAssertEqual(item.title, "Заявка на Т-Рост")
        XCTAssertEqual(item.context, "Заблокировано")
        XCTAssertEqual(item.style.symbol, "lock.fill")
        XCTAssertEqual(item.subtitle, "")
        XCTAssertNil(item.kind)
        XCTAssertFalse(item.completed)
        XCTAssertNil(item.preview)
        XCTAssertTrue(item.linkedCards.isEmpty)
        XCTAssertEqual(SharedSearchFilter.growth.applying(to: "проект"), "тип:заявка проект")
    }

    func testSearchNegotiatesFirstPageAndKeepsCursorFormat() async throws {
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        while IFS= read -r line; do
            id=$(field id) || exit 1
            [ "$(field method)" = "search.shared" ] || exit 2
            query=$(field params.query)
            growth=$(field params.includeGrowth)
            preview=$(field params.preview)
            cursor=$(field params.cursor)
            case "$query:$growth:$preview:$cursor" in
                new:true:true:|new:true:true:next|old::true:|old::true:next|legacy:::|legacy:::next)
                    printf '{"v":1,"id":"%s","ok":true,"result":{"items":[],"nextCursor":"next"}}\n' "$id" ;;
                old:true:true:|legacy:true:true:|legacy::true:)
                    printf '{"v":1,"id":"%s","ok":false,"error":{"code":"VALIDATION","message":"Synthetic","retryable":false}}\n' "$id" ;;
                *) exit 3 ;;
            esac
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        for (query, expected) in [("new", SharedSearchFormat.growth), ("old", .preview), ("legacy", .legacy)] {
            let first = try await client.sharedSearch(query, cursor: nil, format: .growth)
            XCTAssertEqual(first.format, expected)
            let more = try await client.sharedSearch(query, cursor: first.nextCursor, format: first.format)
            XCTAssertEqual(more.format, expected)
        }
        await client.close()
    }

    #if DEBUG && !TRACE_RELEASE_SMOKE
    func testInterruptedSaveRebasesOnlyExactNextRevision() async throws {
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - -; }
        saved=0
        while IFS= read -r line; do
            id=$(field id) || exit 1
            case "$(field method)" in
                growth.list)
                    if [ "$saved" = 0 ]; then
                        data='{"items":[]}'
                    else
                        data='{"items":['"$1"']}'
                    fi ;;
                people.list) data='{"items":[]}' ;;
                growth.save)
                    [ "$(field params.expectedRevision)" = "$saved" ] || exit 2
                    [ "$(field params.gradeFrom)" = "G1" ] || exit 4
                    [ "$(field params.gradeTo)" = "G2" ] || exit 5
                    [ "$(field params.professionFrom)" = "Analyst" ] || exit 6
                    [ "$(field params.professionTo)" = "Engineer" ] || exit 7
                    saved=$((saved + 1))
                    data=$1
                    if [ "$saved" = 2 ]; then data=$2; fi ;;
                *) exit 3 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let person = UUID()
        func record(id: UUID, revision: Int, notes: String) -> String {
            """
            {"id":"\(id)","personId":"\(person)","status":"review","gradeFrom":"G1","gradeTo":"G2","professionFrom":"Analyst","professionTo":"Engineer","link":"https://example.test","notes":"\(notes)","materials":"Текст","revision":\(revision),"updatedAt":"2027-01-01T00:00:00Z"}
            """
        }
        let next = record(id: target, revision: 2, notes: "Правка")
        for scenario in ["same", "otherID", "otherRevision", "otherContent", "unsaved"] {
            let first = record(id: scenario == "otherID" ? UUID() : target,
                               revision: scenario == "otherRevision" ? 2 : 1,
                               notes: scenario == "otherContent" ? "Другой текст" : "Сохранено")
            let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"),
                                    arguments: ["-c", script, "fixture", first, next])
            let model = GrowthModel(client: client)
            model.setScope(.init(workspace: UUID(), database: "synthetic"))
            model.testAuthentication = { true }
            model.advanceTime(seconds: 0)
            await model.unlock()
            let draft = GrowthDraft(GrowthRequest(id: target, personId: person, status: .review,
                                                  gradeFrom: " G1 ", gradeTo: " G2 ",
                                                  professionFrom: " Analyst ", professionTo: " Engineer ",
                                                  link: " https://example.test ", notes: "Сохранено", materials: "Текст"))
            model.editor = draft
            let save = Task { await model.save(draft.draft) }
            let deadline = ContinuousClock.now + .seconds(2)
            while !model.busy && ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertTrue(model.busy)
            model.advanceTime(seconds: 600)
            await save.value
            XCTAssertFalse(model.authenticated)
            XCTAssertTrue(model.items.isEmpty)
            if scenario == "unsaved" { draft.draft.notes = "Ввод" }
            await model.unlock()
            XCTAssertNil(model.error)
            XCTAssertEqual(model.items.count, 1)
            XCTAssertTrue(model.editor === draft)
            if scenario == "same" {
                for query in ["G1", "G2", "Analyst", "Engineer"] {
                    model.query = query
                    XCTAssertEqual(model.visible.map(\.id), [target])
                }
                XCTAssertEqual(draft.original.revision, 1)
                XCTAssertEqual(draft.draft.revision, 1)
                XCTAssertEqual(draft.draft.notes, "Сохранено")
                draft.draft.notes = "Правка"
                await model.save(draft.draft)
                XCTAssertNil(model.saveError)
                XCTAssertEqual(model.items.first?.revision, 2)
                XCTAssertNil(model.editor)
            } else {
                XCTAssertEqual(draft.draft.revision, 0)
                XCTAssertEqual(draft.draft.notes, scenario == "unsaved" ? "Ввод" : "Сохранено")
            }
            await client.close()
        }
    }

    func testDenialAndLateApprovalNeverReadPrivateData() async {
        let client = CoreClient(executable: URL(fileURLWithPath: "/usr/bin/false"))
        let model = GrowthModel(client: client)
        model.testAuthentication = { true }
        model.requestAccess(to: target)
        await model.unlock()
        XCTAssertFalse(model.authenticated)
        XCTAssertFalse(model.canUnlock)
        XCTAssertNil(model.accessRequest)
        model.setScope(.init(workspace: UUID(), database: "first"))
        model.requestAccess(to: target)
        model.testAuthentication = { false }
        await model.unlock()
        await model.load()
        XCTAssertFalse(model.authenticated)
        XCTAssertNotNil(model.error)
        XCTAssertNil(model.editor)
        model.testAuthentication = {
            model.setScope(.init(workspace: UUID(), database: "second"))
            return true
        }
        await model.unlock()
        XCTAssertFalse(model.authenticated)
        XCTAssertNil(model.error)
        XCTAssertNil(model.accessRequest)
        XCTAssertTrue(model.items.isEmpty)
        let child = await client.childIdentifier()
        XCTAssertNil(child)
        await client.close()
    }

    func testSearchReusesAccessUntilDeadlineAndOpensOnlyExactID() async throws {
        let script = #"""
        reads=0
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - -; }
        while IFS= read -r line; do
            id=$(field id) || exit 1
            case "$(field method)" in
                hello) data='{"protocol":1,"profile":"dev","build":"test"}' ;;
                health) data='{"connected":true,"schema":3,"workspace":"00000000-0000-4000-8000-000000000003","profile":"dev","database":"test"}' ;;
                growth.list)
                    [ "$(field params.private)" = "true" ] || exit 2
                    reads=$((reads + 1))
                    if [ "$reads" = 4 ]; then
                        printf '{"v":1,"id":"%s","ok":false,"error":{"code":"DB_UNAVAILABLE","message":"Synthetic","retryable":true}}\n' "$id"
                        continue
                    fi
                    first='{"id":"00000000-0000-4000-8000-000000000001","personId":"00000000-0000-4000-8000-000000000003","status":"draft","link":"","notes":"Первый","materials":"","revision":1,"updatedAt":"2027-01-02T00:00:00Z"}'
                    second='{"id":"00000000-0000-4000-8000-000000000002","personId":"00000000-0000-4000-8000-000000000003","status":"draft","link":"","notes":"Второй","materials":"","revision":1,"updatedAt":"2027-01-01T00:00:00Z"}'
                    data='{"items":['"$first"','"$second"']}' ;;
                people.list) data='{"items":[]}' ;;
                *) exit 3 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let workspace = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        await workspace.refresh()
        let scope = try XCTUnwrap(workspace.sharedSearchScope)
        let growth = workspace.growth
        workspace.openLinkedGrowth(target, scope: .init(workspace: scope.workspace, database: "other"))
        XCTAssertNotEqual(workspace.section, .growth)
        workspace.section = .growth
        growth.testAuthentication = { true }
        growth.advanceTime(seconds: 0)
        await growth.unlock()
        XCTAssertNil(growth.error)
        XCTAssertEqual(growth.items.count, 2)
        XCTAssertNil(growth.editor)
        growth.testAuthentication = { false }
        let initialRequest = growth.accessRequest
        await workspace.refresh()
        XCTAssertNotNil(growth.accessRequest)
        XCTAssertNotEqual(growth.accessRequest, initialRequest)
        await growth.unlock()
        XCTAssertTrue(growth.authenticated)
        XCTAssertEqual(growth.items.count, 2)
        growth.query = "Первый"
        let first = growth.accessRequest
        growth.advanceTime(seconds: 599)
        workspace.openLinkedGrowth(target, scope: scope)
        XCTAssertNotEqual(growth.accessRequest, first)
        XCTAssertFalse(growth.authenticated)
        XCTAssertTrue(growth.items.isEmpty)
        XCTAssertEqual(growth.query, "")
        growth.testAuthentication = { throw CancellationError() }
        await growth.unlock()
        XCTAssertTrue(growth.authenticated)
        XCTAssertEqual(growth.editor?.id, target)
        XCTAssertEqual(growth.editor?.draft.notes, "Второй")
        growth.editor?.draft.notes = "Черновик"
        growth.advanceTime(seconds: 1)
        XCTAssertFalse(growth.authenticated)
        XCTAssertTrue(growth.items.isEmpty)
        XCTAssertEqual(growth.editor?.draft.notes, "Черновик")
        XCTAssertNil(growth.accessRequest)
        XCTAssertFalse(workspace.canRefresh)
        let attempts = workspace.attempts
        await workspace.refresh()
        XCTAssertEqual(workspace.attempts, attempts)
        growth.testAuthentication = { false }
        await growth.unlock()
        XCTAssertFalse(growth.authenticated)
        XCTAssertTrue(growth.items.isEmpty)
        growth.testAuthentication = { true }
        await growth.unlock()
        XCTAssertTrue(growth.authenticated)
        XCTAssertNotNil(growth.error)
        XCTAssertEqual(growth.editor?.draft.notes, "Черновик")
        await growth.load()
        XCTAssertNil(growth.error)
        XCTAssertEqual(growth.items.count, 2)
        XCTAssertEqual(growth.editor?.draft.notes, "Черновик")
        workspace.section = .people
        XCTAssertTrue(workspace.canRefresh)
        XCTAssertNil(growth.editor)
        XCTAssertFalse(growth.authenticated)
        XCTAssertTrue(growth.items.isEmpty)
        growth.testAuthentication = { false }
        await workspace.refresh()
        workspace.openLinkedGrowth(UUID(), scope: scope)
        await growth.unlock()
        XCTAssertTrue(growth.authenticated)
        XCTAssertNil(growth.editor)
        XCTAssertNotNil(growth.error)
        workspace.openLinkedGrowth(target, scope: scope)
        await growth.unlock()
        XCTAssertEqual(growth.editor?.id, target)
        workspace.section = .people
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        workspace.attachWorkspaceWindow(window)
        workspace.workspaceWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        workspace.openLinkedGrowth(target, scope: scope)
        await growth.unlock()
        XCTAssertFalse(growth.authenticated)
        growth.testAuthentication = { true }
        await growth.unlock()
        XCTAssertTrue(growth.authenticated)
        workspace.section = .people
        growth.testAuthentication = { false }
        growth.setScope(.init(workspace: scope.workspace, database: "other"))
        XCTAssertNil(growth.editor)
        XCTAssertTrue(growth.items.isEmpty)
        growth.requestAccess()
        await growth.unlock()
        XCTAssertFalse(growth.authenticated)
        growth.testAuthentication = { true }
        await growth.unlock()
        XCTAssertTrue(growth.authenticated)
        growth.leaveSection()
        growth.testAuthentication = { false }
        await workspace.close()
        growth.requestAccess()
        await growth.unlock()
        XCTAssertFalse(growth.authenticated)
    }
    #endif
}
