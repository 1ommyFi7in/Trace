#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func offlineScenario(phase: String, window: NSWindow) async throws -> [String: String] {
        let action = "34000000-0000-4000-8000-000000000001"
        let note = "34000000-0000-4000-8000-000000000002"
        let incoming = "34000000-0000-4000-8000-000000000004"
        let button = phase == "offline-edit" ? "offline-open" : "offline-sidebar"
        try await see(button, in: window)
        try await planningClick(button, window: window)
        let sheet = try await planningSheet(window, first: "offline-new")
        try await see("offline-row:" + action, in: sheet)
        try await see("offline-row:" + note, in: sheet)

        func type(_ old: String, _ replacement: String, pending: Int) async throws {
            let editor = try await wait("offline_editor_\(pending)") { findTextEditor(sheet.contentView, text: old) }
            guard !editor.isFieldEditor, sheet.makeFirstResponder(editor) else {
                throw ReleaseSmokeModel.Failure.check("offline_focus")
            }
            editor.insertText(replacement, replacementRange: NSRange(location: 0, length: old.utf16.count))
            _ = try await wait("offline_text") { editor.string == replacement ? true : nil }
            try await planningClick("offline-save", window: sheet)
            try await see("offline-pending:\(pending)", in: sheet)
        }

        switch phase {
        case "offline-cache":
            try await see("offline-pending:0", in: sheet)
            try await capture(sheet, name: "shared-cache")
        case "offline-edit":
            try await planningClick("offline-row:" + action, window: sheet)
            try await see("offline-selected:" + action, in: sheet)
            try await type("Проверить сборку", "Проверить сборку на Mac", pending: 1)
            try await planningClick("offline-row:" + note, window: sheet)
            try await see("offline-selected:" + note, in: sheet)
            try await type("План проверки", "План с этого Mac", pending: 2)
            try await planningClick("offline-new-task", window: sheet)
            try await type("", "Подготовить отчёт", pending: 3)
            try await capture(sheet, name: "without-postgres")
        case "offline-reconcile":
            try await see("offline-row:" + incoming, in: sheet)
            try await see("offline-pending:1", in: sheet)
            try await planningClick("offline-row:" + note, window: sheet)
            try await see("offline-conflict", in: sheet)
            try await capture(sheet, name: "conflict")
            try await planningClick("offline-copy", window: sheet)
            try await see("offline-pending:0", in: sheet)
            try await capture(sheet, name: "reconciled")
        default: throw ReleaseSmokeModel.Failure.check("offline_phase")
        }
        try await planningClick("offline-close", window: sheet)
        try await planningDismissed(window, step: phase)
        return ["offline": phase]
    }
}
#endif
