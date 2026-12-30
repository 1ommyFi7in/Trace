#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func appleCalendar(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        try await adaptiveAppearance(.light, model: model, window: window)
        try route(.calendar)
        try await see("apple-calendar", in: window)
        try await planningClick("apple-calendar", window: window)
        let sheet = try await planningSheet(window, first: "apple-connect")
        func click(_ key: String) async throws {
            try await see("apple-" + key, in: sheet)
            try await planningClick("apple-" + key, window: sheet)
        }
        let fixture = SyntheticAppleCalendar.shared
        try await click("connect")
        try await see("apple-denied", in: sheet)
        try await click("connect")
        try await click("source:test")
        try await click("preview:in-demo")
        await fixture.move()
        try await click("apply")
        try await see("apple-error", in: sheet)
        try await click("refresh")
        try await click("preview:in-demo")
        try await capture(sheet, name: "apple-preview")
        try await click("apply")
        try await see("apple-saved:in-demo", in: sheet)
        try await see("apple-incoming", in: sheet)
        guard nativeLabel("apple-preview:in-demo", window: sheet) == nil else {
            throw ReleaseSmokeModel.Failure.check("duplicate_apple_import")
        }

        await fixture.move()
        try await click("refresh")
        try await click("preview:in-demo")
        try await click("apply")
        try await see("apple-saved:in-demo", in: sheet)
        try await click("outgoing")
        let outgoing = "out-32000000-0000-4000-8000-000000000002"
        try await see("apple-preview:" + outgoing, in: sheet)
        try await capture(sheet, name: "apple-calendar")
        try await click("preview:" + outgoing)
        try await click("back")
        guard await fixture.writes == 0 else { throw ReleaseSmokeModel.Failure.check("apple_cancelled") }
        try await click("preview:" + outgoing)
        try await click("apply")
        try await see("apple-saved:" + outgoing, in: sheet)
        try await see("apple-outgoing", in: sheet)
        guard await fixture.writes == 1, nativeLabel("apple-preview:" + outgoing, window: sheet) == nil else {
            throw ReleaseSmokeModel.Failure.check("duplicate_apple_export")
        }
        try await click("close")
        try await planningDismissed(window, step: "apple_finished")
        return ["calendar": "denied+changed+import+update+export"]
    }
}
#endif
