import Foundation
import XCTest
@testable import TraceKit

final class InboxTests: XCTestCase {
    @MainActor
    func testBatchStopsAtFirstConflictAndRefreshesPartialResult() async throws {
        let script = #"""
        request() {
            IFS= read -r line || exit 10
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 11
            method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 12
            [ "$method" = "$1" ] || exit 13
            if [ "$method" = entries.complete ]; then
                entry=$(printf '%s' "$line" | /usr/bin/plutil -extract params.id raw -o - -) || exit 14
                revision=$(printf '%s' "$line" | /usr/bin/plutil -extract params.expectedRevision raw -o - -) || exit 15
                [ "$entry" = "00000000-0000-4000-8000-00000000000$2" ] && [ "$revision" = 1 ] || exit 16
            fi
        }
        respond() { printf '{"v":1,"id":"%s",%s}\n' "$id" "$1"; }
        item() {
            printf '{"id":"00000000-0000-4000-8000-00000000000%s","kind":"inbox","body":"Запись %s","private":false,"participants":[],"createdAt":"2027-01-02T03:04:05Z","updatedAt":"2027-01-02T03:04:05Z","revision":1}' "$1" "$1"
        }
        request entries.list
        respond '"ok":true,"result":{"items":['"$(item 1),$(item 2),$(item 3)"']}'
        request entries.complete 1
        respond '"ok":true,"result":{"id":"00000000-0000-4000-8000-000000000001","kind":"inbox","body":"Запись 1","private":false,"participants":[],"createdAt":"2027-01-02T03:04:05Z","updatedAt":"2027-01-02T03:04:06Z","doneAt":"2027-01-02T03:04:06Z","revision":2}'
        request entries.complete 2
        respond '"ok":false,"error":{"code":"CONFLICT","message":"Ревизия изменилась.","retryable":false}'
        request entries.list
        respond '"ok":true,"result":{"items":['"$(item 2),$(item 3)"']}'
        IFS= read -r ignored
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let inbox = InboxModel(client: client)
        await inbox.refresh()
        let entries = inbox.items
        XCTAssertEqual(entries.count, 3)
        inbox.status = .completed
        await inbox.completeBatch(entries)
        XCTAssertNil(inbox.batchNotice)
        inbox.status = .open
        inbox.privateScope = true
        await inbox.completeBatch(entries)
        XCTAssertNil(inbox.batchNotice)
        inbox.privateScope = false
        inbox.selection = entries.first?.id
        inbox.choose(inbox.selection)
        inbox.editor.body = "Новый черновик"
        await inbox.completeBatch(entries)
        XCTAssertEqual(inbox.editor.body, "Новый черновик")
        XCTAssertNil(inbox.batchNotice)
        inbox.editor.body = entries.first?.body ?? ""
        await inbox.completeBatch(entries)
        XCTAssertEqual(inbox.batchNotice, "Завершено: 1 из 3. Ревизия изменилась.")
        XCTAssertEqual(inbox.items.map(\.id), entries.dropFirst().map(\.id))
        XCTAssertNil(inbox.selection)
        XCTAssertFalse(inbox.batchBusy)
        XCTAssertFalse(inbox.busy)
        await client.close()
    }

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
