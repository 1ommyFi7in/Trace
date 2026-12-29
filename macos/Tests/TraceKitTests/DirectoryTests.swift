import Foundation
import XCTest
@testable import TraceKit

final class DirectoryTests: XCTestCase {
    func testTeamDecodingFilteringAndLostResponseComparison() throws {
        let legacy = Data(#"{"id":"00000000-0000-4000-8000-000000000001","name":"Анна","role":"Инженер"}"#.utf8)
        let person = try JSONDecoder().decode(TracePerson.self, from: legacy)
        XCTAssertEqual(person.team, "")
        XCTAssertEqual(person.subtitle, "Инженер")
        let team = Data(#"{"id":"00000000-0000-4000-8000-000000000002","name":"Анна","role":"Инженер","team":"Платформа"}"#.utf8)
        let member = try JSONDecoder().decode(TracePerson.self, from: team)
        XCTAssertEqual(member.subtitle, "Инженер · Платформа")
        XCTAssertEqual(member.pickerLabel(in: [person, member]), "Анна · Инженер · Платформа")
        let item = DirectoryItem.person(member)
        var draft = DirectoryDraft(item)
        XCTAssertEqual(draft.team, member.team)
        draft.team = " Платформа "
        XCTAssertTrue(draft.matchesCreated(item))
        draft.team = "Продукт"
        XCTAssertFalse(draft.matchesCreated(item))
        var filters = DirectoryFilters(query: "  АННА ", role: "Инженер", team: "Платформа")
        XCTAssertTrue(filters.matches(item))
        XCTAssertFalse(filters.matches(.person(person)))
        filters.query = "платформ"
        XCTAssertTrue(filters.matches(item))
        filters.role = "Аналитик"
        XCTAssertFalse(filters.matches(item))
        filters = DirectoryFilters()
        XCTAssertFalse(filters.active)
        XCTAssertTrue(filters.matches(.person(person)))
    }

    @MainActor
    func testTeamIsSentOnCreateAndExplicitlyClearedOnEdit() async throws {
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - -; }
        while IFS= read -r line; do
            id=$(field id) || exit 16
            case "$(field method)" in
                people.create)
                    [ "$(field params.team)" = "Платформа" ] || exit 17
                    card='{"id":"'"$(field params.id)"'","name":"Анна","role":"","team":"Платформа"}' ;;
                people.update)
                    value=$(field params.patch.team) || exit 18
                    [ -z "$value" ] || exit 19
                    card='{"id":"'"$(field params.id)"'","name":"Анна","role":""}' ;;
                *) exit 20 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$card"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let id = UUID()
        var draft = DirectoryDraft()
        draft.title = "Анна"
        draft.team = "Платформа"
        let saved = try await client.saveDirectoryItem(.people, draft: draft, newID: id)
        draft = DirectoryDraft(saved)
        XCTAssertEqual(draft.team, "Платформа")
        draft.team = ""
        let cleared = try await client.saveDirectoryItem(.people, draft: draft, newID: UUID())
        XCTAssertEqual(cleared.id, id)
        XCTAssertEqual(DirectoryDraft(cleared).team, "")
        await client.close()
    }

    @MainActor
    func testCardsOpenTheSameEntryAndCompletedScope() async throws {
        let script = #"""
        person='{"id":"00000000-0000-4000-8000-000000000001","name":"Человек","role":"Роль","archivedAt":null}'
        project='{"id":"00000000-0000-4000-8000-000000000002","title":"Проект","archivedAt":null,"state":"active"}'
        entry='{"id":"00000000-0000-4000-8000-000000000003","kind":"decision","body":"Решение","private":false,"participants":[],"doneAt":"2027-01-02T03:04:05Z","createdAt":"2027-01-02T03:04:05Z","updatedAt":"2027-01-02T03:04:05Z","revision":2}'
        while IFS= read -r line; do
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
            method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 16
            case "$method" in
                people.list) data='{"items":['"$person"'],"nextCursor":null}' ;;
                projects.list) data='{"items":['"$project"'],"nextCursor":null}' ;;
                projects.summary)
                    [ "$(printf '%s' "$line" | /usr/bin/plutil -extract params.id raw -o - -)" = "00000000-0000-4000-8000-000000000002" ] || exit 20
                    data='{"projectId":"00000000-0000-4000-8000-000000000002","asOf":"2027-01-02T03:04:05Z","openActions":0,"openWaiting":0,"overdue":0,"nextMeeting":null,"items":[]}' ;;
                entries.list)
                    case "$line" in
                       *'"personId"'*|*'"projectId"'*) data='{"items":['"$entry"'],"nextCursor":null}' ;;
                       *'"status":"completed"'*) data='{"items":[],"nextCursor":null}' ;;
                       *) exit 17 ;;
                    esac ;;
                entries.get)
                    entry_id=$(printf '%s' "$line" | /usr/bin/plutil -extract params.id raw -o - -) || exit 16
                    [ "$entry_id" = "00000000-0000-4000-8000-000000000003" ] || exit 18
                    data="$entry" ;;
                *) exit 19 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        await model.people.refresh()
        let person = try XCTUnwrap(model.people.items.first)
        await model.people.choose(person.id)
        let relation = try XCTUnwrap(model.people.linkedEntries.first)
        await model.projects.refresh()
        let project = try XCTUnwrap(model.projects.items.first)
        await model.projects.choose(project.id)
        XCTAssertEqual(model.projects.tab, .summary)
        XCTAssertEqual(model.projects.summary?.projectId, project.id)
        XCTAssertTrue(model.projects.linkedEntries.isEmpty)
        await model.projects.changeTab(.open)
        XCTAssertNil(model.projects.summary)
        let decision = try XCTUnwrap(model.projects.linkedEntries.first)
        XCTAssertEqual(EntryDestination(relation), EntryDestination(decision))

        await model.openLinkedEntry(EntryDestination(relation))
        XCTAssertEqual(model.section, .inbox)
        XCTAssertEqual(model.inbox.selection, decision.id)
        XCTAssertEqual(model.inbox.selected?.revision, 2)
        XCTAssertEqual(model.inbox.status, .completed)
        await model.close()
    }

    @MainActor
    func testEmptyDirectoryHasNoSelectionOrError() async {
        let script = #"""
        IFS= read -r line
        id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        printf '{"v":1,"id":"%s","ok":true,"result":{"items":[],"nextCursor":null}}\n' "$id"
        IFS= read -r ignored
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = DirectoryModel(kind: .people, client: client)
        await model.refresh()
        XCTAssertEqual(model.items, [])
        XCTAssertNil(model.selected)
        XCTAssertNil(model.cursor)
        XCTAssertNil(model.error)
        XCTAssertFalse(model.busy)
        await client.close()
    }
}
