import XCTest
@testable import TraceKit

final class SharedSearchSnippetTests: XCTestCase {
    func testFilterShortcutsOnlyReplaceAnExplicitLeadingType() {
        let source = #"  ТИП:задача   "План запуска" -черновик"#
        XCTAssertEqual(SharedSearchFilter.leading(in: source), .action)
        XCTAssertEqual(SharedSearchFilter.meeting.applying(to: source), #"тип:встреча "План запуска" -черновик"#)
        XCTAssertEqual(SharedSearchFilter.all.applying(to: source), #""План запуска" -черновик"#)
        XCTAssertEqual(SharedSearchFilter.project.applying(to: "тип:особый"), "тип:проект тип:особый")
        XCTAssertEqual(SharedSearchFilter.project.applying(to: ""), "тип:проект ")
        XCTAssertEqual(SharedSearchFilter.removingLeadingFilter("Тип:человек"), "")
    }

    func testSearchSyntaxDoesNotObscureContext() {
        let text = "Согласован план запуска приложения"
        XCTAssertEqual(SharedSearchSnippet(text, query: #"тип:встреча "план запуска" -архив"#).match, "план запуска")
        XCTAssertEqual(SharedSearchSnippet(text, query: "тип:проект запуска план").match, "запуска")
        XCTAssertEqual(SharedSearchSnippet(text, query: #"-"план запуска" событие"#).match, "")
    }

    func testMultilineMarkdownBringsLastLineMatchIntoView() {
        let source = "# Заголовок\n\n> Важное замечание\n\n- [ ] **сверить %_ вручную**"
        let snippet = SharedSearchSnippet(source, query: "%_")
        XCTAssertEqual(snippet.match, "%_")
        XCTAssertTrue(snippet.before.hasPrefix("…"))
        XCTAssertLessThanOrEqual(snippet.before.count, 16)
        XCTAssertTrue(snippet.before.hasSuffix("сверить "))
        XCTAssertEqual(snippet.after, " вручную**")
        XCTAssertFalse((snippet.before + snippet.match + snippet.after).contains("\n"))
    }

    func testLongCardTitleAndRoleKeepTheirMatchingTermNearTheBeginning() {
        let descriptions = [
            String(repeating: "Название проекта ", count: 15) + "ТРАЕКТОРИЯ",
            String(repeating: "Ведущий координатор ", count: 15) + "Траектория",
        ]
        for value in descriptions {
            let snippet = SharedSearchSnippet(value, query: "траектория")
            XCTAssertEqual(snippet.match.lowercased(), "траектория")
            XCTAssertTrue(snippet.before.hasPrefix("…"))
            XCTAssertLessThanOrEqual(snippet.before.count, 16)
            XCTAssertEqual(snippet.after, "")
        }
    }

    func testLiteralMatchRunsBeforeSpaceNormalizationAndRetainsEmoji() {
        let source = "# Сигнал\n\n👩🏽‍💻  %_\r\nВТОРОЙ этап 👩🏽‍💻  %_"
        let snippet = SharedSearchSnippet(source, query: "👩🏽‍💻  %_\r\nвторой")
        XCTAssertEqual(snippet.before, "# Сигнал ")
        XCTAssertEqual(snippet.match, "👩🏽‍💻 %_ ВТОРОЙ")
        XCTAssertEqual(snippet.after, " этап 👩🏽‍💻 %_")
        XCTAssertEqual(SharedSearchSnippet(source, query: "👩🏽‍💻 %_").match, "")
        XCTAssertEqual(SharedSearchSnippet(source, query: "%_").match, "%_")
    }

    func testLeadingContextPrefersAWholeWordWithinBudget() {
        let snippet = SharedSearchSnippet("Длинное синтетическое название проекта экспедиция", query: "экспедиция")
        XCTAssertEqual(snippet.before, "…проекта ")
        XCTAssertEqual(snippet.match, "экспедиция")
    }

    func testLeadingContextCanDropAnIncompleteWordBeforeASpace() {
        let snippet = SharedSearchSnippet("Длиннейшеесверхслово ключ экспедиция", query: "экспедиция")
        XCTAssertEqual(snippet.before, "…ключ ")
        XCTAssertEqual(snippet.match, "экспедиция")
    }

    func testMatchInsideLongWordKeepsTrailingLettersOfContext() {
        let word = String(repeating: "я", count: 28) + "экспедиция" + "ию"
        let snippet = SharedSearchSnippet(word, query: "экспедиция")
        XCTAssertEqual(snippet.before, "…" + String(repeating: "я", count: 14))
        XCTAssertEqual(snippet.match, "экспедиция")
        XCTAssertEqual(snippet.after, "ию")
    }

    func testNonmatchingTitleIsNormalizedAndElidedVisually() {
        let source = "Карточка\n\t" + String(repeating: "🚀", count: 150)
        let snippet = SharedSearchSnippet(source, query: "роль")
        XCTAssertTrue(snippet.before.hasPrefix("Карточка 🚀"))
        XCTAssertTrue(snippet.before.hasSuffix("…"))
        XCTAssertEqual(snippet.before.count, 106)
        XCTAssertEqual(snippet.match, "")
        XCTAssertEqual(snippet.after, "")
    }
}
