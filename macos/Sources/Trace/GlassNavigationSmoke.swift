#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func glassNavigation(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        let person = "directory-row:Участник проверки"
        let action = "Записать решение"
        let waiting = "Получить ответ"
        let meeting = "directory-person-meeting"
        let buttons = [meeting, "directory-person-prepare", "directory-edit", "directory-actions",
                       "directory-tab-related", "directory-tab-waiting", "directory-back"]
        let toolbar = ["workspace-command-palette", "toolbar-quick-entry"]
        var checks = 0

        func rect(_ marker: String) throws -> NSRect {
            guard let label = visibleLabel(marker, window: window) else {
                throw ReleaseSmokeModel.Failure.check("missing:" + marker)
            }
            return label.convert(label.bounds, to: nil)
        }

        window.setContentSize(NSSize(width: 1440, height: 900))
        try await adaptiveAppearance(.dark, model: model, window: window)
        try await see("sidebar-people", in: window)
        try await planningClick("sidebar-people", window: window)
        try await see(person, in: window)
        checks += try glassFrames(["sidebar-search", "sidebar-overview", "sidebar-people"] + toolbar,
                                  in: window, step: "navigation")
        try await planningClick(person, window: window)
        for (width, appearance) in [(1440, TraceAppearance.dark), (680, TraceAppearance.light)] {
            if width == 680 {
                window.setContentSize(NSSize(width: 680, height: 540))
                try await adaptiveAppearance(appearance, model: model, window: window)
                try await see("workspace-menu", in: window)
            }
            for label in buttons + toolbar + [action, waiting] { try await see(label, in: window) }
            let step = "people-\(width)"
            checks += try glassFrames(buttons + toolbar, in: window, step: step)
            let initial = try rect(meeting)
            let edit = try rect("directory-edit"), menu = try rect("directory-actions")
            guard abs(menu.height - edit.height) <= 1, abs(menu.midY - edit.midY) <= 1 else {
                throw ReleaseSmokeModel.Failure.check("directory_alignment_\(edit)_\(menu)")
            }
            try await planningClick("directory-tab-waiting", window: window)
            _ = try await wait("filtered_" + step) {
                visibleLabel(action, window: window) == nil && visibleLabel(waiting, window: window) != nil ? true : nil
            }
            guard try rect(meeting) == initial else { throw ReleaseSmokeModel.Failure.check("meeting_moved_" + step) }
            try await capture(window, name: step)
            try await planningClick("directory-tab-related", window: window)
            try await see(action, in: window)
            guard try rect(meeting) == initial else { throw ReleaseSmokeModel.Failure.check("meeting_return_" + step) }
        }
        try await planningClick("directory-back", window: window)
        try await see(person, in: window)
        try await see("directory-search", in: window)
        try await capture(window, name: "person-list")
        return ["navigation": "people+waiting+related+back", "checks": String(checks)]
    }
}
#endif
