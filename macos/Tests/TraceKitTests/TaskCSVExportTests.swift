import Foundation
import XCTest
@testable import TraceKit

final class TaskCSVExportTests: XCTestCase {
    @MainActor
    func testExportUsesOnlyPathAndDoesNotReplaceBackupStatus() async {
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        while IFS= read -r line; do
            id=$(field id) || exit 1
            [ "$(field method)" = tasks.exportCSV ] || exit 2
            [ "$(field params.path)" = "/tmp/trace-tasks.csv" ] || exit 3
            [ "$(field params)" = path ] || exit 4
            /bin/sleep 0.1
            printf '{"v":1,"id":"%s","ok":true,"result":{"path":"/tmp/trace-tasks.csv","count":3}}\n' "$id"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = TransferModel(client: client, preferences: nil)
        let file = URL(fileURLWithPath: "/tmp/trace-tasks.csv")
        let task = Task { await model.exportTasks(to: file) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !model.busy && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(model.busy)
        await model.exportTasks(to: URL(fileURLWithPath: "/tmp/other.csv"))
        await model.cancel()
        XCTAssertFalse(model.cancelling)
        await task.value
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.notice, "CSV сохранён. Задач: 3.")
        XCTAssertNil(model.lastExportAt)
        XCTAssertNil(model.lastExportURL)
        await client.close()
    }

    @MainActor
    func testConflictsAndMalformedReceiptsCannotReportSuccess() async {
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        while IFS= read -r line; do
            id=$(field id) || exit 1
            case "$(field params.path)" in
                /tmp/existing.csv)
                    result='"ok":false,"error":{"code":"CONFLICT","message":"Файл уже существует.","retryable":false}' ;;
                /tmp/negative.csv)
                    result='"ok":true,"result":{"path":"/tmp/negative.csv","count":-1}' ;;
                /tmp/mismatch.csv)
                    result='"ok":true,"result":{"path":"/tmp/other.csv","count":1}' ;;
                *) exit 2 ;;
            esac
            printf '{"v":1,"id":"%s",%s}\n' "$id" "$result"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = TransferModel(client: client, preferences: nil)
        await model.exportTasks(to: URL(fileURLWithPath: "/tmp/existing.csv"))
        XCTAssertEqual(model.problemCode, "CONFLICT")
        XCTAssertEqual(model.failure, "Файл уже существует.")
        XCTAssertNil(model.notice)
        for name in ["negative", "mismatch"] {
            await model.exportTasks(to: URL(fileURLWithPath: "/tmp/\(name).csv"))
            XCTAssertFalse(model.busy)
            XCTAssertNil(model.notice)
            XCTAssertNotNil(model.failure)
        }
        await client.close()
    }
}
