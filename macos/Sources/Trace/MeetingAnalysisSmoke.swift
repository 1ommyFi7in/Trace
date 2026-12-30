#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func meetingAnalysis(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        try await adaptiveAppearance(.light, model: model, window: window)
        try route(.transfer)
        try await see("Импорт саммари…", in: window)
        try await planningClick("Импорт саммари…", window: window)
        let sheet = try await planningSheet(window, first: "import-project")
        let editor = try await wait("analysis_editor") { findTextEditor(sheet.contentView, text: "") }
        let text = """
        Проект: Атлас
        Тема: Фильтры
        Алёна Соколова: Я подготовлю макет до 2031-02-20.
        Решили: Сохранить фильтры.
        """
        guard sheet.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("analysis_focus") }
        editor.insertText(text, replacementRange: NSRange(location: 0, length: 0))
        _ = try await wait("analysis_text") { editor.string == text ? true : nil }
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
}
#endif
