import Foundation
import XCTest
@testable import TraceKit

final class EntryTemplateTests: XCTestCase {
    func testAppendPreservesPrivateDraftAndUsesCalendarDayAcrossDST() throws {
        let template = EntryTemplate(title: "План", body: "{{date}} {{time}} → {{tomorrow}} {{other}}")
        let now = try XCTUnwrap(focusDate("2026-03-28T22:30:00Z"))
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let draft = CaptureDraft(body: "  Мой черновик {{date}}\n", isPrivate: true)
        let inserted = try XCTUnwrap(template.inserting(into: draft, at: now, zone: zone))
        XCTAssertEqual(inserted, "  Мой черновик {{date}}\n\n28.03.2026 23:30 → 29.03.2026 {{other}}")
        XCTAssertTrue(draft.isPrivate)
        XCTAssertTrue(EntryTemplate.builtIn.allSatisfy(\.isValid))
        let full = CaptureDraft(body: String(repeating: "й", count: 8192))
        XCTAssertNil(template.inserting(into: full, at: now, zone: zone))
    }

    func testCreateEditDeleteAndWorkspaceIsolation() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = SharedSearchScope(workspace: UUID(), database: "../synthetic")
        let store = EntryTemplateStore(scope: scope, directory: root)
        let other = EntryTemplateStore(scope: .init(workspace: UUID(), database: scope.database), directory: root)
        let database = EntryTemplateStore(scope: .init(workspace: scope.workspace, database: "test"), directory: root)
        XCTAssertEqual(try store.load(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let original = EntryTemplate(title: "Свой", body: "## {{date}}")
        try store.save([original], replacing: [])
        XCTAssertEqual(try store.load(), [original])
        XCTAssertEqual(try other.load(), [])
        XCTAssertEqual(try database.load(), [])
        XCTAssertEqual(store.file.deletingLastPathComponent().path, root.path)
        for (url, mode) in [(root, 0o700), (store.file, 0o600)] {
            let info = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(info[.posixPermissions] as? Int, mode)
        }
        var edited = original
        edited.body = "## {{time}}"
        try store.save([edited], replacing: [original])
        XCTAssertThrowsError(try store.save([], replacing: [original]))
        XCTAssertThrowsError(try store.save([edited, edited], replacing: [edited]))
        XCTAssertEqual(try store.load(), [edited])
        try store.save([], replacing: [edited])
        XCTAssertEqual(try store.load(), [])
    }

    func testRejectsSymlinksAndCorruptDataWithoutOverwriting() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let store = EntryTemplateStore(scope: .init(workspace: UUID(), database: "test"), directory: root)
        try store.save([], replacing: [])
        let target = root.appending(path: "other.json")
        try manager.moveItem(at: store.file, to: target)
        try manager.createSymbolicLink(at: store.file, withDestinationURL: target)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save([], replacing: []))
        try manager.removeItem(at: store.file)
        try manager.moveItem(at: target, to: store.file)
        let invalid = Data("[".utf8)
        try invalid.write(to: store.file)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save([], replacing: []))
        XCTAssertEqual(try Data(contentsOf: store.file), invalid)
    }
}
