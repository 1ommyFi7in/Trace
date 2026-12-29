import Foundation
import XCTest
@testable import TraceKit

final class QuarterTests: XCTestCase {
    func testPeriodWireFormatsAndFilterScope() throws {
        let person = UUID()
        let project = UUID()
        var period = QuarterPeriod(year: 2027, quarter: 1, timeZone: "America/New_York")
        func encode() throws -> [String: Any] {
            let request = QuarterParams(period: period, isPrivate: false)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        }

        let legacy = try encode()
        XCTAssertEqual(Set(legacy.keys), ["year", "quarter", "timeZone", "private"])
        XCTAssertEqual(legacy["quarter"] as? Int, 1)
        XCTAssertEqual(period.fileTag, "2027-Q1")

        period.unit = .month
        period.month = 3
        period.personId = person
        period.projectId = project
        let month = try encode()
        XCTAssertEqual(Set(month.keys), ["year", "month", "timeZone", "private", "personId", "projectId"])
        XCTAssertEqual(month["month"] as? Int, 3)
        XCTAssertEqual(month["personId"] as? String, person.uuidString)
        XCTAssertEqual(month["projectId"] as? String, project.uuidString)
        XCTAssertEqual(period.fileTag, "2027-03")

        period.unit = .week
        period.week = try XCTUnwrap(focusDate("2027-03-15T03:59:59Z"))
        let week = try encode()
        XCTAssertEqual(Set(week.keys), ["week", "timeZone", "private", "personId", "projectId"])
        XCTAssertEqual(week["week"] as? String, "2027-03-08")
        XCTAssertEqual(period.fileTag, "2027-03-08")
        period.timeZone = "UTC"
        XCTAssertEqual(period.weekStart, "2027-03-15")
    }

    @MainActor
    func testReloadDropsOffPageSelectionAndInvalidatesEvenUnchangedPreview() async throws {
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        first='{"id":"00000000-0000-4000-8000-000000000001","kind":"inbox","body":"First","private":false,"participants":[],"createdAt":"2027-01-02T10:00:00Z","updatedAt":"2027-01-02T10:00:00Z","revision":1}'
        second='{"id":"00000000-0000-4000-8000-000000000002","kind":"inbox","body":"Second","private":false,"participants":[],"createdAt":"2027-01-01T10:00:00Z","updatedAt":"2027-01-01T10:00:00Z","revision":1}'
        while IFS= read -r line; do
            id=$(field id) || exit 16
            case "$(field method)" in
                quarter.list)
                    if [ "$(field params.cursor)" = second ]; then
                        data='{"items":['"$second"'],"nextCursor":null}'
                    else
                        data='{"items":['"$first"'],"nextCursor":"second"}'
                    fi ;;
                quarter.preview) data='{"markdown":"Synthetic","fingerprint":"approval"}' ;;
                *) exit 17 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = QuarterModel(client: client, isPrivate: false)
        await model.load()
        let first = try XCTUnwrap(model.rows.first?.id)
        model.selected = [first]
        await model.makePreview()
        await model.load(append: true)
        XCTAssertNotNil(model.preview)
        let second = try XCTUnwrap(model.rows.last?.id)
        XCTAssertNotEqual(first, second)
        model.selected.insert(second)
        await model.makePreview()
        let preview = try XCTUnwrap(model.preview)
        await model.load()
        XCTAssertEqual(model.rows.map(\.id), [first])
        XCTAssertEqual(model.selected, [first])
        XCTAssertNil(model.preview)
        let exported = await model.export(to: URL(fileURLWithPath: "/tmp/test-reload.md"),
                                          confirmedPrivate: false, fingerprint: preview.fingerprint)
        XCTAssertFalse(exported)
        XCTAssertNil(model.error)
        await model.makePreview()
        XCTAssertNotNil(model.preview)
        await model.load()
        XCTAssertEqual(model.selected, [first])
        XCTAssertNil(model.preview)
        await client.close()
    }

    @MainActor
    func testChangingScopeDiscardsSelectionAndLatePreview() async {
        let script = #"""
        IFS= read -r line
        id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        /bin/sleep 0.15
        printf '{"v":1,"id":"%s","ok":true,"result":{"markdown":"Synthetic","fingerprint":"approval"}}\n' "$id"
        IFS= read -r ignored
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = QuarterModel(client: client, isPrivate: false)
        model.selected = [UUID()]
        let pending = Task { await model.makePreview() }
        while !model.busy { await Task.yield() }
        model.period.personId = UUID()
        await pending.value
        XCTAssertTrue(model.selected.isEmpty)
        XCTAssertNil(model.preview)
        XCTAssertNil(model.cursor)
        model.selected = [UUID()]
        model.period.unit = .month
        XCTAssertTrue(model.selected.isEmpty)
        model.reset()
        XCTAssertNil(model.period.personId)
        await client.close()
    }
}
