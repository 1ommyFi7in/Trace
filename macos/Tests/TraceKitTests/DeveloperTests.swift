#if DEBUG
import XCTest
@testable import TraceKit

final class DeveloperTests: XCTestCase {
    @MainActor
    func testConnectionRetryWaitsForBackgroundDiagnostics() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trace-diagnostics-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = directory.appendingPathComponent("started")
        let finish = directory.appendingPathComponent("finish")
        let script = #"""
        while IFS= read -r line; do
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
            method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 17
            case "$method" in
                dev.diagnostics)
                    /usr/bin/touch "$1/started"
                    while [ ! -f "$1/finish" ]; do /bin/sleep 0.01; done
                    data='{"coreVersion":"test","profile":"dev","project":"fixture","connected":false,"latencyMs":0,"events":[]}'
                    ;;
                hello)
                    data='{"protocol":1,"build":"test","profile":"dev"}'
                    ;;
                health)
                    data='{"connected":false,"profile":"dev","error":{"code":"DB_UNAVAILABLE","message":"Synthetic fixture","retryable":true}}'
                    ;;
                *) exit 18 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"),
                                arguments: ["-c", script, "test", directory.path])
        let model = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        do {
            await model.refresh()
            XCTAssertEqual(model.healthProblem?.code, "DB_UNAVAILABLE")
            let diagnostic = Task { await model.developer.refresh() }
            try await waitForRetry { FileManager.default.fileExists(atPath: started.path) }
            let retry = Task { await model.refresh() }
            try await waitForRetry {
                guard model.attempts == 2 else { return false }
                if !model.isChecking { return true }
                return await client.backgroundReadHasWaitingAction
            }
            XCTAssertTrue(model.isChecking, "The foreground retry must wait while diagnostics owns the channel")
            try Data().write(to: finish)
            await diagnostic.value
            await retry.value
            XCTAssertEqual(model.attempts, 2)
            XCTAssertEqual(model.healthProblem?.code, "DB_UNAVAILABLE")
            XCTAssertNotNil(model.developer.diagnostics)
            await model.close()
        } catch {
            try? Data().write(to: finish)
            await model.close()
            throw error
        }
    }

    @MainActor
    private func waitForRetry(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw CoreClientError.timeout }
            await Task.yield()
        }
    }

    func testDiagnosticSummaryDropsUnknownEvents() throws {
        let raw = Data("""
            {"coreVersion":"0.1.0","profile":"dev","project":"trace-dev","postgresVersion":170012,
             "schema":1,"connected":true,"latencyMs":3,"events":["demo.seed","/synthetic/private/path","health.connected"]}
            """.utf8)
        let diagnostics = try JSONDecoder().decode(DeveloperDiagnostics.self, from: raw)
        XCTAssertEqual(diagnostics.eventTail, ["demo.seed", "health.connected"])
        let summary = diagnostics.summary(appVersion: "0.1.0")
        XCTAssertTrue(summary.contains("PostgreSQL 17.12"))
        XCTAssertTrue(summary.contains("Профиль dev (trace-dev)"))
        XCTAssertFalse(summary.contains("/synthetic/private/path"))
    }

    func testAutomaticBackupStatusParsesBothTimestampPrecisions() throws {
        for timestamp in ["2026-12-22T16:30:40Z", "2026-12-22T16:30:40.123456Z"] {
            let raw = Data("""
                {"created":true,"lastSuccess":"\(timestamp)","count":7,"rotationWarning":true}
                """.utf8)
            let status = try JSONDecoder().decode(AutomaticBackupStatus.self, from: raw)
            XCTAssertNotNil(status.date)
            XCTAssertEqual(status.count, 7)
            XCTAssertTrue(status.created)
            XCTAssertEqual(status.rotationWarning, true)
        }
    }
}
#endif
