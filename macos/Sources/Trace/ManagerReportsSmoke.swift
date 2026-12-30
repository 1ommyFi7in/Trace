#if TRACE_RELEASE_SMOKE
import AppKit
import PDFKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func managerReports(model: WorkspaceModel, window: NSWindow, files: URL) async throws -> [String: String] {
        ManagerReportSmokeDestination.directory = files
        defer { ManagerReportSmokeDestination.directory = nil }
        try await adaptiveAppearance(.light, model: model, window: window)
        try route(.quarter)
        try await see("manager-reports", in: window)
        try await planningClick("manager-reports", window: window)
        let sheet = try await planningSheet(window, first: "report-generate")
        try await see("report-period:Неделя", in: sheet)
        try await planningClick("report-period:Неделя", window: sheet)
        try await capture(sheet, name: "report-parameters")
        try await planningClick("report-generate", window: sheet)
        let editor = try await wait("manager_report_history") {
            sourceEditor(sheet.contentView, containing: "Макет согласован")
        }
        guard !editor.string.contains("PRIVATE-31"), editor.string.contains("Проверить фильтры"),
              sheet.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("manager_scope") }
        let addition = "\n\nДополнение к отчёту"
        editor.insertText(addition, replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        _ = try await wait("report_edit") { editor.string.hasSuffix(addition) ? true : nil }
        try await capture(sheet, name: "report-editor")
        for format in ["markdown", "pdf", "confluence"] {
            try await see("report-export:" + format, in: sheet)
            try await planningClick("report-export:" + format, window: sheet)
            try await see("report-saved:" + format, in: sheet)
        }
        guard let pdf = PDFDocument(url: files.appendingPathComponent("Report.pdf")),
              let content = pdf.string, content.contains("Дополнение к отчёту"),
              content.contains("Макет согласован"), !content.contains("PRIVATE-31") else {
            throw ReleaseSmokeModel.Failure.check("manager_pdf_contents")
        }
        try await planningClick("report-close", window: sheet)
        try await planningDismissed(window, step: "report_finished")
        return ["reports": "week+edited+markdown+pdf+confluence"]
    }
}
#endif
