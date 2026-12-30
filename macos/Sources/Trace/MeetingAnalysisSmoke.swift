#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    private func analysisSheet(model: WorkspaceModel, window: NSWindow, text: String) async throws -> NSWindow {
        try await adaptiveAppearance(.light, model: model, window: window)
        try route(.transfer)
        try await see("Импорт саммари…", in: window)
        try await planningClick("Импорт саммари…", window: window)
        let sheet = try await planningSheet(window, first: "import-project")
        let editor = try await wait("analysis_editor") { findTextEditor(sheet.contentView, text: "") }
        guard sheet.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("analysis_focus") }
        editor.insertText(text, replacementRange: NSRange(location: 0, length: 0))
        _ = try await wait("analysis_text") { editor.string == text ? true : nil }
        return sheet
    }

    func meetingAnalysis(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        let text = """
        Проект: Атлас
        Тема: Фильтры
        Алёна Соколова: Я подготовлю макет до 2031-02-20.
        Решили: Сохранить фильтры.
        """
        let sheet = try await analysisSheet(model: model, window: window, text: text)
        try await planningClick("Предпросмотр", window: sheet)
        for label in ["analysis-project", "analysis-topic", "analysis-decision", "analysis-previous",
                      "analysis-match", "analysis-choice:3"] {
            try await see(label, in: sheet)
        }
        guard nativeLabel("import-confirm", window: sheet) == nil else {
            throw ReleaseSmokeModel.Failure.check("analysis_unresolved")
        }
        try await capture(sheet, name: "analysis-comparison")
        try await pickMenuOption("Пропустить", using: "analysis-choice:3", in: sheet)
        try await see("analysis-recheck", in: sheet)
        try await planningClick("analysis-recheck", window: sheet)
        try await see("import-confirm", in: sheet)
        try await capture(sheet, name: "analysis-confirm")
        try await planningClick("import-cancel", window: sheet)
        try await planningDismissed(window, step: "analysis_cancelled")
        return ["analysis": "transcript+match+review+cancel"]
    }

    func preciseMeetingAnalysis(model: WorkspaceModel, window: NSWindow, files: URL) async throws -> [String: String] {
        let source = try String(contentsOf: files.appendingPathComponent("transcript-33.txt"), encoding: .utf8)
        let sheet = try await analysisSheet(model: model, window: window, text: source)
        try await see("analysis-options", in: sheet)
        try await planningClick("analysis-options", window: sheet)
        try await see("analysis-date-enable", in: sheet)
        try await planningClick("analysis-date-enable", window: sheet)
        try await see("analysis-date", in: sheet)
        try await planningClick("Предпросмотр", window: sheet)
        try await see("import-confirm", in: sheet)
        try await see("analysis-decision", in: sheet)
        try await see("analysis-hints", in: sheet)
        try await planningClick("analysis-hints", window: sheet)
        for line in [3, 4] {
            try await see("analysis-hint:\(line)", in: sheet)
        }
        try await capture(sheet, name: "analysis-review-hints")
        try await planningClick("analysis-edit", window: sheet)
        let editor = try await wait("analysis_preserved_text") { findTextEditor(sheet.contentView, text: source) }
        guard !editor.isFieldEditor, sheet.makeFirstResponder(editor) else {
            throw ReleaseSmokeModel.Failure.check("analysis_edit_source")
        }
        let addition = "\nТема: Подготовка стенда"
        editor.insertText(addition, replacementRange: NSRange(location: source.utf16.count, length: 0))
        _ = try await wait("analysis_edited") { editor.string == source + addition ? true : nil }
        guard nativeLabel("import-confirm", window: sheet) == nil else {
            throw ReleaseSmokeModel.Failure.check("analysis_stale_approval")
        }
        try await planningClick("import-cancel", window: sheet)
        try await planningDismissed(window, step: "analysis_edit_cancelled")
        return ["analysis": "date+hints+edit+cancel"]
    }
}
#endif
