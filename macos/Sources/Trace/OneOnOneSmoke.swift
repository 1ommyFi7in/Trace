#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func oneOnOne(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        try await adaptiveAppearance(.light, model: model, window: window)
        try await see("overview-brief", in: window)
        try await planningClick("overview-brief", window: window)
        let scheduled = try await planningSheet(window, first: "scheduled-brief-save")
        let agenda = try await wait("scheduled_agenda") {
            sourceEditor(scheduled.contentView, containing: "Согласовать формат демо")
        }
        guard agenda.string.contains("Показ стенда"), !agenda.string.contains("Сверить цвета") else {
            throw ReleaseSmokeModel.Failure.check("scheduled_agenda_scope")
        }
        try await planningClick("scheduled-brief-save", window: scheduled)
        try await planningDismissed(window, step: "scheduled_saved")

        try route(.people)
        let person = "Автор макета"
        try await see("directory-row:" + person, in: window)
        try await planningClick("directory-row:" + person, window: window)
        try await see("directory-person-prepare", in: window)
        try await planningClick("directory-person-prepare", window: window)
        for id in 3...7 {
            let suffix = String(format: "%012d", id)
            try await see("brief-source:28000000-0000-4000-8000-" + suffix, in: window)
        }
        try await see("brief-start", in: window)
        try await capture(window, name: "brief-review")
        try await planningClick("brief-start", window: window)
        let sheet = try await planningSheet(window, first: "meeting-person-name:" + person)
        let editor = try await wait("manual_agenda") { sourceEditor(sheet.contentView, containing: "Сверить цвета") }
        guard editor.string.contains("Таблица обновлена"), editor.string.contains("Когда готово демо"),
              !editor.string.contains("ИСКЛЮЧИТЬ"), !editor.string.contains("Показ стенда"),
              sheet.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("brief_content") }
        let addition = "\n\nУточнили требования к макету."
        editor.insertText(addition, replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        _ = try await wait("edited_agenda") { editor.string.hasSuffix(addition) ? true : nil }
        try await see("meeting-save", in: sheet)
        try await planningClick("meeting-save", window: sheet)
        try await planningDismissed(window, step: "meeting_saved")
        try await see("meeting-prepare", in: window)
        try await planningClick("meeting-prepare", window: window)
        try await see("brief-start", in: window)
        try await capture(window, name: "brief-updated")
        return ["oneOnOne": "scheduled+manual+edited+history"]
    }
}
#endif
