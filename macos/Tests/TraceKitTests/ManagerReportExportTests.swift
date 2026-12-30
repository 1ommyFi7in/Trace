import Foundation
import PDFKit
import XCTest
@testable import TraceKit

final class ManagerReportExportTests: XCTestCase {
    func testMultiPagePDFContainsUnicodeTextOnLastPage() throws {
        let middle = (1...140).map { "- Поручение №\($0) по проекту" }.joined(separator: "\n")
        let data = try ManagerReportExport.data(markdown: "# Статус\n\n" + middle + "\n\nПоследний результат",
                                                format: .pdf)
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertGreaterThan(pdf.pageCount, 1)
        XCTAssertTrue(pdf.page(at: 0)?.string?.contains("Статус") == true)
        XCTAssertTrue(pdf.page(at: pdf.pageCount - 1)?.string?.contains("Последний результат") == true)
    }

    func testStorageIsStructuredAndEscapesUserMarkup() throws {
        let source = """
        # Проект & итоги
        - **Результат**
        - [x] [Готово](https://example.invalid)
        > Вопрос
        ```
        <script>1 & 2</script>
        ```
        """
        let data = try ManagerReportExport.data(markdown: source, format: .confluence)
        let storage = try XCTUnwrap(String(data: data, encoding: .utf8))
        let xml = try XMLDocument(xmlString: "<root>" + storage + "</root>", options: [])
        XCTAssertEqual(try xml.nodes(forXPath: "//li").count, 2)
        XCTAssertEqual(try xml.nodes(forXPath: "//strong").first?.stringValue, "Результат")
        XCTAssertEqual(try xml.nodes(forXPath: "//pre").first?.stringValue, "<script>1 & 2</script>")
        XCTAssertFalse(storage.contains("example.invalid"))
        XCTAssertFalse(storage.contains("<script>"))
        XCTAssertTrue(storage.contains("Проект &amp; итоги"))
        XCTAssertThrowsError(try ManagerReportExport.data(markdown: " \n ", format: .markdown))
    }

    func testStorageClosesTheLastListWithoutTrailingNewline() throws {
        for line in ["- пункт", "1. пункт", "- [x] пункт"] {
            let data = try ManagerReportExport.data(markdown: line, format: .confluence)
            let parser = XMLParser(data: Data("<root>".utf8) + data + Data("</root>".utf8))
            XCTAssertTrue(parser.parse(), line)
            XCTAssertNil(parser.parserError, line)
        }
    }

    func testExactMarkdownAndExclusiveDestination() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("Итоги.md")
        let body = "# Обзор\n\n- **Согласовано**\n"
        try ManagerReportExport.write(markdown: body, format: .markdown, to: target)
        XCTAssertThrowsError(try ManagerReportExport.write(markdown: "изменено", format: .markdown, to: target))
        let link = directory.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try ManagerReportExport.write(markdown: "изменено", format: .markdown, to: link))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), body)
        let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
    }
}
