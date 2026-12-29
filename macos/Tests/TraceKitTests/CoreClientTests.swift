import Foundation
import XCTest
@testable import TraceKit

final class CoreClientTests: XCTestCase {
    func testFramerRetainsPartialUnicodeAndSplitsCombinedFrames() throws {
        var framer = LineFramer()
        let first = Data("ёж\n".utf8)
        XCTAssertEqual(try framer.consume(Data(first.prefix(1))), [])
        var remainder = Data(first.dropFirst())
        remainder.append(Data("мир\nслед".utf8))
        XCTAssertEqual(try framer.consume(remainder), [Data("ёж".utf8), Data("мир".utf8)])
        XCTAssertEqual(try framer.consume(Data("\n".utf8)), [Data("след".utf8)])
    }

    func testFramerRejectsOversizedAndInvalidUTF8() throws {
        var framer = LineFramer()
        XCTAssertThrowsError(try framer.consume(Data(repeating: 0x61, count: LineFramer.maxFrame + 1))) {
            XCTAssertEqual($0 as? CoreClientError, .protocolViolation)
        }
        XCTAssertThrowsError(try framer.consume(Data([0xFF, 0x0A]))) {
            XCTAssertEqual($0 as? CoreClientError, .protocolViolation)
        }
    }

    func testHelperInheritsHomeUnlessEnvironmentIsExplicit() async throws {
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["HOME"])
        for (expected, environment) in [(home, nil), ("/synthetic/Trace Home", ["HOME": "/synthetic/Trace Home"])] {
            let transport = try ProcessTransport(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", #"test "$HOME" = "$1" && printf ok"#, "sh", expected],
                environment: environment
            )
            var received = Data()
            while let chunk = try await transport.read() { received.append(chunk) }
            await transport.stop(graceful: true, maintenance: false)
            XCTAssertEqual(received, Data("ok".utf8))
        }
    }

    func testProcessReadsFragmentedResponseAndDrainsStderr() async throws {
        let client = shellClient(#"""
        IFS= read -r line
        id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        /usr/bin/head -c 131072 /dev/zero >&2
        printf '{"v":1,"id":"%s","ok":true,"result":{"protocol":1,"profile":"dev","build":"' "$id"
        printf '\320'
        /bin/sleep 0.1
        printf '\226"}}\n'
        IFS= read -r ignored
        """#)
        do {
            let hello = try await client.hello()
            XCTAssertEqual(hello.build, "Ж")
            XCTAssertEqual(hello.profile, "dev")
            await client.close()
        } catch {
            await client.close()
            throw error
        }
    }

    func testTimeoutReapsProcessAndAllowsNewExplicitRequest() async throws {
        try await withTemporaryDirectory { directory in
            let log = directory.appendingPathComponent("requests")
            let client = shellClient(#"""
            IFS= read -r line
            if [ ! -e "$1" ]; then
                printf 'first\n' > "$1"
                exec /bin/sleep 15
            fi
            printf 'second\n' >> "$1"
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
            printf '{"v":1,"id":"%s","ok":true,"result":{"protocol":1,"profile":"dev","build":"restarted"}}\n' "$id"
            """#, arguments: [log.path])
            do {
                let _: CoreHello = try await client.request("entries.create", params: EmptyParams(), timeout: .milliseconds(350))
                XCTFail("Expected the first write request to time out")
            } catch {
                XCTAssertEqual(error as? CoreClientError, .timeout)
            }
            let hello = try await client.hello()
            await client.close()
            XCTAssertEqual(hello.build, "restarted")
            XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "first\nsecond\n")
        }
    }

    func testCrashReapsProcessWithoutRetry() async throws {
        try await withTemporaryDirectory { directory in
            let log = directory.appendingPathComponent("requests")
            let client = shellClient(#"""
            IFS= read -r line
            printf 'request\n' >> "$1"
            exit 19
            """#, arguments: [log.path])
            do {
                let _: CoreHello = try await client.request("entries.create", params: EmptyParams())
                XCTFail("Expected the process to crash")
            } catch {
                XCTAssertEqual(error as? CoreClientError, .processEnded)
            }
            await client.close()
            XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "request\n")
        }
    }

    func testCancellationOfPendingRequest() async throws {
        try await withTemporaryDirectory { directory in
            let ready = directory.appendingPathComponent("ready")
            let client = shellClient(#"""
            IFS= read -r line
            printf 'ready\n' > "$1"
            exec /bin/sleep 15
            """#, arguments: [ready.path])
            let task = Task { try await client.hello() }
            let deadline = ContinuousClock.now + .seconds(2)
            while !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
            task.cancel()
            do {
                _ = try await task.value
                XCTFail("Expected cancellation")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            await client.close()
        }
    }

    func testTimeoutWhileChildIsNotReadingLargeRequest() async {
        let client = shellClient("exec /bin/sleep 15")
        do {
            let _: CoreHello = try await client.request("entries.create", params: String(repeating: "a", count: 500_000),
                                                        timeout: .milliseconds(250))
            XCTFail("Expected the pipe write to time out")
        } catch {
            XCTAssertEqual(error as? CoreClientError, .timeout)
        }
        await client.close()
    }

    func testTransferCancelFrameLeavesSessionAvailable() async throws {
        let client = shellClient(#"""
        IFS= read -r line
        id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        printf '{"v":1,"id":"%s","event":"progress","stage":"dump"}\n' "$id"
        IFS= read -r cancel
        cancel_id=$(printf '%s' "$cancel" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        [ "$id" = "$cancel_id" ] || exit 12
        case "$cancel" in *'"event":"cancel"'*) ;; *) exit 13 ;; esac
        printf '{"v":1,"id":"%s","ok":false,"error":{"code":"CANCELLED","message":"Отмена","retryable":false}}\n' "$id"
        IFS= read -r hello
        id=$(printf '%s' "$hello" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        printf '{"v":1,"id":"%s","ok":true,"result":{"protocol":1,"profile":"dev","build":"same-session"}}\n' "$id"
        """#)
        let progress = expectation(description: "pg_dump progress received")
        let task = Task {
            let _: BackupExport = try await client.request("backup.export", params: ExportParams(directory: "/tmp")) {
                XCTAssertEqual($0.stage, "dump")
                progress.fulfill()
            }
        }
        await fulfillment(of: [progress], timeout: 2)
        let sent = await client.cancelMaintenance()
        XCTAssertTrue(sent)
        do {
            try await task.value
            XCTFail("Expected the pending transfer to receive CANCELLED")
        } catch let problem as CoreProblem {
            XCTAssertEqual(problem.code, "CANCELLED")
        }
        let hello = try await client.hello()
        XCTAssertEqual(hello.build, "same-session")
        await client.close()
    }

    @MainActor
    func testTransferRestoresOnlyWithInspectedFingerprint() async {
        let client = shellClient(#"""
        IFS= read -r inspect
        id=$(printf '%s' "$inspect" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        printf '{"v":1,"id":"%s","ok":true,"result":{"fingerprint":"approved","manifest":{"product":"Trace","format":1,"pg":17,"schema":1,"workspace":"00000000-0000-4000-8000-000000000001","created":"2027-01-02T03:04:05.123456789Z","sha256":"digest"}}}\n' "$id"
        IFS= read -r restore
        case "$restore" in *'"fingerprint":"approved"'*) ;; *) exit 14 ;; esac
        case "$restore" in *'"confirmed":true'*) ;; *) exit 15 ;; esac
        id=$(printf '%s' "$restore" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        printf '{"v":1,"id":"%s","ok":true,"result":{"workspace":"00000000-0000-4000-8000-000000000001","database":"trace_0000000000000000"}}\n' "$id"
        """#)
        let transfer = TransferModel(client: client, preferences: nil)
        let refused = await transfer.restore()
        XCTAssertFalse(refused)
        await transfer.inspect(URL(fileURLWithPath: "/tmp/fixture.tracebackup"))
        XCTAssertEqual(transfer.preview?.inspection.fingerprint, "approved")
        XCTAssertNotNil(transfer.preview?.inspection.manifest.date)
        XCTAssertEqual(transfer.preview?.inspection.manifest.formatName, "Trace Backup v1 · ZIP")
        let restored = await transfer.restore()
        XCTAssertTrue(restored)
        XCTAssertNil(transfer.preview)
        await client.close()
    }

    @MainActor
    func testWorkspaceSeparatesHealthDiagnosticsFromProcessFailure() async {
        let client = shellClient(#"""
        respond() {
            IFS= read -r line
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$1"
        }
        respond '{"protocol":1,"profile":"dev","build":"testing"}'
        respond '{"connected":false,"schema":null,"workspace":null,"profile":"dev","error":{"code":"DB_UNAVAILABLE","message":"Контрольный отказ","retryable":true}}'
        IFS= read -r ignored
        exit 19
        """#)
        let model = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        await model.refresh()
        XCTAssertEqual(model.healthProblem?.code, "DB_UNAVAILABLE")
        if case .unavailable(let message) = model.connection {
            XCTAssertEqual(message, "Контрольный отказ")
        } else {
            XCTFail("Expected disconnected state")
        }
        await model.refresh()
        XCTAssertNil(model.healthProblem)
        if case .unavailable = model.connection {} else {
            XCTFail("Expected process failure state")
        }
        await model.close()
    }

    private func shellClient(_ script: String, arguments: [String] = []) -> CoreClient {
        CoreClient(executable: URL(fileURLWithPath: "/bin/sh"),
                   arguments: ["-c", script, "trace-test"] + arguments)
    }

    private func withTemporaryDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trace-swift-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }
}
