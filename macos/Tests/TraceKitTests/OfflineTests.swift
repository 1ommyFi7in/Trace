import Foundation
import XCTest
@testable import TraceKit

final class OfflineTests: XCTestCase {
    private let scope = ReminderScope(profile: "test", workspace: UUID(), database: "trace_test_a")

    private func saved(_ text: String = "один\nдва\nтри") -> OfflineItem {
        var item = OfflineItem(kind: "action", values: OfflineValues(body: text))
        item.revision = 1
        item.base = item.values
        return item
    }

    func testIndependentChangesAndOrder() throws {
        var local = saved(), online = local
        local.values.body = "раз\nдва\nтри"
        local.values.completed = true
        online.values = OfflineValues(body: "один\nдва\nтретий", dueAt: Date(timeIntervalSince1970: 123))
        online.base = online.values
        online.revision += 1
        let merged = try XCTUnwrap(local.merging(online))
        XCTAssertEqual(merged.values, OfflineValues(body: "раз\nдва\nтретий", dueAt: online.values.dueAt, completed: true))
        XCTAssertEqual(merged.base, online.values)
        XCTAssertNil(merged.conflict)
        XCTAssertTrue(merged.pending)
        XCTAssertEqual(merged.revision, 2)
        XCTAssertEqual(OfflineValues.mergeText("а\nб", "а\nБ", "А\nб"), "А\nБ")
        XCTAssertNil(OfflineValues.mergeText("а\nб", "а\nв\nб", "а\nг\nб"))
    }

    func testConflictsAndMissingOriginal() throws {
        var local = saved(), online = local
        XCTAssertNil(local.merging(nil))
        local.values.body = "изменено на Mac"
        online.values.body = "изменено в базе"
        online.base = online.values
        online.revision = 2
        let overlap = try XCTUnwrap(local.merging(online))
        XCTAssertEqual(overlap.values, local.values)
        XCTAssertEqual(overlap.conflict?.remote, online.values)
        XCTAssertNotNil(local.merging(nil)?.conflict)
        XCTAssertNil(local.merging(nil)?.conflict?.remote)
        online.values = try XCTUnwrap(local.base)
        online.values.dueAt = Date(timeIntervalSince1970: 10)
        online.base = online.values
        local.values.dueAt = Date(timeIntervalSince1970: 20)
        XCTAssertNotNil(local.merging(online)?.conflict)
    }

    func testInterruptedWriteNeverReplaysOverRevert() throws {
        var local = saved(), online = local
        local.values.body = "правка"
        local.attempted = local.values
        online.revision = 3
        XCTAssertEqual(local.merging(online)?.conflict?.remote, online.values)
        online.values = local.values
        online.base = online.values
        XCTAssertEqual(local.merging(online)?.pending, false)
        local.values.body = "дальнейшая правка"
        let rebased = try XCTUnwrap(local.merging(online))
        XCTAssertEqual(rebased.base, online.values)
        XCTAssertEqual(rebased.values, local.values)
        XCTAssertNil(rebased.attempted)
        XCTAssertNil(rebased.conflict)
    }

    func testPrivateRowRejectedAndTimestampPreserved() throws {
        let due = "2031-02-20T14:00:00.123456Z"
        func entry(_ personal: Bool) -> TraceEntry {
            TraceEntry(id: UUID(), kind: "inbox", body: "текст", projectId: nil, ownerId: nil, parentId: nil,
                       participants: [], dueAt: due, followUpAt: nil, doneAt: nil, createdAt: due, updatedAt: due,
                       revision: 1, isPrivate: personal, goalResult: nil)
        }
        XCTAssertThrowsError(try OfflineItem(entry(true)))
        var item = try OfflineItem(entry(false))
        item.values.body = "новый текст"
        let data = try JSONEncoder().encode(OfflineApply(scope: scope, item: item, originalDate: due))
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(wire["dueAt"] as? String, due)
        XCTAssertEqual(wire.count, 8)
    }

    @MainActor
    func testRestartBindingScopeAndConcurrentWindows() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let other = ReminderScope(profile: "test", workspace: scope.workspace, database: "trace_test_b")
        let first = OfflineWorkspace(profile: "test", directory: dir)
        first.editingDraft = true
        first.connect(scope)
        let id = try first.save(id: nil, kind: "action", values: .init(body: "задача"), in: nil)
        first.editingDraft = false
        XCTAssertTrue(first.needsBinding)
        XCTAssertThrowsError(try first.bind(to: other))
        try first.bind(to: scope)
        first.pause()
        let second = OfflineWorkspace(profile: "test", directory: dir)
        XCTAssertTrue(second.isPaused)
        XCTAssertEqual(second.items.first?.id, id)
        second.editingDraft = true
        second.connect(other)
        try second.save(id: id, kind: "action", values: .init(body: "правка"), in: scope)
        second.editingDraft = false
        XCTAssertTrue(second.items.isEmpty)
        XCTAssertEqual(second.otherPendingCount, 1)
        XCTAssertThrowsError(try second.save(id: nil, kind: "action", values: .init(body: "лишнее"), in: scope))
        XCTAssertThrowsError(try first.save(id: id, kind: "action", values: .init(body: "старое"), in: scope))
        second.connect(scope)
        XCTAssertEqual(second.items.first?.values.body, "правка")
        XCTAssertEqual(second.pendingCount, 1)
        XCTAssertTrue(OfflineWorkspace(profile: "dev", directory: dir).items.isEmpty)
    }
}
