import AppKit
import SwiftUI

public enum TraceControlSurface: String {
    case glass
    case standard

    public static var nativeAvailable: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return true }
        #endif
        return false
    }

    public static func choose(nativeAvailable: Bool, reduceTransparency: Bool, increasedContrast: Bool) -> Self {
        nativeAvailable && !reduceTransparency && !increasedContrast ? .glass : .standard
    }
}

enum TraceSpacing {
    static let iconRail: CGFloat = 22
    static let inline: CGFloat = 8
    static let related: CGFloat = 12
    static let panel: CGFloat = 16
    static let compact: CGFloat = 16
    static let section: CGFloat = 20
    static let page: CGFloat = 24
    static let readingWidth: CGFloat = 840
}

enum TraceRadius {
    static let panel: CGFloat = 18
    static let editor: CGFloat = 14
    static let row: CGFloat = 10
}

struct TraceControlStyle: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let primary: Bool
    #if TRACE_RELEASE_SMOKE
    @Environment(\.traceSmokeAccessibility) private var smokeAccess
    #endif

    @ViewBuilder func body(content: Content) -> some View {
        #if TRACE_RELEASE_SMOKE
        let accessibilityOverride = smokeAccess
        #else
        let accessibilityOverride = false
        #endif
        let surface = TraceControlSurface.choose(nativeAvailable: TraceControlSurface.nativeAvailable,
                                                 reduceTransparency: reduceTransparency || accessibilityOverride,
                                                 increasedContrast: contrast == .increased || accessibilityOverride)
        #if compiler(>=6.2)
        if #available(macOS 26, *), surface == .glass {
            if primary { content.buttonStyle(.glassProminent) }
            else { content.buttonStyle(.glass) }
        } else {
            standard(content)
        }
        #else
        standard(content)
        #endif
    }

    @ViewBuilder private func standard(_ content: Content) -> some View {
        if primary { content.buttonStyle(.borderedProminent) }
        else { content.buttonStyle(.bordered) }
    }
}

struct TraceDesignMonitor: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var transparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if TRACE_RELEASE_SMOKE
    @Environment(\.traceSmokeAccessibility) private var smokeAccess
    #endif

    func body(content: Content) -> some View {
        #if TRACE_RELEASE_SMOKE
        let surface = TraceControlSurface.choose(nativeAvailable: TraceControlSurface.nativeAvailable,
                                                 reduceTransparency: transparency || smokeAccess,
                                                 increasedContrast: contrast == .increased || smokeAccess)
        content.smokeRenderedLabel("design:\(surface.rawValue):\(contrast == .increased || smokeAccess):\(reduceMotion || smokeAccess)")
        #else
        content
        #endif
    }
}

extension View {
    func traceAction(primary: Bool = false) -> some View {
        modifier(TraceControlStyle(primary: primary))
            .buttonBorderShape(.capsule)
            .tint(primary ? TraceTheme.accent : nil)
    }

    func tracePage(padding: CGFloat = TraceSpacing.page) -> some View {
        frame(maxWidth: TraceSpacing.readingWidth, alignment: .leading)
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    func traceForm() -> some View {
        formStyle(.grouped)
            .scrollContentBackground(.hidden)
    }

    func traceRecordList() -> some View {
        listStyle(.inset)
            .scrollContentBackground(.hidden)
    }

    func traceRecordRow() -> some View {
        padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    func traceEditor(focused: Bool = false) -> some View {
        modifier(TraceEditor(focused: focused))
    }
}

private struct TraceEditor: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    let focused: Bool
    #if TRACE_RELEASE_SMOKE
    @Environment(\.traceSmokeAccessibility) private var smokeAccess
    #endif

    func body(content: Content) -> some View {
        #if TRACE_RELEASE_SMOKE
        let increasedContrast = contrast == .increased || smokeAccess
        #else
        let increasedContrast = contrast == .increased
        #endif
        let shape = RoundedRectangle(cornerRadius: TraceRadius.editor, style: .continuous)
        return content
            .scrollContentBackground(.hidden)
            .padding(TraceSpacing.inline)
            .background(Color(nsColor: .textBackgroundColor), in: shape)
            .overlay {
                shape
                    .strokeBorder(focused ? Color.accentColor : Color(nsColor: .separatorColor),
                                  lineWidth: focused || increasedContrast ? 2 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

struct TraceNotice: View {
    let message: String
    var symbol = "exclamationmark.circle"

    var body: some View {
        Label {
            Text(message).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(.orange)
        }
        .accessibilityElement(children: .combine)
    }
}

struct TraceChoiceRow<Actions: View>: View {
    let spacing: CGFloat
    @ViewBuilder let actions: () -> Actions

    init(spacing: CGFloat = TraceSpacing.inline, @ViewBuilder actions: @escaping () -> Actions) {
        self.spacing = spacing
        self.actions = actions
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing, content: actions)
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: spacing, content: actions)
        }
    }
}

#if TRACE_RELEASE_SMOKE
private struct TraceSmokeAccessibilityKey: EnvironmentKey {
    static let defaultValue = false
}

public extension EnvironmentValues {
    var traceSmokeAccessibility: Bool {
        get { self[TraceSmokeAccessibilityKey.self] }
        set { self[TraceSmokeAccessibilityKey.self] = newValue }
    }
}
#endif

struct TraceRecordSplit<Records: View, Detail: View>: View {
    @Binding var detailPresented: Bool
    let hasDetail: Bool
    let accessibilityPrefix: String
    var onBack: () -> Void = {}
    var find: (() -> Void)? = nil
    var onCompactOpen: (() -> Void)? = nil
    var onWidthClassChange: ((Bool) -> Void)? = nil
    @ViewBuilder let records: () -> Records
    @ViewBuilder let detail: () -> Detail
    @FocusState private var backFocused: Bool
    @State private var preferredListWidth: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let wide = size.width >= 720
            let showDetail = detailPresented && hasDetail
            let inset = TraceSpacing.related
            let availableWidth = max(0, size.width - 2 * inset)
            let minimumDetailWidth: CGFloat = 410
            let listWidths = 230...max(230, min(availableWidth - minimumDetailWidth - inset, availableWidth * 0.44))
            let listWidth = min(max(preferredListWidth ?? min(size.width * 0.34, 315),
                                    listWidths.lowerBound), listWidths.upperBound)
            HStack(spacing: 0) {
                if wide || !showDetail {
                    records()
                        .frame(width: wide ? listWidth : availableWidth)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .traceSurface()
                }
                if wide {
                    TraceRecordDivider(width: listWidth, bounds: listWidths) { preferredListWidth = $0 }
                }
                if wide || showDetail {
                    VStack(spacing: 0) {
                        if !wide {
                            compactHeader
                            Divider()
                        }
                        detail()
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                    .traceSurface()
                    .onAppear {
                        if !wide {
                            if let onCompactOpen { onCompactOpen() }
                            else { backFocused = true }
                        }
                    }
                    .onKeyPress(.escape) {
                        guard !wide else { return .ignored }
                        goBack()
                        return .handled
                    }
                }
            }
            .padding(inset)
            .frame(width: size.width, height: size.height)
            .onChange(of: wide, initial: true) { _, wide in onWidthClassChange?(wide) }
        }
    }

    private var compactHeader: some View {
        HStack {
            Button("К списку", systemImage: "chevron.left", action: goBack)
                .focusable()
                .focused($backFocused)
                .help("Вернуться к списку (Esc)")
                .accessibilityIdentifier(accessibilityPrefix + "-back")
                .smokeRenderedLabel(accessibilityPrefix + "-back")
            Spacer()
            if let find {
                Button("Поиск по списку", systemImage: "magnifyingglass", action: find)
                    .labelStyle(.iconOnly)
                    .keyboardShortcut("f", modifiers: .command)
                    .help("Поиск по списку (⌘F)")
            }
        }
        .padding(TraceSpacing.related)
    }

    private func goBack() {
        detailPresented = false
        onBack()
    }
}

private struct TraceRecordDivider: View {
    let width: CGFloat
    let bounds: ClosedRange<CGFloat>
    let adjust: (CGFloat) -> Void

    @State private var dragOrigin: CGFloat?
    @FocusState private var focused: Bool

    var body: some View {
        Rectangle()
            .fill(focused ? Color.accentColor : Color(nsColor: .separatorColor))
            .frame(width: focused ? 2 : 1)
            .frame(height: 36)
            .frame(width: TraceSpacing.related)
            .frame(maxHeight: .infinity)
            .background(TraceResizeCursor())
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    let origin = dragOrigin ?? width
                    dragOrigin = origin
                    update(origin + value.translation.width)
                }
                .onEnded { _ in dragOrigin = nil })
            .focusable()
            .focused($focused)
            .onKeyPress(.leftArrow) {
                update(width - 20)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                update(width + 20)
                return .handled
            }
            .accessibilityLabel("Ширина списка")
            .accessibilityValue(Text(width, format: .number.precision(.fractionLength(0))))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: update(width + 20)
                case .decrement: update(width - 20)
                @unknown default: break
                }
            }
            .help("Перетащите разделитель или измените ширину стрелками")
    }

    private func update(_ value: CGFloat) {
        adjust(min(max(value, bounds.lowerBound), bounds.upperBound))
    }
}

private struct TraceResizeCursor: NSViewRepresentable {
    final class CursorView: NSView {
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ nsView: CursorView, context: Context) {}
}

enum TraceTheme {
    static let accent = Color.indigo
    static let ocean = Color.teal
    static let paper = Color(nsColor: .controlBackgroundColor)

    static func tint(for section: WorkspaceSection) -> Color {
        switch section {
        case .overview: .indigo
        case .inbox: .blue
        case .focus: .orange
        case .planner: .indigo
        case .calendar: .red
        case .people: .purple
        case .projects: .teal
        case .meetings: .pink
        case .quarter: .cyan
        case .personal: .purple
        case .transfer: .teal
        case .settings: .secondary
        }
    }
}

struct TraceGlyph: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 32
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.48, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(prominence == .increased ? Color.primary : tint)
            .frame(width: size, height: size)
            .background((prominence == .increased ? Color.primary : tint).opacity(0.13),
                        in: RoundedRectangle(cornerRadius: size * 0.25))
            .accessibilityHidden(true)
    }
}

struct TraceSectionHeading: View {
    let title: String
    let subtitle: String?
    let symbol: String
    let tint: Color

    init(_ title: String, subtitle: String? = nil, symbol: String, tint: Color) {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.tint = tint
    }

    var body: some View {
        HStack(alignment: .center, spacing: TraceSpacing.related) {
            TraceGlyph(symbol: symbol, tint: tint, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

extension View {
    func tracePanel(padding: CGFloat = TraceSpacing.panel) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(padding)
            .traceSurface()
    }

    func traceSurface() -> some View {
        modifier(TraceSurface())
    }

    func traceSelection(selected: Bool, hovered: Bool = false) -> some View {
        modifier(TraceSelection(selected: selected, hovered: hovered))
    }

    func traceSectionBackground() -> some View {
        background(TraceCanvas())
    }
}

private struct TraceCanvas: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TraceTheme.paper
            .overlay(Color.black.opacity(scheme == .dark ? 0.20 : 0.035))
    }
}

private struct TraceSurface: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: TraceRadius.panel, style: .continuous)
        return content
            .background(TraceTheme.paper, in: shape)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.7 : 0.12),
                                   lineWidth: contrast == .increased ? 2 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct TraceSelection: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    let selected: Bool
    let hovered: Bool

    func body(content: Content) -> some View {
        content.background {
            let shape = RoundedRectangle(cornerRadius: TraceRadius.row, style: .continuous)
            if selected {
                shape.fill(TraceTheme.accent.opacity(contrast == .increased ? 0.24 : 0.16))
                shape.strokeBorder(TraceTheme.accent.opacity(contrast == .increased ? 0.85 : 0.35))
            } else if hovered {
                shape.fill(Color.primary.opacity(contrast == .increased ? 0.12 : 0.06))
            }
        }
    }
}
