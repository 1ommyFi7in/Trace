import Foundation
import XCTest
@testable import TraceKit

final class InboxTests: XCTestCase {
    @MainActor
    func testConflictKeepsBothVersionsUntilSelection() async throws {
        let script = #"""
        respond() {
            IFS= read -r line
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
            printf '{"v":1,"id":"%s",%s}\n' "$id" "$1"
        }
        entry='{"id":"00000000-0000-4000-8000-000000000001","kind":"inbox","body":"Оригинал","private":false,"participants":[],"createdAt":"2027-01-02T03:04:05Z","updatedAt":"2027-01-02T03:04:05Z","revision":1}'
        respond '"ok":true,"result":{"items":['"$entry"'],"nextCursor":null}'
        respond '"ok":false,"error":{"code":"CONFLICT","message":"Ревизия уже изменилась.","retryable":false}'
        latest='{"id":"00000000-0000-4000-8000-000000000001","kind":"inbox","body":"Версия из базы","private":false,"participants":[],"createdAt":"2027-01-02T03:04:05Z","updatedAt":"2027-01-02T03:04:06Z","revision":2}'
        respond '"ok":true,"result":'"$latest"
        IFS= read -r ignored
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let inbox = InboxModel(client: client)
        await inbox.refresh()
        let id = try XCTUnwrap(inbox.items.first?.id)
        inbox.selection = id
        inbox.choose(id)
        inbox.editor.body = "Мой черновик"
        await inbox.saveEdit()
        XCTAssertEqual(inbox.editor.body, "Мой черновик")
        XCTAssertEqual(inbox.conflictingVersion?.body, "Версия из базы")
        XCTAssertEqual(inbox.selected?.revision, 1)
        inbox.chooseConflictVersion(keepDraft: true)
        XCTAssertEqual(inbox.editor.body, "Мой черновик")
        XCTAssertEqual(inbox.selected?.revision, 2)
        XCTAssertNil(inbox.conflictingVersion)
        await client.close()
    }
}
