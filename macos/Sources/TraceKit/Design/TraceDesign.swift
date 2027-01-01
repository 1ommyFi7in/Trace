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
    static let badge: CGFloat = 9
    static let control: CGFloat = 12
    static let row: CGFloat = 14
    static let navigation: CGFloat = 16
    static let editor: CGFloat = 16
    static let panel: CGFloat = 20
}

struct TraceControlStyle: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.traceControlTint) private var tint
    let primary: Bool
    var menu = false
    var indicator = true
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
            if menu {
                content.menuStyle(.button).buttonStyle(TraceGlassMenuStyle(indicator: indicator))
            } else if primary { content.buttonStyle(.glassProminent).tint(tint) }
            else { content.buttonStyle(.glass).tint(nil as Color?) }
        } else {
            standard(content)
        }
        #else
        standard(content)
        #endif
    }

    @ViewBuilder private func standard(_ content: Content) -> some View {
        if primary { content.buttonStyle(.borderedProminent).tint(tint) }
        else { content.buttonStyle(.bordered) }
    }
}

#if compiler(>=6.2)
/// Native Menu draws a flat AppKit bezel even when given .glass. Style the button
/// label so its padded area remains part of the keyboard- and pointer-operated menu.
@available(macOS 26, *)
private struct TraceGlassMenuStyle: ButtonStyle {
    @Environment(\.controlSize) private var size
    @Environment(\.isEnabled) private var enabled
    let indicator: Bool

    private var metrics: (height: CGFloat, inset: CGFloat, radius: CGFloat) {
        switch size {
        case .mini: (14, 8, 3)
        case .small: (20, 10, 5)
        case .large: (28, 16, 8)
        case .extraLarge: (36, 18, 12)
        default: (25, 14, 6)
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: metrics.radius)
        HStack(spacing: TraceSpacing.inline) {
            configuration.label.fixedSize()
            if indicator {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, indicator ? metrics.inset : TraceSpacing.inline)
        .frame(minHeight: metrics.height)
        .fixedSize()
        .contentShape(shape)
        .glassEffect(.regular.interactive(), in: shape)
        .opacity(enabled ? 1 : 0.5)
    }
}
#endif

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
            .buttonBorderShape(.roundedRectangle(radius: TraceRadius.control))
    }

    func traceMenuAction(indicator: Bool = true) -> some View {
        modifier(TraceControlStyle(primary: false, menu: true, indicator: indicator))
            .buttonBorderShape(.roundedRectangle(radius: TraceRadius.control))
            .menuIndicator(indicator ? .automatic : .hidden)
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
    @Environment(\.traceControlInk) private var ink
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
                    .strokeBorder(focused ? ink : Color(nsColor: .separatorColor),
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
    var pageLayoutWidth: CGFloat = .infinity
    @ViewBuilder let records: () -> Records
    @ViewBuilder let detail: () -> Detail
    @FocusState private var backFocused: Bool
    @State private var preferredListWidth: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let pageLayout = size.width >= pageLayoutWidth
            let wide = size.width >= 720 && !pageLayout
            let showDetail = detailPresented && hasDetail
            let inset = pageLayout ? TraceSpacing.page : TraceSpacing.related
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
                        .traceSurface(if: !pageLayout)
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
                    .traceSurface(if: !pageLayout)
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
                .traceAction()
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

extension View {
    @ViewBuilder func traceSurface(if visible: Bool) -> some View {
        if visible { traceSurface() } else { self }
    }
}

private struct TraceRecordDivider: View {
    @Environment(\.traceControlInk) private var ink
    let width: CGFloat
    let bounds: ClosedRange<CGFloat>
    let adjust: (CGFloat) -> Void

    @State private var dragOrigin: CGFloat?
    @FocusState private var focused: Bool

    var body: some View {
        Rectangle()
            .fill(focused ? ink : Color(nsColor: .separatorColor))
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
    static let accent = adaptive(0x174eae, 0x94bbff)
    static let primary = adaptive(0x225bc3, 0x285fac)
    static let ocean = adaptive(0x17604a, 0x9be2bf)
    static let danger = adaptive(0x9d2943, 0xffadc1)
    static let warning = adaptive(0x78440d, 0xf5ca8c)
    static let paper = adaptive(0xffffff, 0x292929)
    static let canvas = adaptive(0xf7f8fa, 0x191919)
    static let contrastingCanvas = adaptive(0xeeeeee, 0x191919)
    static let line = adaptive(0xd6d6d6, 0x454545)
    static let soft = adaptive(0xecedf1, 0x232323)
    static let muted = adaptive(0x535353, 0xb8b8b8)
    static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 0xff) / 255,
                           blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
        })
    }

    static func tint(for section: WorkspaceSection) -> Color {
        switch section {
        case .overview: accent
        case .inbox: .blue
        case .focus: .orange
        case .planner: accent
        case .calendar: .red
        case .people: .purple
        case .projects: ocean
        case .meetings: .pink
        case .quarter: .cyan
        case .growth: ocean
        case .personal: .purple
        case .transfer: ocean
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
                        in: RoundedRectangle(cornerRadius: size / 3, style: .continuous))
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
                Text(title).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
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
        background { TraceSectionBackground() }
    }
}

private struct TraceSectionBackground: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        contrast == .increased ? TraceTheme.contrastingCanvas : TraceTheme.canvas
    }
}

private struct TraceSurface: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: TraceRadius.panel, style: .continuous)
        return content
            .background(TraceTheme.paper, in: shape)
            .overlay {
                shape.strokeBorder(contrast == .increased ? Color.primary : TraceTheme.line,
                                   lineWidth: contrast == .increased ? 2 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct TraceControlAccentKey: EnvironmentKey {
    static let defaultValue = TraceControlAccent.blue
}

extension EnvironmentValues {
    var traceControlAccent: TraceControlAccent {
        get { self[TraceControlAccentKey.self] }
        set { self[TraceControlAccentKey.self] = newValue }
    }
    var traceControlTint: Color { traceControlAccent.tint }
    var traceControlInk: Color { traceControlAccent.ink }
}

public extension View {
    @MainActor func traceControlColors(for model: WorkspaceModel) -> some View {
        environment(\.traceControlAccent, model.controlAccent)
            .tint(model.controlTint)
    }
}

private struct TraceSelection: ViewModifier {
    @Environment(\.traceControlTint) private var tint
    @Environment(\.colorSchemeContrast) private var contrast
    let selected: Bool
    let hovered: Bool

    func body(content: Content) -> some View {
        content.background {
            let shape = RoundedRectangle(cornerRadius: TraceRadius.row, style: .continuous)
            if selected {
                shape.fill(tint.opacity(contrast == .increased ? 0.28 : 0.17))
                shape.strokeBorder(tint.opacity(contrast == .increased ? 0.85 : 0.25))
            } else if hovered {
                shape.fill(Color.primary.opacity(contrast == .increased ? 0.12 : 0.06))
            }
        }
    }
}
