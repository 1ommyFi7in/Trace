import Darwin
import Foundation
import XCTest
@testable import TraceKit

final class SummaryFileTests: XCTestCase {
    @MainActor
    func testOnlyBoundedUTF8RegularFiles() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let file = folder.appendingPathComponent("summary.md")
        let text = String(repeating: "Я", count: 8192)
        try Data(text.utf8).write(to: file)
        XCTAssertEqual(try ImportWizard.readSummary(file), text)

        let link = folder.appendingPathComponent("linked.md")
        try files.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try ImportWizard.readSummary(link))
        XCTAssertThrowsError(try ImportWizard.readSummary(folder))

        let pipe = folder.appendingPathComponent("pipe.md")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertThrowsError(try ImportWizard.readSummary(pipe))

        try Data((text + "a").utf8).write(to: file)
        XCTAssertThrowsError(try ImportWizard.readSummary(file))
        try Data([0xc0, 0x80]).write(to: file)
        XCTAssertThrowsError(try ImportWizard.readSummary(file))
    }
}
