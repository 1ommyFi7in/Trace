import SwiftUI

struct TraceSkeleton: View {
    let label: String
    var rows = 4
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var dimmed = false

    var body: some View {
        VStack(spacing: TraceSpacing.panel) {
            ForEach(0..<rows, id: \.self) { index in
                HStack(spacing: TraceSpacing.related) {
                    Circle().frame(width: 32, height: 32)
                    GeometryReader { area in
                        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                            Capsule().frame(width: area.size.width * (index.isMultiple(of: 2) ? 0.62 : 0.46), height: 12)
                            Capsule().frame(width: area.size.width * (index.isMultiple(of: 2) ? 0.32 : 0.4), height: 9)
                        }
                    }
                    .frame(height: 29)
                }
            }
        }
        .foregroundStyle(TraceTheme.muted.opacity(contrast == .increased ? 0.32 : 0.19))
        .opacity(dimmed && !reduceMotion ? 0.65 : 1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 1.15).repeatForever(autoreverses: true), value: dimmed)
        .onAppear { dimmed = !reduceMotion }
        .onChange(of: reduceMotion) { _, reduced in dimmed = !reduced }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .allowsHitTesting(false)
    }
}
