import SwiftUI

#if TRACE_RELEASE_SMOKE
import AppKit

// Some SwiftUI controls expose no in-process accessibility children.
// Attach a non-drawing native view to the displayed label for the smoke build.
public final class SmokeRenderedLabel: NSView {
    public var text = ""

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct SmokeLabelView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> SmokeRenderedLabel { SmokeRenderedLabel() }

    func updateNSView(_ view: SmokeRenderedLabel, context: Context) {
        view.text = text
    }
}
#endif

extension View {
    @ViewBuilder func smokeRenderedLabel(_ text: String?) -> some View {
        if let text { self.smokeRenderedLabel(text) } else { self }
    }

    @ViewBuilder func smokeRenderedLabel(_ text: String) -> some View {
        #if TRACE_RELEASE_SMOKE
        self.background { SmokeLabelView(text: text) }
        #else
        self
        #endif
    }
}
