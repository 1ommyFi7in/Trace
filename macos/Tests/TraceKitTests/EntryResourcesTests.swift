import Foundation
import XCTest
@testable import TraceKit

final class EntryResourcesTests: XCTestCase {
    @MainActor
    func testAttachmentPageWaitsForBusyHelperAndPreservesNewSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("trace-attachments-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = #"""
        a_reads=0
        while IFS= read -r line; do
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
            method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 16
            case "$method" in
                health)
                    /usr/bin/touch "$1/health-pending"
                    while [ ! -f "$1/finish-health" ]; do /bin/sleep 0.01; done
                    data='{"profile":"dev","connected":false}'
                    ;;
                attachments.list)
                    entry=$(printf '%s' "$line" | /usr/bin/plutil -extract params.entryId raw -o - -) || exit 16
                    name=B
                    if [ "$entry" = '00000000-0000-4000-8000-000000000001' ]; then
                        name=A
                        a_reads=$((a_reads + 1))
                        if [ "$a_reads" -eq 2 ]; then
                            /usr/bin/touch "$1/a-pending"
                            while [ ! -f "$1/finish-a" ]; do /bin/sleep 0.01; done
                        fi
                    fi
                    data='{"items":[{"id":"00000000-0000-4000-8000-000000000003","entryId":"'"$entry"'","filename":"'"$name"'.txt","contentType":"text/plain","size":1}]}'
                    ;;
                *) exit 18 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script, "test", root.path])
        let model = EntryResources(client: client)
        let first = try entry(number: 1)
        let second = try entry(number: 2)
        do {
            model.setEntry(first)
            let health = Task { try await client.health() }
            try await wait { self.exists(root, "health-pending") }
            let loadFirst = Task { await model.loadAttachments(for: first) }
            try await wait { model.busy }
            try await Task.sleep(for: .milliseconds(1250))
            try Data().write(to: root.appendingPathComponent("finish-health"))
            _ = try await health.value
            await loadFirst.value
            XCTAssertEqual(model.attachments.map(\.filename), ["A.txt"])
            XCTAssertNil(model.error)

            let lateFirst = Task { await model.loadAttachments(for: first) }
            try await wait { self.exists(root, "a-pending") }
            model.setEntry(second)
            XCTAssertTrue(model.attachments.isEmpty)
            await model.loadAttachments(for: first)
            XCTAssertFalse(model.busy)
            let loadSecond = Task { await model.loadAttachments(for: second) }
            try await wait { model.busy }
            try Data().write(to: root.appendingPathComponent("finish-a"))
            await lateFirst.value
            await loadSecond.value
            XCTAssertEqual(model.attachments.map(\.filename), ["B.txt"])
            XCTAssertEqual(model.attachments.map(\.entryId), [second.id])
            XCTAssertNil(model.error)
            XCTAssertFalse(model.busy)
            await client.close()
        } catch {
            try? Data().write(to: root.appendingPathComponent("finish-health"))
            try? Data().write(to: root.appendingPathComponent("finish-a"))
            await client.close()
            throw error
        }
    }

    private func entry(number: Int) throws -> TraceEntry {
        let data = Data("""
            {"id":"00000000-0000-4000-8000-00000000000\(number)","kind":"waiting","body":"Synthetic",
             "participants":[],"private":false,"createdAt":"2030-01-01T00:00:00Z",
             "updatedAt":"2030-01-01T00:00:00Z","revision":1}
            """.utf8)
        return try JSONDecoder().decode(TraceEntry.self, from: data)
    }

    private func exists(_ root: URL, _ file: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(file).path)
    }

    @MainActor
    private func wait(_ condition: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(2)
        while !condition() {
            if ContinuousClock.now >= until { throw CoreClientError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
