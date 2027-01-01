import AppKit
import Observation
import SwiftUI

// A sheet can outlive the geometry pass that presented it.
@MainActor @Observable private final class WorkspaceWindowSize {
    var value = CGSize(width: 680, height: 380)
}

public struct WorkspaceView: View {
    @Bindable var model: WorkspaceModel
    @State private var visibility: NavigationSplitViewVisibility = .all
    @State private var keepsSidebar = false
    @State private var sidebarReady = false
    @State private var menuPresented = false
    @State private var windowSize = WorkspaceWindowSize()
    @State private var sidebarController = SidebarController()
    @State private var pendingEntry: EntryDestination?
    @State private var meetingDestination: MeetingDestination?
    @State private var confirmLinkedNavigation = false
    @State private var pendingEntryOrigin: WorkspaceSection?
    @State private var paletteDestination: SearchDestination?
    @State private var pendingEntryScope: SharedSearchScope?

    private struct SearchDestination {
        let item: SharedSearchItem
        let scope: SharedSearchScope
    }

    public init(model: WorkspaceModel) {
        self.model = model
    }

    public var body: some View {
        GeometryReader { window in
            workspace(size: window.size)
                .frame(width: window.size.width, height: window.size.height)
                .onChange(of: window.size, initial: true) { _, size in
                    windowSize.value = size
                }
        }
        .frame(minWidth: 680, minHeight: 380)
        .traceControlColors(for: model)
        .sheet(isPresented: Binding(get: { model.offline.presented }, set: { model.offline.presented = $0 })) {
            OfflineWorkspaceView(model: model)
                .frame(minWidth: 650, idealWidth: 850, minHeight: 460, idealHeight: 570)
                .onAppear { model.scheduleOfflineRefresh() }
        }
        .task(id: model.nativeStorage) { await model.monitorOffline() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in
            model.growth.lock()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            model.growth.lock()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            model.workspaceWillClose(notification)
        }
    }

    private var sidebarCountKey: OverviewModel.CountKey? {
        guard (model.section ?? .overview) != .overview, let scope = model.sharedSearchScope else { return nil }
        return OverviewModel.CountKey(scope: scope, revision: model.entryChange)
    }

    private func workspace(size: CGSize) -> some View {
        let compact = size.width > 0 && size.width < 760
        let narrow = size.width > 0 && size.width < 960
        let rail = !keepsSidebar && !compact && narrow
        let hidden = visibility == .detailOnly
        let showsMenu = compact && hidden
        let showsToggle = !showsMenu || keepsSidebar
        let pathItem = customPathItem
        let condensed = size.width < 960 && !hidden && !rail
        let columns = Binding<NavigationSplitViewVisibility>(
            get: { visibility },
            set: { value in
                // The native menu and the toolbar both write through this binding.
                guard value != .automatic, value != visibility, sidebarReady else { return }
                visibility = value
                keepsSidebar = true
            }
        )
        return NavigationSplitView(columnVisibility: columns) {
            GeometryReader { geometry in
                WorkspaceNavigation(model: model, height: geometry.size.height)
            }
            .navigationSplitViewColumnWidth(min: 198, ideal: 224, max: 280)
            .toolbar(removing: .sidebarToggle)
            .background(SidebarCollapsePolicy(sidebar: sidebarController).accessibilityHidden(true))
        } detail: {
            // Measure the column independently of the editor's current one- or two-pane layout.
            GeometryReader { geometry in
                // AppKit reserves at least 140 points for a native sidebar.
                // Keep the detail view at a stable identity around the compact column.
                let railWidth: CGFloat = rail ? 64 : 0
                HStack(spacing: 0) {
                    if rail {
                        WorkspaceNavigation(model: model, height: geometry.size.height, rail: true)
                            .frame(width: railWidth)
                    }
                    // Resolve the selection here. A page captured by the outer
                    // geometry pass can outlive a sidebar click during startup.
                    detail
                        .traceAction()
                        .id(model.section ?? .overview)
                        .frame(width: max(0, geometry.size.width - railWidth), height: geometry.size.height)
                        .clipped()
                        .smokeRenderedLabel("workspace-content")
                }
            }
            .navigationSplitViewColumnWidth(min: 400, ideal: 730)
            .toolbar(removing: pathItem)
            .background(SidebarCollapsePolicy(sidebar: sidebarController).accessibilityHidden(true))
            .smokeRenderedLabel("workspace-detail")
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: narrow, initial: true) { _, isNarrow in
            if !keepsSidebar { visibility = isNarrow ? .detailOnly : .all }
        }
        .task {
            // AppKit reports provisional split positions while installing its delegate.
            await Task.yield()
            sidebarReady = true
        }
        .task(id: sidebarCountKey) {
            if (model.section ?? .overview) != .overview { await model.overview.updateCount(sidebarCountKey) }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                historyButton("Назад", symbol: "chevron.left", shortcut: "⌘[", identifier: "workspace-back",
                              target: model.backSection, action: model.goBack)
                historyButton("Вперёд", symbol: "chevron.right", shortcut: "⌘]", identifier: "workspace-forward",
                              target: model.forwardSection, action: model.goForward)
            }
            if pathItem != nil {
                ToolbarItem(placement: .navigation) {
                    let section = model.section ?? .overview
                    HStack(spacing: TraceSpacing.inline) {
                        // Leave room for the visible Menu button, even with the longest section title.
                        if !compact && !condensed {
                            Text(section.groupTitle).foregroundStyle(TraceTheme.muted)
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        }
                        Text(section.sidebarTitle).fontWeight(.semibold)
                    }
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityElement(children: .combine)
                    .smokeRenderedLabel("workspace-path")
                }
                .traceStandaloneToolbarItem()
            }
            #if compiler(>=6.2)
            if #available(macOS 26, *) {
                ToolbarSpacer(.flexible)
            }
            #endif
            if model.isDevelopment && size.width >= 960 {
                ToolbarItem(placement: .automatic) {
                    Text("Orbit Dev")
                        .font(.callout.weight(.medium))
                        .help("Профиль разработки")
                        .accessibilityLabel("Профиль разработки")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.presentCommandPalette(shared: model.sharedSearchScope != nil)
                } label: {
                    toolbarLabel("⌘ K", symbol: "magnifyingglass", condensed: condensed)
                        .smokeRenderedLabel("workspace-command-palette")
                }
                .modifier(TraceControlStyle(primary: false))
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(!model.canNavigateWorkspace)
                .help("Поиск по Orbit (⇧⌘F) и команды (⌘K)")
                .accessibilityLabel("Поиск по Orbit")
                .accessibilityHint("Поиск по разделам и командам")
                .accessibilityIdentifier("workspace-command-palette")
            }
            .traceStandaloneToolbarItem()
            ToolbarItem(placement: .primaryAction) {
                Button(action: model.openQuickEntry) {
                    toolbarLabel("Создать", symbol: "plus", condensed: condensed)
                        .smokeRenderedLabel("toolbar-quick-entry")
                }
                .modifier(TraceControlStyle(primary: true))
                .environment(\.traceControlAccent, model.controlAccent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(model.importBusy || model.switchingDatabase)
                .help("Новая запись (⌘N)")
                .accessibilityLabel("Новая запись")
                .accessibilityIdentifier("toolbar-quick-entry")
            }
            .traceStandaloneToolbarItem()
            if showsToggle {
                ToolbarItem(placement: .primaryAction) {
                    sidebarToggle(hidden: hidden)
                }
            }
            if showsMenu {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        menuPresented.toggle()
                    } label: {
                        Label("Меню", systemImage: "sidebar.left")
                            .labelStyle(.titleAndIcon)
                            .font(.system(size: 12, weight: .semibold))
                            .smokeRenderedLabel("workspace-menu")
                    }
                    .disabled(!model.canNavigateWorkspace)
                    .help("Разделы Orbit")
                    .accessibilityIdentifier("workspace-menu")
                    .popover(isPresented: $menuPresented, arrowEdge: .top) {
                        let height: CGFloat = 426
                        WorkspaceNavigation(model: model, height: height,
                                            close: { menuPresented = false },
                                            showSidebar: {
                                                menuPresented = false
                                                toggleSidebar(hidden: true)
                                            })
                            .traceControlColors(for: model)
                            .frame(width: 260, height: height)
                            .onExitCommand { menuPresented = false }
                    }
                }
            }
        }
        .onChange(of: showsMenu) { _, visible in
            if !visible { menuPresented = false }
        }
        .onChange(of: model.inbox.selection) { _, _ in
            model.entrySelectionChanged()
        }
        .onChange(of: model.section) { _, section in
            if section != .meetings && section != .inbox { model.meetings.preparation = nil }
        }
        .onChange(of: model.sharedSearchScope) { _, _ in
            if case .prepare? = meetingDestination { meetingDestination = nil }
            model.meetings.preparation = nil
        }
        .sheet(isPresented: $model.commandPalettePresented, onDismiss: followPaletteSelection) {
            TraceCommandPalette(model: model, availableSize: windowSize.value) { item in
                if let scope = model.sharedSearchScope {
                    paletteDestination = SearchDestination(item: item, scope: scope)
                }
            }
            .traceControlColors(for: model)
        }
        .background {
            SharedSearchShortcut(model: model) {
                model.presentCommandPalette(shared: true)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .modifier(TraceDesignMonitor())
        .task { await model.startIfNeeded() }
        .confirmationDialog("Открыть другую запись без сохранения правок?", isPresented: $confirmLinkedNavigation) {
            Button("Отбросить правки", role: .destructive) {
                if let pendingEntry, pendingEntryOrigin == model.section {
                    let scope = pendingEntryScope
                    Task { await model.openLinkedEntry(pendingEntry, scope: scope, discardDraft: true) }
                }
                pendingEntry = nil
                pendingEntryOrigin = nil
                pendingEntryScope = nil
            }
            Button("Остаться", role: .cancel) {
                pendingEntry = nil
                pendingEntryOrigin = nil
                pendingEntryScope = nil
            }
            .smokeRenderedLabel("shared-search-stay")
        }
    }

    private var customPathItem: ToolbarDefaultItemKind? {
        if #available(macOS 15, *) { return .title }
        return nil
    }

    private func toolbarLabel(_ title: String, symbol: String, condensed: Bool) -> some View {
        HStack(spacing: TraceSpacing.inline) {
            Image(systemName: symbol).frame(width: 16, height: 16)
            if !condensed {
                Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            }
        }
        .padding(.horizontal, condensed ? 0 : 3)
        .frame(minHeight: 23)
    }

    private func historyButton(_ title: String, symbol: String, shortcut: String, identifier: String,
                               target: WorkspaceSection?, action: @escaping () -> Void) -> some View {
        let label = target.map { "\(title) — \($0.title)" } ?? title
        return Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .smokeRenderedLabel(identifier)
        }
        .disabled(!model.canNavigateWorkspace || target == nil)
        .help("\(label) (\(shortcut))")
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private var detail: some View {
        if model.section == .inbox {
            InboxView(inbox: model.inbox, openQuickEntry: model.openQuickEntry,
                      returnAction: inboxReturn, detailReveal: model.detailReveal)
                .disabled(model.switchingDatabase)
                .navigationTitle("Входящие")
        } else if model.section == .focus {
            FocusView(model: model.focus, reminders: model.reminders, scope: model.sharedSearchScope,
                      openEntry: { openLinkedEntry($0) }, openPerson: openPerson, openProject: openProject,
                      openInbox: { model.section = .inbox })
                .navigationTitle("Фокус")
        } else if model.section == .planner {
            PlannerView(workspace: model, openEntry: { openLinkedEntry($0) })
                .navigationTitle(WorkspaceSection.planner.title)
        } else if model.section == .calendar {
            MeetingCalendarView(model: model, openEntry: { openLinkedEntry($0) },
                                create: { startMeeting(.date($0)) },
                                createAt: { startMeeting(.slot($0, $1, $2)) })
                .navigationTitle(WorkspaceSection.calendar.title)
        } else if model.section == .people {
            DirectoryView(model: model.people, openEntry: { openLinkedEntry($0) }, openPerson: openPerson,
                          startPersonMeeting: { startMeeting(.person($0)) },
                          preparePersonMeeting: { startMeeting(.prepare($0)) }, detailReveal: model.detailReveal)
                .navigationTitle("Люди")
        } else if model.section == .projects {
            DirectoryView(model: model.projects, openEntry: { openLinkedEntry($0) }, openPerson: openPerson,
                          startProjectMeeting: { startMeeting(.project($0)) },
                          startPreparedMeeting: { startMeeting(.prepared($0, $1)) }, detailReveal: model.detailReveal)
                .navigationTitle("Проекты")
        } else if model.section == .meetings {
            MeetingView(model: model.meetings, workspace: model, destination: $meetingDestination,
                        openPeople: { model.section = .people }) { openLinkedEntry(EntryDestination($0)) }
                .navigationTitle(WorkspaceSection.meetings.title)
        } else if model.section == .growth {
            GrowthView(model: model.growth, openPeople: { model.section = .people })
                .navigationTitle(WorkspaceSection.growth.title)
        } else if model.section == .quarter {
            QuarterView(model: model.quarter, workspace: model)
                .navigationTitle("Итоги и отчёты")
        } else if model.section == .personal && model.personalOpen {
            PersonalView(notes: model.personal, meetings: model.personalMeetings, quarter: model.personalQuarter,
                         close: model.closePersonal)
                .navigationTitle("Личное")
        } else if model.section == .transfer {
            BackupView(model: model)
                .navigationTitle(WorkspaceSection.transfer.title)
        } else if model.section == .settings {
            TraceSettingsView(model: model, returnToOverview: true)
                .navigationTitle("Настройки")
        } else {
            OverviewView(model: model, openEntry: { openLinkedEntry($0) },
                         newMeeting: { startMeeting(.date(Date())) })
                .navigationTitle("Обзор")
        }
    }

    private func followPaletteSelection() {
        guard let destination = paletteDestination else { return }
        paletteDestination = nil
        guard model.sharedSearchScope == destination.scope else { return }
        let item = destination.item
        switch item.type {
        case .growth:
            model.openLinkedGrowth(item.id, scope: destination.scope)
        case .entry:
            openLinkedEntry(EntryDestination(sharedID: item.id, completed: item.completed),
                            scope: destination.scope)
        case .person:
            Task { await model.openLinkedPerson(item.id, scope: destination.scope) }
        case .project:
            Task { await model.openLinkedProject(item.id, scope: destination.scope) }
        }
    }

    private func openLinkedEntry(_ destination: EntryDestination, scope: SharedSearchScope? = nil) {
        if model.inbox.hasChanges && model.inbox.selection != destination.id {
            pendingEntry = destination
            pendingEntryScope = scope
            pendingEntryOrigin = model.section
            confirmLinkedNavigation = true
        } else {
            Task { await model.openLinkedEntry(destination, scope: scope) }
        }
    }

    private var inboxReturn: InboxView.ReturnAction? {
        guard let origin = model.entryOrigin else { return nil }
        let title: String
        let destination: String
        switch origin.section {
        case .overview:
            title = "В обзор"
            destination = "в обзор"
        case .planner:
            title = "В планировщик"
            destination = "к срокам"
        case .calendar:
            title = "В календарь"
            destination = "к выбранной дате"
        case .focus:
            title = "В фокус"
            destination = "в раздел «Фокус»"
        case .people:
            title = "К человеку"
            destination = "к карточке человека"
        case .meetings:
            title = model.meetings.preparation == nil ? "К встречам" : "К подготовке"
            destination = model.meetings.preparation == nil ? "к встречам" : "к подготовке 1:1"
        case .projects:
            title = "К проекту"
            destination = "к карточке проекта"
        default:
            return nil
        }
        let identifier = origin.section == .overview ? "inbox-return" : "inbox-return-" + origin.section.rawValue
        return InboxView.ReturnAction(title: title,
                                     hint: "Вернуться \(destination). Черновик останется в редакторе.",
                                     identifier: identifier) {
            model.returnFromEntry(origin)
        }
    }

    private func openPerson(_ id: UUID) {
        Task { await model.openLinkedPerson(id) }
    }

    private func startMeeting(_ destination: MeetingDestination) {
        meetingDestination = destination
        model.section = .meetings
    }

    private func openProject(_ id: UUID) {
        Task { await model.openLinkedProject(id) }
    }

    private func sidebarToggle(hidden: Bool) -> some View {
        let title = hidden ? "Показать боковую панель" : "Скрыть боковую панель"
        return Button {
            toggleSidebar(hidden: hidden)
        } label: {
            Label(title, systemImage: "sidebar.left")
                .labelStyle(.iconOnly)
                .smokeRenderedLabel("workspace-sidebar-toggle")
        }
        .help(title + " (⌃⌘S)")
        .accessibilityLabel(title)
        .accessibilityIdentifier("workspace-sidebar-toggle")
    }

    private func toggleSidebar(hidden: Bool) {
        keepsSidebar = true
        sidebarController.applyPolicy()
        visibility = hidden ? .all : .detailOnly
    }
}

private extension ToolbarContent {
    @ToolbarContentBuilder func traceStandaloneToolbarItem() -> some ToolbarContent {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

private final class SidebarController {
    weak var controller: NSSplitViewController?

    @MainActor func applyPolicy() {
        guard let item = controller?.splitViewItems.first(where: { $0.behavior == .sidebar }),
              item.collapseBehavior != .useConstraints else { return }
        item.collapseBehavior = .useConstraints
    }
}

// Keep the native controller available even while the sidebar itself is collapsed.
private struct SidebarCollapsePolicy: NSViewRepresentable {
    let sidebar: SidebarController

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.sidebar = sidebar
        return anchor
    }

    func updateNSView(_ view: Anchor, context: Context) {
        view.attach()
    }

    final class Anchor: NSView {
        weak var sidebar: SidebarController?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach()
            // SwiftUI can install the split delegate after attaching the hosting view.
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }

        override func layout() {
            super.layout()
            attach()
        }

        func attach() {
            guard window != nil, let sidebar else { return }
            var ancestor = superview
            while let view = ancestor {
                if let split = view as? NSSplitView,
                   let controller = split.delegate as? NSSplitViewController,
                   controller.splitViewItems.contains(where: { $0.behavior == .sidebar }) {
                    sidebar.controller = controller
                    sidebar.applyPolicy()
                    return
                }
                ancestor = view.superview
            }
        }
    }
}

struct WorkspaceConnectionRecovery: View {
    let model: WorkspaceModel
    let message: String
    let dataID: String

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
            if model.healthProblem?.code == "DB_UPGRADE_REQUIRED" {
                Text(model.isDevelopment
                     ? "В Терминале из папки проекта выполните task dev, затем повторите подключение."
                     : "В разделе «Импорт и экспорт» нажмите «Обновить базу».")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !model.nativeStorage && model.healthProblem?.code == "DB_UNAVAILABLE" {
                Text(model.isDevelopment
                     ? "Откройте Docker. В Терминале из папки проекта выполните task dev, чтобы запустить базу Orbit Dev."
                     : "Дождитесь запуска Docker Desktop. Затем нажмите ⌘3 → «Запустить локальную базу». PostgreSQL настроит Orbit.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !model.isDevelopment { DockerStartupLink() }
            }
            TraceChoiceRow {
                Button("Импорт и экспорт", systemImage: WorkspaceSection.transfer.symbol) {
                    model.section = .transfer
                }
                .traceAction(primary: !model.isDevelopment)
                .accessibilityIdentifier(dataID)
                .smokeRenderedLabel(dataID)
                if model.showsLegacyJournal {
                    Button(model.nativeStorage ? "Ранее сохранённые правки" : "Работать офлайн", systemImage: "internaldrive") {
                        model.offline.presented = true
                    }
                    .traceAction()
                    .smokeRenderedLabel("offline-open")
                }
                Button("Повторить подключение", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .traceAction(primary: model.isDevelopment)
                    .disabled(!model.canRefresh)
                    .accessibilityIdentifier("retry-connection")
                    .smokeRenderedLabel("retry-connection")
            }
            .controlSize(.large)
        }
    }
}

struct SharedSearchShortcut: NSViewRepresentable {
    let model: WorkspaceModel
    let open: () -> Void

    static func matches(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == [.command, .shift], let character = event.charactersIgnoringModifiers else { return false }
        if character.lowercased() == "f" { return true }
        return event.keyCode == 3 && !character.unicodeScalars.allSatisfy(\.isASCII)
    }

    // Resolve the workspace shortcut before AppKit's text editing commands.
    // On Russian layouts the same keys can arrive as Х and Ъ instead of brackets.
    enum HistoryDirection { case back, forward }

    static func historyDirection(_ event: NSEvent) -> HistoryDirection? {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == .command, let character = event.charactersIgnoringModifiers else { return nil }
        if character == "[" { return .back }
        if character == "]" { return .forward }
        guard !character.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        switch event.keyCode {
        case 33: return .back
        case 30: return .forward
        default: return nil
        }
    }

    func makeNSView(context: Context) -> Monitor { Monitor() }

    func updateNSView(_ view: Monitor, context: Context) {
        view.model = model
        view.open = open
    }

    final class Monitor: NSView {
        weak var model: WorkspaceModel?
        var open: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            // Resolve the exact modifier combination before list and text editor shortcuts.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.isKeyWindow,
                      window.attachedSheet == nil else { return event }
                if SharedSearchShortcut.matches(event) {
                    self.open?()
                    return nil
                }
                guard let model = self.model, model.canNavigateWorkspace,
                      (window.firstResponder as? NSTextView)?.isEditable != true,
                      let direction = SharedSearchShortcut.historyDirection(event) else { return event }
                switch direction {
                case .back:
                    guard model.backSection != nil else { return event }
                    model.goBack()
                case .forward:
                    guard model.forwardSection != nil else { return event }
                    model.goForward()
                }
                return nil
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
