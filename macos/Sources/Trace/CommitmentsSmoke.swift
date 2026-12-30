#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func commitments(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        let row = "commitment-row:27000000-0000-4000-8000-000000000027"
        try await adaptiveAppearance(.light, model: model, window: window)
        try route(.focus)
        try await see("focus-commitments", in: window)
        try await planningClick("focus-commitments", window: window)
        try await see(row, in: window)
        try await capture(window, name: "commitment-list")
        try await planningClick(row, window: window)
        try await see("commitment-source", in: window)
        try await see("commitment-event:2", in: window)
        try await capture(window, name: "commitment-history")
        try await see("commitment-finish", in: window)
        try await planningClick("commitment-finish", window: window)
        let sheet = try await planningSheet(window, first: "commitment-confirm-finish")
        let outcome = "Макет **проверен**"
        let editor = try await wait("commitment_result_editor") { findTextEditor(sheet.contentView, text: "") }
        guard !editor.isFieldEditor, sheet.makeFirstResponder(editor) else {
            throw ReleaseSmokeModel.Failure.check("commitment_result_focus")
        }
        editor.insertText(outcome, replacementRange: NSRange(location: 0, length: 0))
        _ = try await wait("commitment_result_input") { editor.string == outcome ? true : nil }
        try await planningClick("commitment-confirm-finish", window: sheet)
        try await planningDismissed(window, step: "commitment_completed")
        try await see("commitment-event:3", in: window)
        try await see("commitment-outcome", in: window)
        try await see("commitment-reopen", in: window)
        try await capture(window, name: "commitment-completed")
        try await planningClick("commitment-list", window: window)
        try await see("commitment-completed", in: window)
        try await see(row, in: window)
        return ["commitments": "source+rescheduled+completed"]
    }
}
#endif
