#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func projectHealth(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        func id(_ n: Int) -> String { String(format: "30000000-0000-4000-8000-%012d", n) }
        try await adaptiveAppearance(.light, model: model, window: window)
        _ = try await wait("health_overview_loaded") {
            nativeLabel("overview-recent:Повторная приёмка", window: window)
        }
        try await see("overview-portfolio", in: window)
        try await planningClick("overview-portfolio", window: window)
        let sheet = try await planningSheet(window, first: "portfolio-health")
        try await planningClick("portfolio-health", window: sheet)
        try await see("health-project:" + id(2), in: sheet)
        try await planningClick("health-project:" + id(2), window: sheet)
        let markers = [("overdue", 6), ("blocker", 4), ("postponed", 6), ("load", 6),
                       ("dependency", 6), ("stale", 7), ("decision", 5)].map { kind, source in
            "health-" + kind + ":" + id(source)
        }
        let marker = markers[1]
        try await see(marker, in: sheet)
        try await capture(sheet, name: "project-health")
        for label in markers + markers.dropFirst().reversed() {
            _ = try await wait("health_signal:" + label) {
                guard let row = nativeLabel(label, window: sheet), !row.bounds.isEmpty else { return nil as Bool? }
                let center = NSPoint(x: row.bounds.midX, y: row.bounds.midY)
                if row.visibleRect.contains(center) { return true }
                row.scrollToVisible(row.bounds)
                return nil
            }
        }
        guard nativeLabel("health-blocker:" + id(12), window: sheet) == nil else {
            throw ReleaseSmokeModel.Failure.check("health_visibility")
        }
        try await planningClick(marker, window: sheet)
        try await planningDismissed(window, step: "health_detail")
        _ = try await wait("health_source") {
            model.section == .inbox && ReleaseSmokeModel.layoutSelection(model) == "Блокер: стенд недоступен"
                ? true : nil
        }
        try await capture(window, name: "health-source")
        return ["health": "projects+risks+source"]
    }
}
#endif
