import SwiftUI

/// The system segmented picker uses the Mac's accent even when Trace has its own tint.
struct TraceSegments<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let values: [Value]
    let title: (Value) -> String
    @Environment(\.traceControlTint) private var tint
    @Environment(\.isEnabled) private var enabled
    @Environment(\.layoutDirection) private var direction
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Value?

    init(_ label: String, selection: Binding<Value>, values: [Value], title: @escaping (Value) -> String) {
        self.label = label
        _selection = selection
        self.values = values
        self.title = title
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(values, id: \.self) { value in
                let selected = selection == value
                Button {
                    if !selected { selection = value }
                } label: {
                    Text(title(value))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .foregroundStyle(selected ? .white : Color.primary)
                        .background(selected ? tint : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($focused, equals: value)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            if contrast == .increased {
                RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary).allowsHitTesting(false)
            }
        }
        .opacity(enabled ? 1 : 0.55)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .onKeyPress(.leftArrow) { move(direction == .leftToRight ? -1 : 1) }
        .onKeyPress(.rightArrow) { move(direction == .leftToRight ? 1 : -1) }
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard enabled, let index = values.firstIndex(of: focused ?? selection),
              values.indices.contains(index + step) else { return .ignored }
        let next = values[index + step]
        focused = next
        selection = next
        return .handled
    }
}
