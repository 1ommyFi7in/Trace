#if TRACE_RELEASE_SMOKE
import AppKit
import Foundation
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func dailyWorkspace(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        do {
            try await checkDailyOverview(model, window: window)
            try await checkDailySourceReturns(model, window: window)
            let draft = try await editDailyMeeting(model, window: window)
            try await checkDailyHistory(model, window: window)
            try await checkDailyPlanner(model, window: window)
            try route(.inbox)
            _ = try await wait("daily_draft_restored") {
                model.section == .inbox && ReleaseSmokeModel.usabilityHasDraft(model, draft)
                    && findTextEditor(window.contentView, text: draft) != nil ? true : nil
            }
        } catch ReleaseSmokeModel.Failure.check(let step) {
            let menu = navigationMenu()
            let keys = ["Назад", "Вперёд"].map { title in
                guard let item = menu?.item(withTitle: title) else { return "missing" }
                let equivalent = item.keyEquivalent.isEmpty ? "empty" : item.keyEquivalent
                return "\(item.isEnabled)/\(equivalent)/target=\(item.target != nil)"
            }.joined(separator: ",")
            let editor = (window.firstResponder as? NSTextView)?.isEditable == true
            let state = "section=\(model.section?.rawValue ?? "none") editing=\(model.workspaceEditingText) editor=\(editor)"
            let history = "back=\(model.backSection?.rawValue ?? "none") forward=\(model.forwardSection?.rawValue ?? "none")"
            let focus = "key=\(window.isKeyWindow)/\(model.workspaceIsKey) canNavigate=\(model.canNavigateWorkspace)"
            throw ReleaseSmokeModel.Failure.check("\(step) \(state) \(history) \(focus) menu=\(keys)")
        }
        return ["agenda": "public+dated+open", "history": "toolbar+keyboard+collapsed",
                "draft": "preserved", "planner": "filters+workload+board"]
    }

    private func checkDailyOverview(_ model: WorkspaceModel, window: NSWindow) async throws {
        for (name, size, appearance) in [
            ("design-light", NSSize(width: 1440, height: 900), TraceAppearance.light),
            ("wide-light", NSSize(width: 1120, height: 740), TraceAppearance.light),
            ("medium-light", NSSize(width: 820, height: 580), TraceAppearance.light),
            ("compact-dark", NSSize(width: 680, height: 440), TraceAppearance.dark),
        ] {
            window.setContentSize(size)
            try await adaptiveAppearance(appearance, model: model, window: window)
            let initialPortfolio: NSRect? = size.width >= 1120 ? try await wait("daily_portfolio_initial") {
                guard model.section == .overview, let content = window.contentView, content.bounds.size == size,
                      visibleLabel("overview-meeting:" + planningID(31), window: window) != nil,
                      let button = visibleLabel("overview-portfolio", window: window) else { return nil as NSRect? }
                return button.convert(button.bounds, to: content)
            } : nil
            _ = try await wait("daily_overview_" + name) {
                model.section == .overview && window.contentView?.bounds.size == size
                    && nativeLabel("overview-meeting:" + planningID(30), window: window) != nil
                    && nativeLabel("overview-meeting:" + planningID(31), window: window) != nil ? true : nil
            }
            for index in [32, 33] {
                guard nativeLabel("overview-meeting:" + planningID(index), window: window) == nil else {
                    throw ReleaseSmokeModel.Failure.check("unexpected_daily_meeting_\(index)")
                }
            }
            if let initialPortfolio {
                guard let content = window.contentView, let button = visibleLabel("overview-portfolio", window: window),
                      let meeting = visibleLabel("overview-meeting:" + planningID(30), window: window) else {
                    throw ReleaseSmokeModel.Failure.check("daily_portfolio_visible")
                }
                let final = button.convert(button.bounds, to: content)
                let first = meeting.convert(meeting.bounds, to: content)
                let below = content.isFlipped ? final.minY >= first.maxY : final.maxY <= first.minY
                guard abs(final.midX - initialPortfolio.midX) <= 2, abs(final.midY - initialPortfolio.midY) <= 2,
                      below else {
                    throw ReleaseSmokeModel.Failure.check("daily_portfolio_position")
                }
                try await checkMacOSRhythm(window, row: "Черновик встречи")
            }
            try await capture(window, name: "overview-" + name)
        }
    }

    private func checkDailySourceReturns(_ model: WorkspaceModel, window: NSWindow) async throws {
        // The previous capture is the automatic compact menu. Open the full
        // sidebar before exercising the return paths at this same width.
        if visibleLabel("workspace-menu", window: window) != nil {
            try await toggleSidebarShortcut(window)
            _ = try await sidebarWidth(window, visible: true)
        }
        let body = "Проверить макеты"
        guard let id = UUID(uuidString: planningID(20)) else {
            throw ReleaseSmokeModel.Failure.check("daily_task_id")
        }
        for (section, card, marker) in [
            (WorkspaceSection.focus, "", body),
            (.people, "Анна Орлова", body),
            (.projects, "Атлас", "project-summary-item:" + planningID(20)),
        ] {
            let source = section.rawValue
            try await planningClick("sidebar-" + source, window: window)
            _ = try await wait("daily_source_" + source) { model.section == section ? true : nil }
            if !card.isEmpty {
                try await planningClick("directory-row:" + card, window: window)
                try await see("directory-back", in: window)
            }
            if section == .projects {
                _ = try await wait("daily_project_summary") { nativeLabel(marker, window: window) }
                try await capture(window, name: "project-compact-dark")
            }
            try await revealRow(marker, window: window)
            try await planningClick(marker, window: window)
            let back = "inbox-return-" + source
            _ = try await wait("daily_open_" + source) {
                ReleaseSmokeModel.projectSummaryEntry(model, id: id)
                    && ReleaseSmokeModel.layoutSelection(model) == body
                    && visibleLabel(back, window: window) != nil ? true : nil
            }
            try await planningClick(back, window: window)
            _ = try await wait("daily_return_" + source) {
                guard model.section == section else { return nil as Bool? }
                if card.isEmpty { return visibleLabel("focus-complete:" + body, window: window) != nil ? true : nil }
                return visibleLabel(card, window: window) != nil
                    && visibleLabel("directory-back", window: window) != nil
                    && visibleLabel("directory-row:" + card, window: window) == nil ? true : nil
            }
            try await revealRow(marker, window: window)
        }
        try await planningClick("sidebar-overview", window: window)
        _ = try await wait("daily_overview_before_resize") { model.section == .overview ? true : nil }
        window.setContentSize(NSSize(width: 1120, height: 740))
        try await adaptiveAppearance(.light, model: model, window: window)
        _ = try await wait("daily_return_to_overview") {
            model.section == .overview && visibleLabel("overview-meeting:" + planningID(30), window: window) != nil
                ? true : nil
        }
    }

    func revealRow(_ marker: String, window: NSWindow) async throws {
        try await waitForWorkspaceKey(window, step: "row_key:" + marker)
        var previous: NSRect?
        _ = try await wait("row_center:" + marker) {
            guard window.isKeyWindow, let row = nativeLabel(marker, window: window), !row.bounds.isEmpty else {
                previous = nil
                return nil as Bool?
            }
            let center = NSPoint(x: row.bounds.midX, y: row.bounds.midY)
            guard row.visibleRect.contains(center) else {
                previous = nil
                row.scrollToVisible(row.bounds)
                return nil
            }
            let frame = row.convert(row.bounds, to: nil)
            defer { previous = frame }
            guard frame == previous else { return nil }
            return true
        }
    }

    private func editDailyMeeting(_ model: WorkspaceModel, window: NSWindow) async throws -> String {
        let original = "Планирование запуска"
        guard let id = UUID(uuidString: planningID(30)) else {
            throw ReleaseSmokeModel.Failure.check("daily_meeting_id")
        }
        try await planningClick("overview-meeting:" + planningID(30), window: window)
        let editor = try await wait("daily_meeting_editor") {
            guard ReleaseSmokeModel.projectSummaryEntry(model, id: id) else { return nil as NSTextView? }
            return findTextEditor(window.contentView, text: original)
        }
        guard window.makeFirstResponder(editor), window.firstResponder === editor else {
            throw ReleaseSmokeModel.Failure.check("daily_editor_focus")
        }
        try await selectAllText(in: window)
        let draft = original + " — подготовить вопросы"
        try key(draft, code: 0, window: window)
        _ = try await wait("daily_draft") {
            editor.string == draft && ReleaseSmokeModel.usabilityHasDraft(model, draft) ? true : nil
        }
        _ = try await wait("daily_editor_shortcuts_disabled") {
            guard model.workspaceEditingText, let menu = navigationMenu(),
                  let back = menu.item(withTitle: "Назад"), let forward = menu.item(withTitle: "Вперёд") else {
                return nil as Bool?
            }
            return back.isEnabled && back.keyEquivalent.isEmpty && forward.keyEquivalent.isEmpty ? true : nil
        }
        try key("[", code: 33, modifiers: .command, window: window)
        try key("]", code: 30, modifiers: .command, window: window)
        try key("х", code: 33, modifiers: .command, window: window)
        guard model.section == .inbox, window.firstResponder === editor,
              ReleaseSmokeModel.usabilityHasDraft(model, draft) else {
            throw ReleaseSmokeModel.Failure.check("daily_editor_history_shortcut")
        }
        try await planningClick("inbox-return", window: window)
        _ = try await wait("daily_return") {
            model.section == .overview && ReleaseSmokeModel.usabilityHasDraft(model, draft) ? true : nil
        }
        return draft
    }

    private func checkDailyHistory(_ model: WorkspaceModel, window: NSWindow) async throws {
        let meeting = "calendar-entry:" + planningID(30)
        // The schedule is refreshed on return from the editor. Its heading
        // is installed before either meeting and can still be moving.
        try await waitForWorkspaceKey(window, step: "daily_schedule_return_key")
        var stable = 0
        var position: NSRect?
        _ = try await wait("daily_schedule_loaded") {
            guard model.section == .overview, !model.workspaceEditingText,
                  visibleLabel("overview-meeting:" + planningID(30), window: window) != nil,
                  visibleLabel("overview-meeting:" + planningID(31), window: window) != nil,
                  let link = visibleLabel("overview-today-calendar", window: window) else {
                stable = 0
                return nil as Bool?
            }
            let frame = link.convert(link.bounds, to: nil)
            stable = position == frame ? stable + 1 : 0
            position = frame
            return stable >= 4 ? true : nil
        }
        try await planningClick("overview-today-calendar", window: window)
        _ = try await wait("daily_calendar_opened") { model.section == .calendar ? true : nil }
        try await see(meeting, in: window)
        try await see("calendar-entry:" + planningID(31), in: window)
        guard model.section == .calendar, model.backSection == .overview else {
            throw ReleaseSmokeModel.Failure.check("daily_calendar_history")
        }
        try await capture(window, name: "calendar-wide-light")
        try await planningClick("workspace-back", window: window)
        _ = try await wait("daily_toolbar_back") {
            model.section == .overview && model.forwardSection == .calendar ? true : nil
        }
        try await planningClick("workspace-forward", window: window)
        _ = try await wait("daily_toolbar_forward") {
            model.section == .calendar && model.backSection == .overview ? true : nil
        }
        let expanded = try await sidebarWidth(window, visible: true)
        try await planningClick("workspace-sidebar-toggle", window: window)
        _ = try await sidebarWidth(window, visible: false, reference: expanded)
        for (title, shortcut, target) in [
            ("Назад", "[", WorkspaceSection.overview),
            ("Вперёд", "]", .calendar),
        ] {
            let menu = try await wait("daily_menu_" + target.rawValue) {
                guard !model.workspaceEditingText, let menu = navigationMenu(),
                      let item = menu.item(withTitle: title), item.isEnabled, item.action != nil,
                      item.keyEquivalent == shortcut,
                      item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == .command else {
                    return nil as NSMenu?
                }
                return menu
            }
            menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
            _ = try await wait("daily_menu_action_" + target.rawValue) { model.section == target ? true : nil }
        }
        for (character, code, target) in [
            ("[", UInt16(33), WorkspaceSection.overview), ("]", 30, .calendar),
            ("х", 33, .overview), ("ъ", 30, .calendar),
        ] {
            let step = "daily_keyboard_" + character
            try await waitForWorkspaceKey(window, step: step + "_focus")
            try key(character, code: code, modifiers: .command, window: window)
            _ = try await wait(step) {
                model.section == target && visibleLabel("sidebar-" + target.rawValue, window: window) == nil
                    ? true : nil
            }
        }
        try await see(meeting, in: window)
        try await planningClick("workspace-sidebar-toggle", window: window)
        _ = try await sidebarWidth(window, visible: true, reference: expanded)
    }

    private func checkDailyPlanner(_ model: WorkspaceModel, window: NSWindow) async throws {
        try await planningClick("sidebar-planner", window: window)
        try await see("planner-mode:week", in: window)
        try await planningClick("workspace-back", window: window)
        _ = try await wait("daily_planner_to_calendar") {
            model.section == .calendar && model.forwardSection == .planner ? true : nil
        }
        try await planningClick("workspace-forward", window: window)
        try await see("planner-mode:week", in: window)
        try await planningClick("planner-filter-toggle", window: window)
        try await see("planner-filter-options", in: window)
        try await capture(window, name: "planner-filters-light")
        try await planningClick("planner-filter-toggle", window: window)
        _ = try await wait("daily_filters_collapsed") {
            nativeLabel("planner-filter-options", window: window) == nil ? true : nil
        }
        try await planningClick("planner-workload", window: window)
        try await see("planner-mode:workload", in: window)
        try await planningClick("planner-board", window: window)
        try await see("planner-mode:board", in: window)
        try await see("planner-board-total:5", in: window)
        window.setContentSize(NSSize(width: 680, height: 440))
        try await adaptiveAppearance(.dark, model: model, window: window)
        _ = try await wait("daily_compact_planner") {
            window.contentView?.bounds.size == NSSize(width: 680, height: 440)
                && visibleLabel("planner-mode:board", window: window) != nil ? true : nil
        }
        try await capture(window, name: "planner-compact-dark")
    }
}
#endif
