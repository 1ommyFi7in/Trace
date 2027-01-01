#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    /// Compare sibling controls in window coordinates, including AppKit's toolbar.
    /// A hidden or clipped required target is an error even if SwiftUI laid it out.
    func glassFrames(_ markers: [String], in window: NSWindow, step: String) throws -> Int {
        let bounds = NSRect(origin: .zero, size: window.frame.size).insetBy(dx: -1, dy: -1)
        var frames: [(String, NSRect)] = []
        for marker in markers {
            guard let label = visibleLabel(marker, window: window) else {
                throw ReleaseSmokeModel.Failure.check("\(step)_missing:\(marker)")
            }
            let frame = label.convert(label.bounds, to: nil)
            guard frame.width > 1, frame.height > 1, bounds.contains(frame),
                  label.visibleRect.width >= label.bounds.width - 1.5,
                  label.visibleRect.height >= label.bounds.height - 1.5 else {
                throw ReleaseSmokeModel.Failure.check("\(step)_clipped:\(marker) \(frame) \(label.visibleRect)")
            }
            for (name, other) in frames {
                let overlap = other.intersection(frame)
                if overlap.width > 1 && overlap.height > 1 {
                    throw ReleaseSmokeModel.Failure.check("\(step)_overlap:\(name) \(marker) \(overlap)")
                }
            }
            frames.append((marker, frame))
        }
        return frames.count + (frames.count * (frames.count - 1)) / 2
    }

    private func glassColumns(_ window: NSWindow, step: String) throws -> Int {
        func rect(_ marker: String) throws -> NSRect {
            guard let label = visibleLabel(marker, window: window), !label.bounds.isEmpty else {
                throw ReleaseSmokeModel.Failure.check("\(step)_column_missing:\(marker)")
            }
            return label.convert(label.bounds, to: nil)
        }
        let material = try rect("workspace-sidebar-surface")
        let navigation = try rect("workspace-sidebar")
        let content = try rect("workspace-content")
        // The material continues behind the title bar. Both interactive columns
        // start below the title bar and meet at the same vertical split.
        let offsets = [material.minY, material.maxY - window.frame.height,
                       material.minX, material.maxX - navigation.maxX,
                       navigation.maxX - content.minX, content.maxX - window.frame.width,
                       navigation.minY - content.minY, navigation.maxY - content.maxY]
        guard offsets.allSatisfy({ abs($0) <= 1 }) else {
            throw ReleaseSmokeModel.Failure.check("\(step)_columns:\(material) \(navigation) \(content)")
        }
        return offsets.count
    }

    private func glassToolbar(_ window: NSWindow, compact: Bool, step: String) throws -> Int {
        var markers = ["workspace-command-palette", "toolbar-quick-entry",
                       compact ? "workspace-menu" : "workspace-sidebar-toggle"]
        if visibleLabel("workspace-path", window: window) != nil { markers.append("workspace-path") }
        let controls = try glassFrames(markers, in: window, step: step)
        return compact ? controls : controls + (try glassColumns(window, step: step))
    }

    private func glassActions(_ section: WorkspaceSection, in window: NSWindow, step: String) throws -> Int {
        let names: [String]
        switch section {
        case .overview:
            names = ["layout-overview-date", "layout-overview-title"] +
                (visibleLabel("overview-create", window: window) == nil ? [] :
                    ["overview-create", "overview-import", "overview-new-meeting"])
        case .inbox: names = ["inbox-with-attachments", "inbox-search"]
        case .focus: names = ["focus-reminders", "focus-add-waiting", "focus-add-action"]
        case .planner:
            names = ["planner-refresh", "planner-previous", "planner-today", "planner-next",
                     "planner-search", "planner-filter-toggle"]
        case .calendar:
            names = ["calendar-new", "calendar-today", "calendar-prev", "calendar-next",
                     "calendar-find-time", "calendar-export"]
        case .meetings:
            let filter = visibleLabel("meeting-history-filter", window: window) != nil ?
                ["meeting-history-filter"] : ["meeting-history-agreements", "meeting-history-decisions"]
            names = ["meeting-person"] + filter
        case .quarter:
            names = ["quarter-number", "quarter-year", "quarter-zone", "quarter-period:Неделя",
                     "quarter-period:Месяц", "quarter-period:Квартал", "quarter-person", "quarter-project"]
        case .transfer: names = ["Импорт саммари…", "Импорт из Obsidian…"]
        case .settings: names = ["settings-tab:Оформление", "settings-tab:Уведомления", "settings-tab:Горячие клавиши"]
        case .growth: names = ["growth-unlock"]
        case .people, .projects, .personal: return 0
        }
        return try glassFrames(names, in: window, step: step)
    }

    private func glassExport(_ window: NSWindow, width: Int) async throws -> Int {
        let marker = "Экспорт задач в CSV…"
        _ = try await wait("glass_csv_visible") {
            guard let label = nativeLabel(marker, window: window), !label.bounds.isEmpty else { return nil as Bool? }
            guard label.visibleRect.contains(label.bounds.insetBy(dx: 1, dy: 1)) else {
                label.scrollToVisible(label.bounds.insetBy(dx: 0, dy: -12))
                return nil
            }
            return true
        }
        try await planningClick(marker, window: window)
        let sheet = try await wait("glass_export") { window.attachedSheet }
        let name = "glass-csv-\(width)"
        try await see("csv-export-save", in: sheet)
        try await capture(sheet, name: name)
        let markers = ["csv-export-close", "csv-export-archive", "csv-export-tasks",
                       "csv-export-cancel", "csv-export-save"]
        var checks = try glassFrames(markers, in: sheet, step: name)
        try await planningClick("csv-export-archive", window: sheet)
        checks += try glassFrames(markers, in: sheet, step: name + "_archive")
        try await planningClick("csv-export-cancel", window: sheet)
        _ = try await wait("glass_export_cancel") { window.attachedSheet == nil ? true : nil }
        try await waitForWorkspaceKey(window, step: name + "_dismissed")
        return checks
    }

    private func glassReports(_ window: NSWindow, width: Int) async throws -> Int {
        var checks = 0
        for (period, picker) in [("Неделя", "week"), ("Месяц", "month"), ("Квартал", "number")] {
            let name = "glass-\(picker)-\(width)"
            try await planningClick("quarter-period:" + period, window: window)
            try await see("quarter-" + picker, in: window)
            let row = "quarter-row:" + planningID(31)
            try await see(row, in: window)
            if width == 1440 && picker == "week" {
                try await planningClick(row, window: window)
                try await planningClick("quarter-prepare", window: window)
                try await see("quarter-save", in: window)
                checks += try glassFrames([row, "quarter-prepare", "quarter-save"], in: window, step: name)
            }
            try await capture(window, name: name)
            if nativeLabel("quarter-error", window: window) != nil {
                throw ReleaseSmokeModel.Failure.check(name + "_load_error")
            }
            checks += try glassFrames(["quarter-period:Неделя", "quarter-period:Месяц", "quarter-period:Квартал",
                                       "quarter-" + picker, "quarter-zone", "quarter-project", "quarter-person"],
                                      in: window, step: name)
        }
        return checks
    }

    private func glassSearch(_ window: NSWindow, model: WorkspaceModel, compact: Bool) async throws -> Int {
        let sheet = try await openSharedSearch(window)
        try await replaceSharedQuery("Обсуждение макетов", sheet: sheet)
        let id = planningID(31)
        let preview = "shared-search-preview:entry:" + id
        let row = "shared-search-row:" + id
        let action = "shared-search-open:entry:" + id
        let name = compact ? "glass-search-compact" : "glass-search"
        try await see(preview, in: sheet)
        try await see(action, in: sheet)
        try await capture(sheet, name: name)
        var checks = try glassFrames([row, preview], in: sheet, step: name)
        checks += try glassFrames([row, action], in: sheet, step: name)
        if compact {
            try key("\u{1B}", code: 53, window: sheet)
            _ = try await wait("glass_search_escape") { window.attachedSheet == nil ? true : nil }
        } else {
            let project = "project:" + planningID(10)
            let chip = "shared-search-chip:" + project
            try await see(chip, in: sheet)
            checks += try glassFrames([chip, action, "shared-search-chip:person:" + planningID(1)],
                                     in: sheet, step: "glass_chips")
            try await planningClick(chip, window: sheet)
            try await see("shared-search-preview:" + project, in: sheet)
            try await see("shared-search-related-selected:" + project, in: sheet)
            try key("\r", code: 36, window: sheet)
            _ = try await wait("glass_open_related_project") {
                window.attachedSheet == nil && model.section == .projects ? true : nil
            }
        }
        try await waitForWorkspaceKey(window, step: name + "_dismissed")
        return checks
    }

    private func glassMenu(_ window: NSWindow, model: WorkspaceModel) async throws -> Int {
        try await planningClick("workspace-menu", window: window)
        let menu = try await wait("glass_menu_open") {
            NSApp.windows.first { $0.isVisible && visibleLabel("workspace-menu-panel", window: $0) != nil }
        }
        try await capture(window, name: "glass-menu")
        let rows = ["workspace-menu-brand", "workspace-menu-close", "workspace-menu-storage"]
            + WorkspaceSection.allCases.map { "workspace-menu-" + $0.rawValue }
        var checks = try glassFrames(rows, in: menu, step: "glass_menu")
        try await press("workspace-menu-calendar", window: menu)
        _ = try await wait("glass_menu_calendar") {
            model.section == .calendar && !menu.isVisible &&
                visibleLabel("calendar-new", window: window) != nil ? true : nil
        }
        try await waitForWorkspaceKey(window, step: "glass_menu_dismissed")
        try await toggleSidebarShortcut(window)
        _ = try await sidebarWidth(window, visible: true)
        try await see("sidebar-calendar", in: window)
        checks += try glassColumns(window, step: "glass_pinned")
        try await capture(window, name: "glass-pinned")
        try await toggleSidebarShortcut(window)
        try await see("workspace-menu", in: window)
        return checks
    }

    func glassWorkspace(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        let sections = WorkspaceSection.commonGroups.flatMap { $0 }
        var checked = Set<WorkspaceSection>()
        var checks = 0
        for (width, height) in [(1440, 900), (1120, 740), (820, 580), (680, 440)] {
            let size = NSSize(width: width, height: height)
            let compact = width < 760
            window.setContentSize(size)
            try await adaptiveAppearance(width == 820 ? .dark : .light, model: model, window: window)
            _ = try await wait("glass_size_\(width)") {
                window.contentView?.bounds.size == size &&
                    visibleLabel(compact ? "workspace-menu" : "sidebar-overview", window: window) != nil ? true : nil
            }
            for section in sections {
                if model.section != section { try route(section) }
                let name = "glass-\(width)-" + section.rawValue
                _ = try await wait(name) { model.section == section ? true : nil }
                if section == .overview {
                    try await see("layout-overview-title", in: window)
                    if width == 1440 { try await see("sidebar-inbox-count", in: window) }
                }
                if section == .meetings {
                    _ = try await wait(name + "_loaded") {
                        nativeLabel("meeting-history-entry:" + planningID(31), window: window)
                    }
                }
                try await capture(window, name: name)
                checks += try glassToolbar(window, compact: compact, step: name)
                checks += try glassActions(section, in: window, step: name)
                if section == .people || section == .projects {
                    if visibleLabel("directory-back", window: window) != nil {
                        try await planningClick("directory-back", window: window)
                        try await see("directory-archive", in: window)
                        try await capture(window, name: name + "-list")
                    }
                    checks += try glassFrames(["directory-archive", "directory-search"], in: window, step: name)
                    guard let archive = visibleLabel("directory-archive", window: window),
                          archive.bounds.height < 32, archive.bounds.width > 54 else {
                        throw ReleaseSmokeModel.Failure.check(name + "_wrapped_archive")
                    }
                    if section == .people, width == 1440 {
                        checks += try glassFrames(["directory-archive", "directory-search", "directory-team-picker"],
                                                  in: window, step: name)
                    }
                }
                if !compact {
                    if width == 820 {
                        guard let panel = visibleLabel("workspace-sidebar", window: window),
                              (50...90).contains(panel.bounds.width),
                              visibleLabel("sidebar-text:overview", window: window) == nil else {
                            throw ReleaseSmokeModel.Failure.check("glass_rail_width")
                        }
                    }
                    let rows = WorkspaceSection.allCases.map { "sidebar-" + $0.rawValue }
                    checks += try glassFrames(rows, in: window, step: name)
                }
                if width == 1440 || compact {
                    if section == .quarter { checks += try await glassReports(window, width: width) }
                    if section == .transfer { checks += try await glassExport(window, width: width) }
                }
                checked.insert(section)
            }
            try route(.overview)
            try await see("layout-overview-title", in: window)
            if width == 1440 {
                try await capture(window, name: "glass-wide")
                try await adaptiveAppearance(.dark, model: model, window: window)
                try await capture(window, name: "glass-dark")
                checks += try glassToolbar(window, compact: false, step: "glass-dark")
                try await adaptiveAppearance(.light, model: model, window: window)
                checks += try await glassSearch(window, model: model, compact: false)
                try route(.overview)
            } else if compact {
                try await capture(window, name: "glass-compact")
                checks += try await glassSearch(window, model: model, compact: true)
                checks += try await glassMenu(window, model: model)
            }
        }
        guard checked.count == sections.count else {
            throw ReleaseSmokeModel.Failure.check("glass_sections")
        }
        return ["sections": String(checked.count), "checks": String(checks)]
    }
}
#endif
