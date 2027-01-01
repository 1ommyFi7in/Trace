#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func growth(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        let id = UUID(uuidString: "37000000-0000-4000-8000-000000000004")!
        let marker = "growth-locked-" + id.uuidString
        let sheet = try await openSharedSearch(window)
        try await replaceSharedQuery("зенит", sheet: sheet)
        try await see(marker, in: sheet)
        try await see("shared-search-selected:" + id.uuidString, in: sheet)
        guard ReleaseSmokeModel.lockedGrowthResult(model, id: id),
              ReleaseSmokeModel.growthLocked(model),
              nativeLabel("shared-search-preview:growth:" + id.uuidString, window: sheet) == nil else {
            throw ReleaseSmokeModel.Failure.check("growth_result_exposed")
        }
        try await capture(sheet, name: "growth-search")
        try key("\r", code: 36, window: sheet)
        try await planningDismissed(window, step: "growth_search_closed")
        try await see("growth-denied", in: window)
        guard model.smokeGrowthDenied, ReleaseSmokeModel.growthLocked(model),
              window.attachedSheet == nil, nativeLabel("growth-row-" + id.uuidString, window: window) == nil else {
            throw ReleaseSmokeModel.Failure.check("growth_denial")
        }
        try await capture(window, name: "growth-denied")

        model.smokeApproveGrowth = true
        model.smokeHoldGrowthLoading = true
        defer { model.smokeHoldGrowthLoading = false }
        try await planningClick("growth-unlock", window: window)
        try await see("growth-loading", in: window)
        try await capture(window, name: "growth-loading")
        model.smokeHoldGrowthLoading = false
        let editorSheet = try await planningSheet(window, first: "growth-template")
        guard model.smokeGrowthAuthenticated, model.smokeGrowthEditorID == id else {
            throw ReleaseSmokeModel.Failure.check("growth_wrong_request")
        }
        let materials = try await editGrowthMaterials(editorSheet)
        try await planningClick("growth-save", window: editorSheet)
        try await planningDismissed(window, step: "growth_editor_closed")
        guard ReleaseSmokeModel.growthSaved(model, id: id, materials: materials) else {
            throw ReleaseSmokeModel.Failure.check("growth_saved")
        }
        let wide = NSSize(width: 1440, height: 900)
        for (name, size) in [("wide", wide), ("narrow", NSSize(width: 680, height: 480))] {
            window.setContentSize(size)
            _ = try await wait("growth_size_" + name) {
                window.contentView?.bounds.size == size ? true : nil
            }
            try await see("growth-new", in: window)
            try await see("growth-row-" + id.uuidString, in: window)
            try await see("growth-row-37000000-0000-4000-8000-000000000005", in: window)
            try await capture(window, name: "growth-" + name)
        }
        window.setContentSize(wide)
        _ = try await wait("growth_create_size") {
            window.contentView?.bounds.size == wide ? true : nil
        }
        let created = try await createGrowth(model: model, window: window)
        try await checkGrowthSession(model: model, window: window, id: id, materials: materials)
        return ["denied": "locked", "opened": id.uuidString, "saved": "3", "windows": "wide+narrow",
                "created": created.uuidString.lowercased()]
    }

    private func editGrowthMaterials(_ sheet: NSWindow) async throws -> String {
        let original = "Эффект зенит"
        _ = try await wait("growth_materials") { findTextEditor(sheet.contentView, text: original) }
        try await planningClick("growth-template", window: sheet)
        let editor = try await wait("growth_template_inserted") {
            guard let editor = growthMaterialsEditor(sheet.contentView), editor.window === sheet,
                  !editor.visibleRect.isEmpty, editor.string.hasPrefix(original),
                  editor.string.contains("## Переход на следующий уровень") else { return nil as NSTextView? }
            return editor
        }
        try await capture(sheet, name: "growth-editor")
        let text = editor.string + "\n\nПовторная проверка"
        try await typeGrowthMaterials(text, editor: editor, sheet: sheet)
        return text
    }

    private func createGrowth(model: WorkspaceModel, window: NSWindow) async throws -> UUID {
        try await planningClick("growth-new", window: window)
        let sheet = try await planningSheet(window, first: "growth-template")
        guard let id = model.smokeGrowthEditorID else {
            throw ReleaseSmokeModel.Failure.check("growth_new_id")
        }
        let editor = try await wait("growth_new_materials") { growthMaterialsEditor(sheet.contentView) }
        let text = "Сократили время сборки на 20%."
        try await typeGrowthMaterials(text, editor: editor, sheet: sheet)
        try await searchTools("Грейд 1", marker: "growth-grade-from", in: sheet)
        try await see("growth-invalid-grades", in: sheet)
        try await planningClick("growth-save", window: sheet)
        try await planningClick("growth-grade-to", window: sheet)
        guard window.attachedSheet === sheet, model.smokeGrowthEditorID == id,
              nativeLabel("growth-invalid-grades", window: sheet) != nil else {
            throw ReleaseSmokeModel.Failure.check("growth_saved_without_grade")
        }
        try await searchTools("Грейд 2", marker: "growth-grade-to", in: sheet)
        _ = try await wait("growth_grades_valid") {
            nativeLabel("growth-invalid-grades", window: sheet) == nil ? true : nil
        }
        try await capture(sheet, name: "growth-created")
        try await planningClick("growth-save", window: sheet)
        try await planningDismissed(window, step: "growth_new_saved")
        try await see("growth-row-" + id.uuidString, in: window)
        return id
    }

    private func checkGrowthSession(model: WorkspaceModel, window: NSWindow, id: UUID,
                                    materials: String) async throws {
        model.section = .overview
        model.smokeApproveGrowth = false
        model.smokeAdvanceGrowthTime(seconds: 500)
        try await see("overview-create", in: window)
        let search = try await openSharedSearch(window)
        try await replaceSharedQuery("зенит", sheet: search)
        try await see("growth-locked-" + id.uuidString, in: search)
        guard ReleaseSmokeModel.lockedGrowthResult(model, id: id) else {
            throw ReleaseSmokeModel.Failure.check("growth_session_result_exposed")
        }
        try key("\r", code: 36, window: search)
        _ = try await wait("growth_session_search_closed") {
            window.attachedSheet !== search ? true : nil
        }
        let sheet = try await planningSheet(window, first: "growth-template")
        guard model.smokeGrowthAuthenticated, model.smokeGrowthEditorID == id else {
            throw ReleaseSmokeModel.Failure.check("growth_session_reuse")
        }
        let editor = try await wait("growth_session_materials") {
            findTextEditor(sheet.contentView, text: materials)
        }
        let draft = materials + "\n\nНесохранённый ввод"
        try await typeGrowthMaterials(draft, editor: editor, sheet: sheet)
        model.smokeAdvanceGrowthTime(seconds: 101)
        try await see("growth-unlock", in: sheet)
        _ = try await wait("growth_session_hidden") {
            growthMaterialsEditor(sheet.contentView) == nil ? true : nil
        }
        guard !model.smokeGrowthAuthenticated, model.smokeGrowthEditorID == id,
              growthMaterialsEditor(sheet.contentView) == nil else {
            throw ReleaseSmokeModel.Failure.check("growth_session_expired")
        }
        model.smokeApproveGrowth = true
        try await planningClick("growth-unlock", window: sheet)
        let restored = try await wait("growth_session_draft") {
            guard model.smokeGrowthAuthenticated, model.smokeGrowthEditorID == id,
                  let editor = growthMaterialsEditor(sheet.contentView) else { return nil as NSTextView? }
            return editor.string == draft ? editor : nil
        }
        try await typeGrowthMaterials(materials, editor: restored, sheet: sheet)
        guard sheet.makeFirstResponder(nil) else {
            throw ReleaseSmokeModel.Failure.check("growth_session_end_editing")
        }
        try key("\u{1b}", code: 53, window: sheet)
        try await planningDismissed(window, step: "growth_session_editor_closed")
        guard ReleaseSmokeModel.growthSaved(model, id: id, materials: materials) else {
            throw ReleaseSmokeModel.Failure.check("growth_session_changed_saved_item")
        }
    }

    private func growthMaterialsEditor(_ view: NSView?) -> NSTextView? {
        guard let view else { return nil }
        if let editor = view as? NSTextView, editor.accessibilityIdentifier() == "growth-materials",
           editor.isEditable {
            return editor
        }
        return view.subviews.lazy.compactMap { growthMaterialsEditor($0) }.first
    }

    private func typeGrowthMaterials(_ text: String, editor: NSTextView, sheet: NSWindow) async throws {
        guard sheet.makeFirstResponder(editor) else {
            throw ReleaseSmokeModel.Failure.check("growth_materials_focus")
        }
        if !editor.string.isEmpty { try await selectAllText(in: sheet) }
        try key(text, code: 0, window: sheet)
        _ = try await wait("growth_typed") { editor.string == text ? true : nil }
    }
}
#endif
