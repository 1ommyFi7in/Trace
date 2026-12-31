#if TRACE_RELEASE_SMOKE
import AppKit
import Foundation
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func planningTools(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        try await adaptiveAppearance(.light, model: model, window: window)
        try await exercisePortfolio(window, model: model)
        let attempts = model.attempts
        try await exerciseBoard(window, model: model)
        try await exerciseAvailability(window)
        guard model.attempts == attempts else {
            throw ReleaseSmokeModel.Failure.check("unexpected_planner_reconnect")
        }
        return ["portfolio": "risk+project", "request": "owner+selection+edit+copy",
                "board": "wide+narrow+complete", "filters": "save+reset+apply+delete",
                "calendar": "conflict+first-free+draft+cancel"]
    }

    func planningID(_ index: Int) -> String {
        String(format: "24000000-0000-4000-8000-%012d", index)
    }

    func see(_ marker: String, in window: NSWindow) async throws {
        let label = try await wait("missing:" + marker) { nativeLabel(marker, window: window) }
        if label.visibleRect.isEmpty { label.scrollToVisible(label.bounds) }
        _ = try await wait("not_visible:" + marker) { visibleLabel(marker, window: window) }
    }

    // Search hints and sheet transitions can move a button after its first layout.
    func planningClick(_ marker: String, window: NSWindow) async throws {
        try await waitForPlanningKey(window, step: "planning_key:" + marker)
        var last: NSRect?
        let parent = window.sheetParent
        var recovery = WorkspaceKeyRecovery()
        _ = try await wait("stable_button:" + marker) {
            guard workspaceHasKey(window, recovery: &recovery, attachedTo: parent),
                  let label = visibleLabel(marker, window: window) else {
                last = nil
                return nil as Bool?
            }
            let rect = label.convert(label.bounds, to: nil)
            defer { last = rect }
            return rect == last && label.visibleRect.contains(NSPoint(x: label.bounds.midX, y: label.bounds.midY))
                ? true : nil
        }
        try await press(marker, window: window)
    }

    func planningSheet(_ parent: NSWindow, first marker: String) async throws -> NSWindow {
        let sheet = try await wait("sheet:" + marker) {
            guard let sheet = parent.attachedSheet, sheet.isVisible else { return nil as NSWindow? }
            return sheet
        }
        try await waitForPlanningKey(sheet, step: "sheet_key:" + marker)
        try await see(marker, in: sheet)
        return sheet
    }

    func planningDismissed(_ window: NSWindow, step: String) async throws {
        _ = try await wait(step) { window.attachedSheet == nil ? true : nil }
        try await waitForWorkspaceKey(window, step: step + "_key")
    }

    private func exercisePortfolio(_ window: NSWindow, model: WorkspaceModel) async throws {
        let project = planningID(10)
        try await see("overview-meeting:" + planningID(31), in: window)
        try await planningClick("overview-portfolio", window: window)
        let sheet = try await planningSheet(window, first: "portfolio-count:3")
        try await see("portfolio-overdue:" + project + ":2", in: sheet)
        try await see("portfolio-open-count:" + project + ":4", in: sheet)
        try await capture(sheet, name: "portfolio")
        try await planningClick("portfolio-risk", window: sheet)
        try await see("portfolio-count:1", in: sheet)
        try await planningClick("portfolio-risk", window: sheet)
        try await see("portfolio-count:3", in: sheet)
        try await searchTools("Атлас", marker: "portfolio-search", in: sheet)
        try await see("portfolio-count:1", in: sheet)
        try await see("portfolio-request:" + project, in: sheet)
        try await planningClick("portfolio-request:" + project, window: sheet)
        try await see("portfolio-owner:" + planningID(1), in: sheet)
        try await see("portfolio-selected:2", in: sheet)
        try await planningClick("portfolio-task:" + planningID(21), window: sheet)
        try await see("portfolio-selected:1", in: sheet)
        let editor = try await wait("single_owner_message") {
            guard let editor = sourceEditor(sheet.contentView, containing: "Проверить макеты"),
                  !editor.string.contains("Получить смету") else { return nil as NSTextView? }
            return editor
        }
        let excluded = ["Получить смету", "Завершённая работа", "TRACE-24-PRIVATE-SYNTHETIC",
                        "Подготовить демо", "Обновить план", "Согласовать контракт"]
        guard excluded.allSatisfy({ !editor.string.contains($0) }), sheet.makeFirstResponder(editor) else {
            throw ReleaseSmokeModel.Failure.check("request_scope_or_editor")
        }
        let addition = "\nОбсудим на планёрке."
        let edited = editor.string + addition
        editor.insertText(addition, replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        _ = try await wait("request_edit") { editor.string == edited ? true : nil }
        _ = try await wait("refresh_available") { model.canRefresh ? true : nil }
        await model.refresh()
        _ = try await wait("request_survived_refresh") {
            guard case .connected = model.connection, window.attachedSheet === sheet,
                  let restored = sourceEditor(sheet.contentView, containing: addition) else { return nil as Bool? }
            return restored.string == edited ? true : nil
        }
        try await capture(sheet, name: "request")
        try await planningClick("portfolio-copy", window: sheet)
        let copy = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("portfolio-request.txt")
        _ = try await wait("request_copied") {
            (try? String(contentsOf: copy, encoding: .utf8)) == edited ? true : nil
        }
        try await planningClick("portfolio-back", window: sheet)
        try await planningClick("portfolio-open:" + project, window: sheet)
        try await planningDismissed(window, step: "portfolio_open_project")
        try await see("project-summary-item:" + planningID(20), in: window)
    }

    private func exerciseBoard(_ window: NSWindow, model: WorkspaceModel) async throws {
        try await planningClick("sidebar-planner", window: window)
        try await planningClick("planner-board", window: window)
        try await see("planner-board-total:5", in: window)
        for count in ["overdue:2", "today:0", "later:2", "undated:1"] {
            try await see("planner-board-count:" + count, in: window)
        }
        try await capture(window, name: "board-wide")
        try await searchTools("Атлас", marker: "planner-search", in: window)
        try await see("planner-board-total:4", in: window)
        try await planningClick("planner-save-filter", window: window)
        let save = try await planningSheet(window, first: "planner-filter-name")
        try await searchTools("Запуск", marker: "planner-filter-name", in: save)
        try await planningClick("planner-filter-save", window: save)
        try await planningDismissed(window, step: "saved_filter")
        try await planningClick("planner-reset-filters", window: window)
        try await see("planner-board-total:5", in: window)
        try await planningClick("planner-saved-filters", window: window)
        let marker = "planner-filter-apply:Запуск"
        let apply = try await planningSheet(window, first: marker)
        try await planningClick(marker, window: apply)
        try await planningDismissed(window, step: "applied_filter")
        try await see("planner-board-total:4", in: window)
        try await see("planner-board-count:later:1", in: window)
        try await planningClick("planner-saved-filters", window: window)
        let remove = try await planningSheet(window, first: "planner-filter-delete:Запуск")
        try await planningClick("planner-filter-delete:Запуск", window: remove)
        try await planningClick("planner-filter-delete-confirm", window: remove)
        try await see("planner-filters-empty", in: remove)
        try await planningClick("planner-filter-close", window: remove)
        try await planningDismissed(window, step: "deleted_filter")
        try await see("planner-board-total:4", in: window)
        window.setContentSize(NSSize(width: 680, height: 440))
        try await adaptiveAppearance(.dark, model: model, window: window)
        try await see("planner-board-total:4", in: window)
        try await capture(window, name: "board-compact")
        window.setContentSize(NSSize(width: 1120, height: 740))
        try await adaptiveAppearance(.light, model: model, window: window)
        // Appearance can change before SwiftUI replaces the stacked compact
        // lanes. Only click once the four desktop columns are on the same row.
        let item = planningID(20)
        _ = try await wait("board_wide_after_resize") { () -> Bool? in
            let columns = ["overdue", "today", "later", "undated"].compactMap { lane -> NSRect? in
                guard let label = visibleLabel("planner-board-column:" + lane, window: window) else {
                    return nil
                }
                return label.convert(label.bounds, to: nil)
            }
            guard columns.count == 4, let button = visibleLabel("planner-card-complete:" + item, window: window),
                  columns[0].contains(button.convert(button.bounds, to: nil)) else { return nil }
            for (left, right) in zip(columns, columns.dropFirst()) {
                guard left.maxX <= right.minX, abs(left.maxY - right.maxY) <= 1 else { return nil }
            }
            return true
        }
        try await see("planner-card-complete:" + item, in: window)
        try await planningClick("planner-card-complete:" + item, window: window)
        let confirm = try await planningSheet(window, first: "planner-confirm-task:" + item)
        try await planningClick("planner-confirm", window: confirm)
        try await planningDismissed(window, step: "board_confirm")
        try await see("planner-result:1:0", in: window)
        try await see("planner-board-total:3", in: window)
        try await see("planner-board-count:overdue:1", in: window)
    }

    private func exerciseAvailability(_ window: NSWindow) async throws {
        try await planningClick("sidebar-calendar", window: window)
        try await see("calendar-entry:" + planningID(30), in: window)
        try await planningClick("calendar-find-time", window: window)
        let sheet = try await planningSheet(window, first: "calendar-availability-ready")
        for id in [30, 31] { try await see("calendar-conflict:" + planningID(id), in: sheet) }
        for marker in ["calendar-slot:09:00", "calendar-slot:09:15", "calendar-slot:09:30",
                       "calendar-conflict:" + planningID(32)] {
            guard nativeLabel(marker, window: sheet) == nil else {
                throw ReleaseSmokeModel.Failure.check("unexpected:" + marker)
            }
        }
        try await see("calendar-slot:09:45", in: sheet)
        try await capture(sheet, name: "availability")
        try await planningClick("calendar-slot:09:45", window: sheet)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd"
        let draft = "meeting-slot:" + formatter.string(from: Date()) + " 09:45"
        let meeting = try await wait("prefilled_meeting") {
            guard let meeting = window.attachedSheet, meeting !== sheet,
                  visibleLabel(draft, window: meeting) != nil else { return nil as NSWindow? }
            return meeting
        }
        try await planningClick("meeting-cancel", window: meeting)
        try await planningDismissed(window, step: "cancelled_meeting")
    }
}
#endif
