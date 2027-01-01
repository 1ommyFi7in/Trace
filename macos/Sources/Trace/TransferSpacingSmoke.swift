#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func transferSpacing(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        let actions = ["import-summary", "import-obsidian", "backup-export", "csv-export", "backup-inspect"]
        model.section = .transfer
        let sizes = [("wide", NSSize(width: 1440, height: 900)), ("narrow", NSSize(width: 680, height: 800))]
        var result: [String: String] = [:]
        var failures: [String] = []
        for (name, size) in sizes {
            window.setContentSize(size)
            _ = try await wait("transfer_size_" + name) {
                window.contentView?.bounds.size == size ? true : nil
            }
            try await see("transfer-row:csv-export", in: window)
            try await capturePressedCSV(window, name: "transfer-spacing-" + name)
            let sheet = try await planningSheet(window, first: "csv-export-save")
            try await planningClick("csv-export-close", window: sheet)
            try await planningDismissed(window, step: "transfer_csv_closed_" + name)
            for id in actions {
                let marker = "transfer-row:" + id
                try await see(marker, in: window)
                let row = try transferFrame(marker, window: window)
                let title = try transferFrame("transfer-title:" + id, window: window)
                let description = try transferFrame("transfer-description:" + id, window: window)
                let icon = try transferFrame("transfer-icon:" + id, window: window)
                let arrow = try transferFrame("transfer-arrow:" + id, window: window)
                let content = title.union(description).union(icon).union(arrow)
                let left = content.minX - row.minX
                let right = row.maxX - content.maxX
                let top = row.maxY - content.maxY
                let bottom = content.minY - row.minY
                if min(left, right) < 10 || min(top, bottom) < 5 ||
                    abs(left - right) > 1 || abs(top - bottom) > 1 ||
                    title.maxX > icon.minX || description.maxX > icon.minX || icon.maxX > arrow.minX {
                    failures.append("\(name):\(id) [\(left),\(right),\(top),\(bottom)]")
                }
            }
            result[name] = String(actions.count)
        }
        if !failures.isEmpty {
            throw ReleaseSmokeModel.Failure.check("transfer_spacing_" + failures.joined(separator: " "))
        }
        return result
    }

    private func transferFrame(_ marker: String, window: NSWindow) throws -> NSRect {
        guard let label = visibleLabel(marker, window: window),
              label.visibleRect.contains(label.bounds.insetBy(dx: 1, dy: 1)) else {
            throw ReleaseSmokeModel.Failure.check("transfer_spacing_clipped:" + marker)
        }
        return label.convert(label.bounds, to: nil)
    }

    private func capturePressedCSV(_ window: NSWindow, name: String) async throws {
        try await waitForPlanningKey(window, step: "transfer_csv_key")
        let row = try transferFrame("transfer-row:csv-export", window: window)
        let point = NSPoint(x: row.midX, y: row.midY)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw ReleaseSmokeModel.Failure.check("transfer_spacing_mouse_event")
            }
            return event
        }
        let down = try event(.leftMouseDown)
        let up = try event(.leftMouseUp)
        NSApp.postEvent(down, atStart: false)
        defer { NSApp.postEvent(up, atStart: false) }
        try await capture(window, name: name)
    }
}
#endif
