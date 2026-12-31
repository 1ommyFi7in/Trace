import SwiftUI

struct WorkspaceSidebarLayout {
    let showsGroups: Bool
    let showsBrand: Bool
    let compactRowHeight: CGFloat
    let showsSearch: Bool
    let showsStorage: Bool

    init(height: CGFloat, rowCount: Int = WorkspaceSection.allCases.count) {
        // Reserve room for the three section captions, the search control and the connection status.
        let groupedHeight = CGFloat(rowCount) * 35 + CGFloat(WorkspaceSection.commonGroups.count) * 38 + 90
        showsGroups = height >= groupedHeight
        showsBrand = height >= groupedHeight + 48
        showsSearch = height >= 450
        showsStorage = height >= 515
        // At the minimum window height the native toolbar leaves about 328 points.
        compactRowHeight = min(28, max(24, floor((height - 80) / CGFloat(rowCount))))
    }
}

struct WorkspaceNavigation: View {
    @Environment(\.traceControlInk) private var controlInk
    let model: WorkspaceModel
    let height: CGFloat
    var rail = false
    var close: (() -> Void)?
    var showSidebar: (() -> Void)?

    @FocusState private var focusedSection: WorkspaceSection?
    @State private var hoveredSection: WorkspaceSection?
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isMenu: Bool { close != nil }

    private var groups: [[WorkspaceSection]] {
        var sections = WorkspaceSection.commonGroups
        sections[sections.count - 1].insert(.personal, at: 0)
        return sections
    }

    var body: some View {
        let layout = WorkspaceSidebarLayout(height: height)
        let inset: CGFloat = rail ? 8 : 12
        VStack(alignment: .leading, spacing: 0) {
            if let close {
                HStack {
                    brand
                    Spacer()
                    Button("Закрыть", action: close)
                        .traceAction()
                        .controlSize(.small)
                        .fixedSize()
                        .accessibilityIdentifier("workspace-menu-close")
                        .smokeRenderedLabel("workspace-menu-close")
                }
                .padding(.bottom, 8)
            } else if rail {
                if height > 440 {
                    Image(systemName: "link")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .accessibilityLabel("Trace")
                        .padding(.bottom, 10)
                }
            } else {
                if layout.showsBrand {
                    brand.padding(.bottom, 12)
                }
                if layout.showsSearch {
                    search.padding(.bottom, 8)
                }
            }
            sectionList(layout)
            if !rail && (isMenu || layout.showsStorage) {
                storageStatus
            }
        }
        .padding(.horizontal, inset)
        .padding(.vertical, isMenu ? 11 : (rail ? 6 : 8))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if isMenu {
                TraceTheme.paper.opacity(reduceTransparency || contrast == .increased ? 1 : 0.94)
                    .ignoresSafeArea()
            } else {
                sidebarSurface
                    .smokeRenderedLabel("workspace-sidebar-surface")
                    .ignoresSafeArea(.container, edges: .vertical)
            }
        }
        .smokeRenderedLabel(isMenu ? "workspace-menu-panel" : "workspace-sidebar")
        .onAppear {
            if isMenu { focusedSection = model.section ?? .overview }
        }
    }

    @ViewBuilder private var sidebarSurface: some View {
        let shape = Rectangle()
        #if compiler(>=6.2)
        if #available(macOS 26, *), !reduceTransparency, contrast != .increased {
            Color.clear.glassEffect(.regular.tint(TraceTheme.paper.opacity(0.32)), in: shape)
        } else {
            shape.fill(TraceTheme.paper)
        }
        #else
        shape.fill(TraceTheme.paper)
        #endif
    }

    private func sectionList(_ layout: WorkspaceSidebarLayout) -> some View {
        let sections = groups
        let grouped = !rail && (layout.showsGroups || isMenu)
        let rowHeight: CGFloat = rail ? min(33, max(23, floor((height - 93) / 12)))
                                    : (isMenu ? 22 : (grouped ? 33 : layout.compactRowHeight))
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(sections.indices, id: \.self) { index in
                        if rail && index > 0 {
                            Divider().padding(.horizontal, 8).padding(.vertical, 7)
                        }
                        if grouped {
                            Text(WorkspaceSection.groupTitles[index].uppercased())
                                .font(.system(size: 10, weight: .semibold))
                                .tracking(0.7)
                                .foregroundStyle(TraceTheme.muted)
                                .frame(height: isMenu ? 15 : 19)
                                .padding(.leading, 9)
                                .padding(.top, index == 0 ? 0 : (isMenu ? 1 : 12))
                                .accessibilityAddTraits(.isHeader)
                        }
                        VStack(spacing: isMenu ? 1 : (grouped ? 3 : 1)) {
                            ForEach(sections[index]) { section in
                                row(section, height: rowHeight)
                                    .id(section)
                            }
                        }
                    }
                }
            }
            .scrollIndicators(.automatic)
            .onChange(of: focusedSection) { _, section in
                if let section { reader.scrollTo(section) }
            }
        }
    }

    private var brand: some View {
        HStack(spacing: 9) {
            Image(systemName: "link")
                .font(.system(size: 16, weight: .bold))
                .frame(width: isMenu ? 29 : 34, height: isMenu ? 29 : 34)
                .background(TraceTheme.paper, in: RoundedRectangle(cornerRadius: TraceRadius.control))
                .accessibilityHidden(true)
            Text("Trace").font(.system(size: isMenu ? 21 : 25, weight: .bold))
                .lineLimit(1).fixedSize()
        }
        .padding(.leading, 6)
        .smokeRenderedLabel(isMenu ? "workspace-menu-brand" : "sidebar-brand")
    }

    private var search: some View {
        let shape = RoundedRectangle(cornerRadius: TraceRadius.navigation, style: .continuous)
        return Button {
            model.presentCommandPalette(shared: model.sharedSearchScope != nil)
        } label: {
            HStack(spacing: 0) {
                Image(systemName: "magnifyingglass")
                    .frame(width: 17)
                    .padding(.trailing, TraceSpacing.inline)
                Text("Поиск по Trace")
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                Text("⌘ K").font(.system(size: 11, weight: .medium)).fixedSize()
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(TraceTheme.muted)
            .padding(.horizontal, TraceSpacing.related)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(TraceTheme.paper, in: shape)
            .overlay {
                shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.65 : 0.10))
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .smokeRenderedLabel("sidebar-search")
        }
        .buttonStyle(.plain)
        .controlSize(.large)
        .disabled(!model.canNavigateWorkspace)
        .help("Поиск по Trace. Быстрый переход — ⌘K, общий поиск — ⇧⌘F")
        .accessibilityLabel("Поиск по Trace")
        .accessibilityIdentifier("sidebar-search")
    }

    private var storageStatus: some View {
        let status: (String, Color)
        switch model.connection {
        case .connected: status = (isMenu ? "Данные хранятся локально" : "Данные на этом Mac", TraceTheme.ocean)
        case .waiting, .checking: status = ("Проверка подключения", TraceTheme.muted)
        case .unavailable: status = ("База недоступна", TraceTheme.danger)
        }
        let offline = model.offline
        let label = offline.conflictCount > 0 ? "Конфликты · \(offline.conflictCount)" :
            offline.pendingCount > 0 ? "К отправке · \(offline.pendingCount)" :
            offline.isPaused ? "Офлайн · на паузе" : model.replica?.title ?? status.0
        return VStack(spacing: 0) {
            if !isMenu { Divider() }
            HStack(spacing: 6) {
                Button {
                    close?()
                    if model.showsLegacyJournal { model.offline.presented = true }
                    else { model.section = .transfer }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: offline.conflictCount > 0 ? "exclamationmark.triangle" :
                              offline.isSyncing ? "arrow.triangle.2.circlepath" : "internaldrive")
                        Text(label)
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                            .layoutPriority(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.replica?.detail ?? "Хранилище и синхронизация")
                .accessibilityLabel("Хранилище и синхронизация. " + label)
                .smokeRenderedLabel("offline-sidebar")
                Spacer(minLength: 0)
                if let showSidebar {
                    Button("Показать боковую панель", systemImage: "sidebar.left", action: showSidebar)
                        .labelStyle(.iconOnly)
                        .traceAction()
                        .controlSize(.small)
                        .help("Показать боковую панель (⌃⌘S)")
                        .accessibilityIdentifier("workspace-menu-sidebar")
                        .smokeRenderedLabel("workspace-menu-sidebar")
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(status.1)
            .padding(.horizontal, isMenu ? 0 : 6)
            .frame(height: isMenu ? 28 : 36)
        }
        .smokeRenderedLabel(isMenu ? "workspace-menu-storage" : "sidebar-storage")
    }

    private func row(_ section: WorkspaceSection, height: CGFloat) -> some View {
        let selected = (model.section ?? .overview) == section
        let opensPersonal = section == .personal && !model.personalOpen
        let solid = selected && !isMenu
        let shape = RoundedRectangle(cornerRadius: isMenu ? TraceRadius.control : TraceRadius.navigation,
                                     style: .continuous)
        let marker = (isMenu ? "workspace-menu-" : "sidebar-") + section.rawValue
        let foreground = solid ? Color.white : (selected ? controlInk : Color.primary)
        let count = section == .inbox ? model.overview.inboxCount : nil
        let fill: Color
        if solid {
            fill = rail ? model.controlTint.opacity(0.15) : model.controlTint
        } else if selected {
            fill = controlInk.opacity(0.16)
        } else if hoveredSection == section {
            fill = Color.primary.opacity(contrast == .increased ? 0.12 : 0.07)
        } else {
            fill = isMenu || contrast == .increased ? TraceTheme.paper : .clear
        }
        return Button {
            select(section)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: section.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 17)
                    .foregroundStyle(selected && rail ? controlInk : (selected ? foreground : TraceTheme.muted))
                    .accessibilityHidden(true)
                if !rail {
                    Text(section.sidebarTitle)
                        .font(.system(size: isMenu ? 12 : 13, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                        .layoutPriority(1)
                        .smokeRenderedLabel(isMenu ? nil : "sidebar-text:" + section.rawValue)
                    Spacer(minLength: 0)
                    if let count {
                        Text(count, format: .number)
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(selected ? foreground : TraceTheme.muted)
                            .smokeRenderedLabel(marker + "-count")
                    }
                }
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, rail ? 0 : 8)
            .frame(maxWidth: .infinity, alignment: rail ? .center : .leading)
            .frame(height: height)
            .overlay {
                if focusedSection == section {
                    shape.strokeBorder(solid && !rail ? Color.white : controlInk, lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(NavigationRowStyle(shape: shape, fill: fill, selected: selected))
        .transaction {
            $0.animation = nil
            $0.disablesAnimations = true
        }
        .disabled(!model.canNavigateWorkspace)
        .onHover { inside in
            if inside { hoveredSection = section }
            else if hoveredSection == section { hoveredSection = nil }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focusedSection, equals: section)
        .onKeyPress(.upArrow) { moveFocus(from: section, offset: -1) }
        .onKeyPress(.downArrow) { moveFocus(from: section, offset: 1) }
        .onKeyPress(.return) {
            guard model.canNavigateWorkspace else { return .ignored }
            select(section)
            return .handled
        }
        .accessibilityLabel(opensPersonal ? "Открыть личный раздел" : section.title)
        .accessibilityValue(count.map { "Открытых записей: \($0)" } ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(section.hint)
        .accessibilityIdentifier(isMenu ? marker : section.rawValue)
        .smokeRenderedLabel(marker)
        .help(rail ? section.sidebarTitle + " — " + section.hint : section.hint)
    }

    private func select(_ section: WorkspaceSection) {
        guard model.canNavigateWorkspace else { return }
        close?()
        if section == .personal && !model.personalOpen { model.revealPersonal() }
        else { model.section = section }
    }

    private func moveFocus(from section: WorkspaceSection, offset: Int) -> KeyPress.Result {
        let rows = groups.flatMap { $0 }
        guard let index = rows.firstIndex(of: section), rows.indices.contains(index + offset) else {
            return .ignored
        }
        focusedSection = rows[index + offset]
        return .handled
    }
}

// Keep a single background through press, hover and selection. The default
// plain style fades its label back in after release, including the highlight.
private struct NavigationRowStyle: ButtonStyle {
    @Environment(\.traceControlInk) private var controlInk
    let shape: RoundedRectangle
    let fill: Color
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed && !selected ? controlInk.opacity(0.16) : fill, in: shape)
    }
}
