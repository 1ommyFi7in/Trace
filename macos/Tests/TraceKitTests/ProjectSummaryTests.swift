import Foundation
import XCTest
@testable import TraceKit

final class ProjectSummaryTests: XCTestCase {
    @MainActor
    func testEditingAndArchivingRefreshCurrentSummary() async throws {
        let script = #"""
        project=00000000-0000-4000-8000-000000000001
        card='{"id":"'"$project"'","title":"Test","state":"active"}'
        attempt=0
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - -; }
        while IFS= read -r line; do
            id=$(field id) || exit 16
            method=$(field method) || exit 17
            if [ "$method" != projects.list ]; then
                [ "$(field params.id)" = "$project" ] || exit 18
            fi
            case "$method" in
                projects.list) data='{"items":['"$card"']}' ;;
                projects.update)
                    card='{"id":"'"$project"'","title":"Edited","state":"active"}'
                    data=$card ;;
                projects.archive)
                    data='{"id":"'"$project"'","title":"Edited","state":"active","archivedAt":"2027-01-02T03:04:05Z"}'
                    card='' ;;
                projects.summary)
                    attempt=$((attempt + 1))
                    if [ "$attempt" = 2 ]; then
                        printf '{"v":1,"id":"%s","ok":false,"error":{"code":"IO","message":"Synthetic failure","retryable":true}}\n' "$id"
                        continue
                    fi
                    data='{"projectId":"'"$project"'","asOf":"2027-01-02T03:04:0'"$attempt"'Z","openActions":0,"openWaiting":0,"overdue":0,"nextMeeting":null,"items":[]}' ;;
                *) exit 19 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = DirectoryModel(kind: .projects, client: client)
        await model.refresh()
        let original = try XCTUnwrap(model.items.first)
        await model.choose(original.id)
        XCTAssertEqual(model.summary?.projectId, original.id)
        var draft = DirectoryDraft(original)
        draft.title = "Edited"
        let saved = await model.save(draft, newID: UUID())
        XCTAssertTrue(saved)
        XCTAssertEqual(model.selected?.title, "Edited")
        XCTAssertNil(model.summary)
        XCTAssertEqual(model.relatedError, "Synthetic failure")
        await model.changeTab(.summary)
        XCTAssertNil(model.relatedError)
        XCTAssertEqual(model.summary?.projectId, original.id)
        await model.archive()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.selected?.archived, true)
        XCTAssertEqual(model.summary?.projectId, original.id)
        XCTAssertEqual(model.summary?.asOf, "2027-01-02T03:04:04Z")
        XCTAssertNil(model.relatedError)
        XCTAssertFalse(model.busy)
        await client.close()
    }

    @MainActor
    func testRetrySelectionAndResetDiscardStaleSummaries() async throws {
        let signal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: signal) }
        let script = #"""
        a=00000000-0000-4000-8000-000000000001
        b=00000000-0000-4000-8000-000000000002
        attempt=0
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - -; }
        while IFS= read -r line; do
            id=$(field id) || exit 16
            case "$(field method)" in
                projects.list)
                    data='{"items":[{"id":"'"$a"'","title":"Test","state":"active"},{"id":"'"$b"'","title":"Test","state":"active"}]}' ;;
                projects.summary)
                    project=$(field params.id) || exit 17
                    attempt=$((attempt + 1))
                    case "$attempt:$project" in
                        1:$a)
                            printf '{"v":1,"id":"%s","ok":false,"error":{"code":"IO","message":"Synthetic failure","retryable":true}}\n' "$id"
                            continue ;;
                        2:$a|4:$b)
                            data='{"projectId":"'"$b"'","asOf":"2027-01-02T03:04:05Z","openActions":0,"openWaiting":0,"overdue":0,"nextMeeting":null,"items":[]}' ;;
                        3:$a|5:$a)
                            if [ "$attempt" = 5 ]; then
                                touch "$1" || exit 18
                                sleep 0.3
                            fi
                            data='{"projectId":"'"$a"'","asOf":"2027-01-02T03:04:05Z","openActions":25,"openWaiting":1,"overdue":1,
                                "nextMeeting":{"id":"00000000-0000-4000-8000-000000000003","title":"Meeting","at":"2027-01-03T03:04:05Z"},
                                "items":[{"id":"00000000-0000-4000-8000-000000000004","title":"Task","kind":"action","ownerId":"00000000-0000-4000-8000-000000000005","ownerName":"Owner","dueAt":"2027-01-01T03:04:05.123Z","followUpAt":"2027-01-02T03:04:05Z"}]}'
                            data=$(printf '%s' "$data" | tr -d '\n') ;;
                        *) exit 19 ;;
                    esac ;;
                *) exit 20 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"),
                                arguments: ["-c", script, "test", signal.path])
        let model = DirectoryModel(kind: .projects, client: client)
        await model.refresh()
        let first = try XCTUnwrap(model.items.first)
        let second = try XCTUnwrap(model.items.last)
        await model.choose(first.id)
        XCTAssertEqual(model.relatedError, "Synthetic failure")
        XCTAssertNil(model.summary)
        await model.changeTab(.summary)
        XCTAssertNotNil(model.relatedError)
        XCTAssertNil(model.summary)
        await model.changeTab(.summary)
        XCTAssertNil(model.relatedError)
        let summary = try XCTUnwrap(model.summary)
        XCTAssertEqual(summary.projectId, first.id)
        XCTAssertEqual(summary.openActions, 25)
        XCTAssertEqual(summary.openWaiting, 1)
        XCTAssertEqual(summary.overdue, 1)
        XCTAssertEqual(summary.nextMeeting?.title, "Meeting")
        XCTAssertEqual(summary.items.first?.ownerName, "Owner")
        XCTAssertEqual(summary.items.first?.dueAt, "2027-01-01T03:04:05.123Z")
        XCTAssertEqual(summary.items.first?.followUpAt, "2027-01-02T03:04:05Z")
        await model.choose(second.id)
        XCTAssertEqual(model.summary?.projectId, second.id)
        XCTAssertTrue(model.summary?.items.isEmpty == true)
        XCTAssertNil(model.summary?.nextMeeting)

        let pending = Task { await model.choose(first.id) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: signal.path) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: signal.path))
        XCTAssertTrue(model.busy)
        XCTAssertNil(model.summary)
        model.reset()
        await pending.value
        XCTAssertNil(model.summary)
        XCTAssertNil(model.relatedError)
        XCTAssertNil(model.selected)
        XCTAssertFalse(model.busy)
        await client.close()
    }
}
