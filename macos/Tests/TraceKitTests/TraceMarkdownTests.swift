import AppKit
import XCTest
@testable import TraceKit

final class TraceMarkdownTests: XCTestCase {
    func testFormattingRoundTripWithCyrillicAndEmoji() {
        let source = "До встречи 👋"
        let range = (source as NSString).range(of: "встречи 👋")
        let bold = apply(.bold, to: source, selection: range)
        XCTAssertEqual(bold.text, "До **встречи 👋**")
        XCTAssertEqual((bold.text as NSString).substring(with: bold.selection), "встречи 👋")
        let plain = apply(.bold, to: bold.text, selection: bold.selection)
        XCTAssertEqual(plain.text, source)
        XCTAssertEqual(plain.selection, range)

        let italic = apply(.italic, to: source, selection: NSRange(location: 0, length: 0))
        XCTAssertEqual(italic.text, "__До встречи 👋")
        XCTAssertEqual(italic.selection, NSRange(location: 1, length: 0))
        XCTAssertEqual(apply(.italic, to: italic.text, selection: italic.selection).text, source)
    }

    func testBlockEditingKeepsUnselectedLinesAndTrailingNewline() {
        let source = "Вступление\nПервая\nВторая\nИтог"
        let range = (source as NSString).range(of: "Первая\nВ")
        let checklist = apply(.checklist, to: source, selection: range)
        XCTAssertEqual(checklist.text, "Вступление\n- [ ] Первая\n- [ ] Вторая\nИтог")
        XCTAssertEqual(apply(.checklist, to: checklist.text, selection: checklist.selection).text, source)

        let firstLine = (source as NSString).range(of: "Вступление\n")
        XCTAssertEqual(apply(.heading, to: source, selection: firstLine).text, "## Вступление\nПервая\nВторая\nИтог")
        let emptyLastLine = "Первая\n"
        XCTAssertEqual(apply(.numbered, to: emptyLastLine,
                             selection: NSRange(location: emptyLastLine.utf16.count, length: 0)).text, "Первая\n1. ")
    }

    func testInlineLinksAreInertAndBlockPreviewPreservesLiteralCode() {
        let source = "## Итог\n- [x] Да\n1. Пункт\n```swift\n**код**\n```\n[ссылка](https://example.invalid)"
        let blocks = TraceMarkdown.blocks(source)
        guard blocks.count == 5,
              case .heading(2, "Итог") = blocks[0],
              case .task(true, "Да") = blocks[1],
              case .list("1.", "Пункт") = blocks[2],
              case .code("**код**") = blocks[3],
              case let .text(link) = blocks[4] else { return XCTFail("Неверные блоки Markdown") }
        let rendered = TraceMarkdown.inline(link)
        XCTAssertEqual(String(rendered.characters), "ссылка")
        XCTAssertTrue(rendered.runs.allSatisfy { $0.link == nil })
        let image = TraceMarkdown.inline("![Описание](https://example.invalid/image.png)")
        XCTAssertEqual(String(image.characters), "Описание")
        XCTAssertTrue(image.runs.allSatisfy { $0.imageURL == nil })
        XCTAssertEqual(String(TraceMarkdown.inline("**жирный** и _курсив_").characters), "жирный и курсив")
    }

    func testCanonicalMarkdownPreservesCodeAndInternalBreaks() {
        XCTAssertEqual(CaptureDraft(body: "  Текст 🗂\n").canonicalBody, "Текст 🗂")
        let code = "    # Код  \r\n    строка\r\n"
        XCTAssertEqual(CaptureDraft(body: "\r\n" + code).canonicalBody, code)
        XCTAssertEqual(TraceMarkdown.canonicalSource("   \tвывод  "), "   \tвывод  ")
        XCTAssertEqual(TraceMarkdown.canonicalSource("  Два пробела  \n    - Вложенный список  "), "Два пробела  \n    - Вложенный список")
        guard case .some(.code("# Код  \nстрока")) = TraceMarkdown.blocks(code).first else {
            return XCTFail("Отступный код должен отображаться буквально")
        }
    }

    func testListSummaryShowsFormattingAndKeepsOrdinaryText() {
        let source = "## **План 👋**\n- [ ] _Дело_\n\nфайл_1 #42 * 3\n[ссылка](https://example.invalid) ![схема](https://example.invalid/a.png)"
        let summary = TraceMarkdown.summary(source)
        XCTAssertEqual(String(summary.characters), "План 👋\n☐ Дело\n\nфайл_1 #42 * 3\nссылка схема")
        XCTAssertTrue(summary.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(summary.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true })
        XCTAssertTrue(summary.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
        XCTAssertEqual(TraceMarkdown.plainTitle(source, limit: 6), "План 👋")
        XCTAssertEqual(TraceMarkdown.plainTitle("**Один длинный заголовок**", limit: 4), "Один")
        XCTAssertEqual(String(TraceMarkdown.summary("Первая\nВторая 👋").characters), "Первая\nВторая 👋")
        XCTAssertEqual(String(TraceMarkdown.summary("```\n*код*\n```").characters), "*код*")
        XCTAssertEqual(TraceMarkdown.plainTitle("\n\n", limit: 140), nil)
    }

    @MainActor
    func testFormattingShortcutsOnRussianLayout() throws {
        let shortcuts: [(String, UInt16, TraceMarkdownCommand?)] = [
            ("и", 11, .bold), ("ш", 34, .italic), ("b", 8, .bold), ("i", 34, .italic), ("j", 34, nil),
        ]
        for (letter, code, expected) in shortcuts {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
            XCTAssertEqual(TraceMarkdownTextView.formattingShortcut(for: event), expected)
        }
    }

    @MainActor
    func testNativeEditorRegistersUndoAndRedoForFormatting() throws {
        _ = NSApplication.shared
        let view = TraceMarkdownTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        XCTAssertTrue(window.makeFirstResponder(view))
        view.isRichText = false
        view.allowsUndo = true
        view.string = "Дело 👋"
        view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count))
        view.apply(.bold)
        XCTAssertEqual(view.string, "**Дело 👋**")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 2, length: 7))
        let undo = try XCTUnwrap(view.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(view.string, "Дело 👋")
        undo.redo()
        XCTAssertEqual(view.string, "**Дело 👋**")
        view.replaceSource("Другая запись")
        XCTAssertFalse(undo.canUndo)
        XCTAssertFalse(undo.canRedo)
        undo.undo()
        XCTAssertEqual(view.string, "Другая запись")
    }

    private func apply(_ command: TraceMarkdownCommand, to source: String, selection: NSRange) -> (text: String, selection: NSRange) {
        let edit = command.edit(source, selection: selection)
        return ((source as NSString).replacingCharacters(in: edit.range, with: edit.replacement), edit.selection)
    }
}
