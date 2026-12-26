import Foundation
import XCTest
@testable import TraceKit

final class ProjectMaterialsTests: XCTestCase {
    @MainActor
    func testPagingSelectionAndMarkdown() async throws {
        let script = #"""
        project=00000000-0000-4000-8000-000000000001
        owner=00000000-0000-4000-8000-000000000002
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - -; }
        entry() {
            printf '{"id":"00000000-0000-4000-8000-0000000000%s","projectId":"%s","kind":"%s","body":"%s","private":%s,"participants":[],"createdAt":"%s","updatedAt":"%s","revision":1%s}' "$1" "$2" "$3" "$4" "$5" "$6" "$6" "$7"
        }
        today=2026-12-26T08:00:00Z
        old=2026-12-16T08:00:00Z
        while IFS= read -r line; do
            id=$(field id) || exit 16
            case "$(field method)" in
                entries.list)
                    [ "$(field params.filters.projectId)" = "$project" ] && [ "$(field params.filters.private)" = false ] || exit 17
                    if [ "$(field params.cursor 2>/dev/null)" = next ]; then
                        data='{"items":['
                        data="$data$(entry 12 "$project" risk Риск false "$today"),"
                        data="$data$(entry 13 "$project" decision Решение false "$old"),"
                        data="$data$(entry 14 "$project" action Готово false "$old" ',"doneAt":"2026-12-20T00:00:00Z"'),"
                        data="$data$(entry 17 "$project" decision Утверждено false "$today" ',"doneAt":"2026-12-26T09:00:00Z"')"
                        data="$data]}"
                    else
                        data='{"items":['
                        data="$data$(entry 10 "$project" action Проверить false "$today" ',"ownerId":"'"$owner"'","dueAt":"2026-12-27T09:30:00Z"'),"
                        data="$data$(entry 11 "$project" waiting Ответ false "$today"),"
                        data="$data$(entry 15 "$project" action Личное true "$today"),"
                        data="$data$(entry 16 "$owner" action Чужое false "$today")"
                        data="$data"'], "nextCursor":"next"}'
                    fi ;;
                people.list)
                    [ "$(field params.projectId)" = "$project" ] && [ "$(field params.includeArchived)" = true ] || exit 18
                    data='{"items":[{"id":"'"$owner"'","name":"Ирина","role":"Редактор"}]}' ;;
                *) exit 19 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let project = try JSONDecoder().decode(TraceProject.self, from: Data(
            #"{"id":"00000000-0000-4000-8000-000000000001","title":"Маяк","state":"active"}"#.utf8
        ))
        let now = try XCTUnwrap(focusDate("2026-12-26T12:00:00Z"))
        let model = ProjectMaterials(project: project, client: client, now: now, zone: .gmt)
        await model.load()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.rows.count, 6)
        model.query = "ирина"
        XCTAssertEqual(model.visible.map(\.entry.body), ["Проверить"])
        model.selectVisible()
        model.query = ""
        model.compose()
        XCTAssertTrue(model.text.contains("Проверить"))
        XCTAssertTrue(model.text.contains("Ирина"))
        XCTAssertTrue(model.text.contains("27.12.2026 09:30"))
        XCTAssertFalse(model.text.contains("Ответ"))
        model.text += "\nМой комментарий"
        model.mode = .report
        XCTAssertTrue(model.text.contains("Мой комментарий"))
        XCTAssertEqual(model.rows.count, 5)
        XCTAssertEqual(model.rows.first { $0.entry.body == "Утверждено" }?.group, .decision)
        model.days = 14
        XCTAssertEqual(model.rows.count, 6)
        model.selectVisible()
        model.compose()
        XCTAssertTrue(model.text.contains("## Решения"))
        XCTAssertTrue(model.text.contains("Утверждено"))
        XCTAssertTrue(model.text.contains("## Завершено"))
        XCTAssertFalse(model.text.contains("Личное"))
        XCTAssertFalse(model.text.contains("Чужое"))
        model.mode = .blockers
        XCTAssertEqual(Set(model.rows.map(\.entry.body)), ["Ответ", "Риск"])
        await client.close()
    }
}
