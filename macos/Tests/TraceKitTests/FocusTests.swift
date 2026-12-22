import Foundation
import XCTest
@testable import TraceKit

final class FocusTests: XCTestCase {
    func testDatesPatchDoesNotRoundUnchangedDueAndClearsExplicitly() throws {
        let entry = try JSONDecoder().decode(TraceEntry.self, from: Data(Self.entry.utf8))
        var draft = FocusDatesDraft(entry)
        XCTAssertTrue(draft.patch.isEmpty)
        draft.hasFollowUp = true
        draft.followUp = try XCTUnwrap(focusDate("2026-03-08T08:00:00Z"))
        let followOnly = try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft.patch)) as? [String: Any]
        XCTAssertNil(followOnly?["dueAt"])
        XCTAssertEqual(focusDate(followOnly?["followUpAt"] as? String), draft.followUp)

        draft.hasDue = false
        let removal = try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft.patch)) as? [String: Any]
        XCTAssertTrue(removal?["dueAt"] is NSNull)
    }

    @MainActor
    func testCompletionRefreshesFocusModelWithoutRestart() async throws {
        let script = #"""
        IFS= read -r line
        id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        entry='{"id":"00000000-0000-4000-8000-000000000001","kind":"waiting","body":"Фокус","private":false,"participants":[],"createdAt":"2026-03-08T04:00:00Z","updatedAt":"2026-03-08T04:00:00Z","revision":1}'
        printf '{"v":1,"id":"%s","ok":true,"result":{"overdue":[],"today":[],"followUp":[],"undated":[%s],"nextCursor":null}}\n' "$id" "$entry"
        IFS= read -r line
        id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 16
        [ "$method" = entries.complete ] || exit 17
        printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$entry"
        IFS= read -r line
        id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 16
        [ "$method" = focus.list ] || exit 18
        printf '{"v":1,"id":"%s","ok":true,"result":{"overdue":[],"today":[],"followUp":[],"undated":[],"nextCursor":null}}\n' "$id"
        IFS= read -r ignored
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = FocusModel(client: client, preferences: nil)
        await model.refresh()
        let item = try XCTUnwrap(model.groups[.undated]?.first)
        await model.toggleDone(item)
        XCTAssertEqual(model.groups.values.flatMap { $0 }.count, 0)
        XCTAssertNil(model.error)
        XCTAssertNil(model.editError)
        XCTAssertTrue(model.didLoad)
        await client.close()
    }

    private static let entry = #"{"id":"00000000-0000-4000-8000-000000000001","kind":"action","body":"Срок","private":false,"participants":[],"dueAt":"2026-03-08T05:00:00.123456Z","createdAt":"2026-03-08T04:00:00Z","updatedAt":"2026-03-08T04:00:00Z","revision":1}"#
}
