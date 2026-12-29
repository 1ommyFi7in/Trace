import AppKit
import SwiftUI
import XCTest
@testable import TraceKit

private actor SearchFixture {
    struct Call: Equatable {
        let query: String
        let cursor: String?
    }

    private(set) var calls: [Call] = []
    private var replies: [Int: CheckedContinuation<SharedSearchPage, Error>] = [:]

    func fetch(_ query: String, cursor: String?) async throws -> SharedSearchPage {
        let index = calls.count
        calls.append(Call(query: query, cursor: cursor))
        return try await withCheckedThrowingContinuation { replies[index] = $0 }
    }

    func reply(_ index: Int, _ result: Result<SharedSearchPage, Error>) {
        replies.removeValue(forKey: index)?.resume(with: result)
    }
}

@MainActor
final class SharedSearchTests: XCTestCase {
    private let workspace = UUID()
    private let resultID = UUID()

    func testShortcutDistinguishesSharedFromLocalFind() throws {
        let cases: [(String, UInt16, NSEvent.ModifierFlags, Bool)] = [
            ("f", 3, .command, false),
            ("F", 3, .command, false),
            ("F", 3, [.command, .shift], true),
            ("f", 3, [.command, .shift], true),
            ("А", 3, [.command, .shift], true),
            ("F", 3, [.command, .shift, .option], false),
            ("A", 0, [.command, .shift], false),
        ]
        for (key, code, modifiers, expected) in cases {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            XCTAssertEqual(SharedSearchShortcut.matches(event), expected)
        }
    }

    func testCommandOfferRequiresDeliberateSelectionAndSendsNothingByDefault() async throws {
        let fixture = SearchFixture()
        let search = model(fixture)
        let phrase = "Синтетическая фраза без команды"
        var selection = TracePaletteOfferSelection()

        XCTAssertTrue(TracePaletteCommand.matching(phrase, canRefresh: true).isEmpty)
        XCTAssertTrue(search.accepts(phrase))
        XCTAssertFalse(selection.allowsSubmit(available: search.accepts(phrase)))
        XCTAssertEqual(search.query, "")
        let beforeSelection = await fixture.calls
        XCTAssertTrue(beforeSelection.isEmpty)

        selection.move(1)
        XCTAssertTrue(selection.allowsSubmit(available: search.accepts(phrase)))
        XCTAssertFalse(selection.allowsSubmit(available: false))
        if selection.allowsSubmit(available: search.accepts(phrase)) { search.update(phrase) }
        try await waitUntil { await fixture.calls.count == 1 }
        let afterSelection = await fixture.calls
        XCTAssertEqual(afterSelection, [SearchFixture.Call(query: phrase, cursor: nil)])
        await fixture.reply(0, .success(page()))
        try await waitUntil { !search.loading }

        selection.reset()
        XCTAssertFalse(selection.allowsSubmit(available: true))
        selection.move(1)
        selection.move(-1)
        XCTAssertFalse(selection.allowsSubmit(available: true))
    }

    func testCommandOfferRejectsInvalidQueryAndDisconnectedScope() {
        let search = model(SearchFixture())
        XCTAssertFalse(search.accepts(" \n "))
        XCTAssertFalse(search.accepts("a\0b"))
        XCTAssertTrue(search.accepts(" " + String(repeating: "Я", count: 160) + " "))
        XCTAssertFalse(search.accepts(String(repeating: "👩🏽‍💻", count: 41)))
        search.setScope(nil)
        XCTAssertFalse(search.accepts("запрос"))
    }

    func testOffscreenRowKeepsItsSizeAndEmphasisInBothThemes() throws {
        let snippet = SharedSearchSnippet("Первая строка\nДлинное синтетическое название проекта экспедиция", query: "экспедиция")
        let text = snippet.styled(font: .body)
        XCTAssertEqual(snippet.match, "экспедиция")
        XCTAssertNotNil(text.runs.first { $0.foregroundColor == .primary }?.font)

        for scheme: ColorScheme in [.light, .dark] {
            func render(selected: Bool) throws -> NSImage {
                let row = TracePaletteRowAppearance(title: Text(text), context: Text("Проект · TRACE-19"),
                                                   symbol: "folder", tint: .teal, multiline: true, selected: selected)
                    .frame(width: 266)
                    .background(TraceTheme.paper)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: row)
                return try XCTUnwrap(renderer.nsImage)
            }

            let resting = try render(selected: false)
            let selected = try render(selected: true)
            XCTAssertEqual(resting.size, selected.size)
            XCTAssertGreaterThan(selected.size.height, 28)
        }
    }

    func testLatestQueryWaitsForReadAndDropsStaleResponse() async throws {
        let fixture = SearchFixture()
        let search = model(fixture)
        search.update("старый")
        try await waitUntil { await fixture.calls.count == 1 }
        search.update("промежуточный")
        search.update("новый")
        try await Task.sleep(for: .milliseconds(30))
        let concurrentCalls = await fixture.calls.count
        XCTAssertEqual(concurrentCalls, 1)

        await fixture.reply(0, .success(page(item(.entry, title: "устарел"), cursor: "old")))
        try await waitUntil { await fixture.calls.count == 2 }
        XCTAssertTrue(search.items.isEmpty)
        XCTAssertNil(search.nextCursor)
        let queries = await fixture.calls.map(\.query)
        XCTAssertEqual(queries, ["старый", "новый"])

        await fixture.reply(1, .success(page(item(.entry, title: "актуален"))))
        try await waitUntil { !search.loading }
        XCTAssertEqual(search.items.map(\.title), ["актуален"])
    }

    func testPreviewDecodesLegacyResultsAndSeparatesLinkedCardsByType() throws {
        let json = """
        {"items":[
          {"id":"\(resultID)","type":"person","title":"Анна","subtitle":"Роль","completed":false},
          {"id":"\(resultID)","type":"entry","title":"Короткий фрагмент","subtitle":"","completed":true,
           "kind":"action","preview":{"text":"Полный текст записи","related":[
             {"id":"\(resultID)","type":"project","title":"Атлас"},
             {"id":"\(resultID)","type":"person","title":"Анна"},
             {"id":"\(resultID)","type":"person","title":"Анна"}
           ]}}
        ]}
        """
        let page = try JSONDecoder().decode(SharedSearchPage.self, from: Data(json.utf8))
        let old = try XCTUnwrap(page.items.first)
        XCTAssertNil(old.preview)
        XCTAssertTrue(old.linkedCards.isEmpty)
        let entry = try XCTUnwrap(page.items.last)
        XCTAssertEqual(entry.preview?.text, "Полный текст записи")
        XCTAssertEqual(entry.linkedCards.map(\.type), [.project, .person])
        XCTAssertEqual(entry.linkedCards.map(\.title), ["Атлас", "Анна"])
        XCTAssertEqual(entry.linkedCards.last?.key, old.key)
        XCTAssertTrue(entry.linkedCards.allSatisfy { !$0.completed && $0.preview == nil })
    }

    func testScopeChangeClearsQueryAndIgnoresInFlightPage() async throws {
        let fixture = SearchFixture()
        let search = model(fixture)
        search.update("один")
        try await waitUntil { await fixture.calls.count == 1 }
        search.setScope(SharedSearchScope(workspace: workspace, database: "synthetic-2"))
        XCTAssertEqual(search.query, "")
        XCTAssertTrue(search.items.isEmpty)

        search.update("один")
        await fixture.reply(0, .success(page(item(.person, title: "другая база"))))
        try await waitUntil { await fixture.calls.count == 2 }
        XCTAssertTrue(search.items.isEmpty)
        await fixture.reply(1, .success(page(item(.person, title: "текущая база"))))
        try await waitUntil { !search.loading }
        XCTAssertEqual(search.items.map(\.title), ["текущая база"])
    }

    func testPaginationKeepsAllTypesWithSameIDAndDeduplicatesByType() async throws {
        let fixture = SearchFixture()
        let search = model(fixture)
        search.update("проект")
        try await waitUntil { await fixture.calls.count == 1 }
        await fixture.reply(0, .success(page(item(.person), item(.project), cursor: "next")))
        try await waitUntil { !search.loading }

        search.more()
        try await waitUntil { await fixture.calls.count == 2 }
        let cursor = await fixture.calls.last?.cursor
        XCTAssertEqual(cursor, "next")
        await fixture.reply(1, .success(page(item(.project), item(.entry))))
        try await waitUntil { !search.loading }
        XCTAssertEqual(search.items.map(\.type), [.person, .project, .entry])
        XCTAssertEqual(Set(search.items.map(\.id)), [resultID])
        XCTAssertNil(search.nextCursor)
    }

    func testExpiredCursorRetriesFromFirstPage() async throws {
        let fixture = SearchFixture()
        let search = model(fixture)
        search.update("общая запись")
        try await waitUntil { await fixture.calls.count == 1 }
        await fixture.reply(0, .success(page(item(.entry, title: "первая выдача"), cursor: "expired")))
        try await waitUntil { !search.loading }

        search.more()
        try await waitUntil { await fixture.calls.count == 2 }
        await fixture.reply(1, .failure(CoreProblem(code: "VALIDATION", message: "Synthetic", retryable: false)))
        try await waitUntil { !search.loading }
        XCTAssertNotNil(search.error)
        XCTAssertEqual(search.items.map(\.title), ["первая выдача"])

        search.retry()
        try await waitUntil { await fixture.calls.count == 3 }
        let call = await fixture.calls.last
        XCTAssertEqual(call, SearchFixture.Call(query: "общая запись", cursor: nil))
        await fixture.reply(2, .success(page(item(.entry, title: "новая выдача"))))
        try await waitUntil { !search.loading }
        XCTAssertEqual(search.items.map(\.title), ["новая выдача"])
    }

    func testUnsupportedHelperLeavesLocalCommandsAvailable() async throws {
        let fixture = SearchFixture()
        let search = model(fixture)
        search.update("запрос")
        try await waitUntil { await fixture.calls.count == 1 }
        await fixture.reply(0, .failure(CoreProblem(code: "UNKNOWN_METHOD", message: "Synthetic", retryable: false)))
        try await waitUntil { !search.loading }
        XCTAssertTrue(search.unsupported)

        search.update("другой запрос")
        XCTAssertTrue(search.unsupported)
        XCTAssertFalse(search.loading)
        search.reset()
        XCTAssertFalse(search.accepts("найти фразу"))
        XCTAssertTrue(search.unsupported)
        let count = await fixture.calls.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(TracePaletteCommand.matching("Про", canRefresh: false), [.section(.projects)])
    }

    private func model(_ fixture: SearchFixture) -> SharedSearchModel {
        let search = SharedSearchModel(debounce: .milliseconds(5)) { query, cursor in
            try await fixture.fetch(query, cursor: cursor)
        }
        search.setScope(SharedSearchScope(workspace: workspace, database: "synthetic"))
        return search
    }

    private func item(_ type: SharedSearchItem.Kind, title: String = "Синтетический результат") -> SharedSearchItem {
        SharedSearchItem(id: resultID, type: type, title: title, subtitle: "", kind: nil, completed: false)
    }

    private func page(_ items: SharedSearchItem..., cursor: String? = nil) -> SharedSearchPage {
        SharedSearchPage(items: items, nextCursor: cursor)
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw CoreClientError.timeout }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
