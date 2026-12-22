import Foundation
import XCTest
@testable import TraceKit

final class DirectoryNoteTests: XCTestCase {
    @MainActor
    func testPartialNoteRetryUsesSameMarkdownAndNeverCreatesAnotherCard() async throws {
        for kind in [DirectoryKind.people, .projects] {
            let script = #"""
            a=00000000-0000-4000-8000-000000000001
            b=00000000-0000-4000-8000-000000000002
            saved=0
            attempted=0
            field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
            while IFS= read -r line; do
                id=$(field id) || exit 16
                method=$(field method) || exit 17
                case "$method" in
                    people.create|projects.create)
                        [ "$method" = "$1.create" ] && [ "$saved" -eq 0 ] && [ "$(field params.id)" = "$a" ] || exit 18
                        saved=1
                        if [ "$1" = people ]; then
                            card='{"id":"'"$a"'","name":"Synthetic","role":""}'
                        else
                            card='{"id":"'"$a"'","title":"Synthetic","state":"active"}'
                        fi
                        data=$card
                        ;;
                    entries.create)
                        [ "$(field params.id)" = "$b" ] &&
                        [ "$(field params.body)" = "## Synthetic note" ] &&
                        [ "$(field params.kind)" = "inbox" ] &&
                        [ "$(field params.private)" = "false" ] || exit 19
                        if [ "$1" = people ]; then
                            [ "$(field params.participants.0)" = "$a" ] || exit 20
                        else
                            [ "$(field params.projectId)" = "$a" ] || exit 21
                        fi
                        if [ "$attempted" -eq 0 ]; then
                            attempted=1
                            printf '{"v":1,"id":"%s","ok":false,"error":{"code":"IO","message":"Synthetic failure","retryable":true}}\n' "$id"
                            continue
                        fi
                        data='{"id":"'"$b"'","revision":1}'
                        ;;
                    people.list|projects.list)
                        data='{"items":['"$card"']}'
                        ;;
                    entries.list) data='{"items":[]}' ;;
                    *) exit 27 ;;
                esac
                printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
            done
            """#
            let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"),
                                    arguments: ["-c", script, "test", kind.rawValue])
            let model = DirectoryModel(kind: kind, client: client)
            let card = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
            let note = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000002"))
            var draft = DirectoryDraft()
            draft.title = "Synthetic"
            let first = await model.save(draft, newID: card, note: "## Synthetic note", noteID: note)
            XCTAssertFalse(first)
            XCTAssertTrue(model.linkedNotePending)
            XCTAssertEqual(model.selected?.id, card)
            XCTAssertTrue(model.formError?.contains("Карточка сохранена") == true)
            let second = await model.save(draft, newID: card, note: "Changed text", noteID: UUID())
            XCTAssertTrue(second, model.formError ?? "")
            XCTAssertFalse(model.linkedNotePending)
            XCTAssertNil(model.formError)
            await client.close()
        }
    }
}
