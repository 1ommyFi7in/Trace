#if TRACE_RELEASE_SMOKE
import AppKit
import TraceKit

@MainActor
extension ReleaseSmokeHarness {
    func controlAccent(model: WorkspaceModel, window: NSWindow, directory: URL) async throws -> [String: String] {
        window.setContentSize(NSSize(width: 1440, height: 900))
        try await adaptiveAppearance(.light, model: model, window: window)
        try await see("sidebar-settings", in: window)
        try await planningClick("sidebar-settings", window: window)
        try await see("settings-accent:green", in: window)
        try await planningClick("settings-accent:green", window: window)
        var checks = 0
        for appearance in [TraceAppearance.light, .dark] {
            try await adaptiveAppearance(appearance, model: model, window: window)
            let name = "accent-green-" + appearance.rawValue
            let markers = ["toolbar-quick-entry", "Оформление", "reminders-sound"]
            for marker in markers { try await see(marker, in: window) }
            // AppKit greys out glass in an inactive window. Focus can move
            // while ScreenCaptureKit waits for the next frame.
            for attempt in 0..<3 {
                try await capture(window, name: name)
                if NSApp.isActive, NSApp.keyWindow === window, window.isKeyWindow { break }
                if attempt == 2 { throw ReleaseSmokeModel.Failure.check("accent_window_inactive") }
            }
            guard let image = NSImage(contentsOf: directory.appendingPathComponent(name + ".png"))?
                .cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw ReleaseSmokeModel.Failure.check("accent_capture:" + name)
            }
            let sx = CGFloat(image.width) / window.frame.width
            let sy = CGFloat(image.height) / window.frame.height
            for marker in markers {
                guard let label = visibleLabel(marker, window: window) else {
                    throw ReleaseSmokeModel.Failure.check("accent_label:" + marker)
                }
                let frame = label.convert(label.bounds, to: nil)
                let area = CGRect(x: frame.minX * sx, y: (window.frame.height - frame.maxY) * sy,
                                  width: frame.width * sx, height: frame.height * sy)
                guard let crop = image.cropping(to: area.integral), hasGreenFill(crop) else {
                    throw ReleaseSmokeModel.Failure.check("accent_pixels:\(name):\(marker):\(area)")
                }
                checks += 1
            }
        }
        return ["accent": "green", "checks": String(checks)]
    }

    // Sample the painted controls. The model can be green while AppKit still draws system blue.
    private func hasGreenFill(_ image: CGImage) -> Bool {
        let pixels = NSBitmapImageRep(cgImage: image)
        var green = 0
        for y in 0..<image.height {
            for x in 0..<image.width {
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.greenComponent > color.redComponent + 0.08,
                   color.greenComponent > color.blueComponent + 0.03 {
                    green += 1
                }
            }
        }
        // The selected segment occupies about one third of the picker before subtracting text.
        return green * 10 >= image.width * image.height
    }
}
#endif
