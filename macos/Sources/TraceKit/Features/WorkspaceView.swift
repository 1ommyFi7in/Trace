import AppKit
import SwiftUI

struct WorkspaceSidebarLayout {
    let showsGroups: Bool
    let showsBrand: Bool
    let compactRowHeight: CGFloat

    init(height: CGFloat, rowCount: Int = WorkspaceSection.allCases.count) {
        // Native sidebar rows take 40 points, with another 32 per group header.
        let groupedHeight = CGFloat(rowCount) * 40 + CGFloat(WorkspaceSection.commonGroups.count) * 32 + 64
        showsGroups = height >= groupedHeight
        showsBrand = height >= groupedHeight + 60
        // Allow for the window toolbar and the inset list's top and bottom margins.
        compactRowHeight = min(28, max(24, floor((height - 80) / CGFloat(rowCount))))
    }
}

public struct WorkspaceView: View {
    @Bindable var model: WorkspaceModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var pendingEntry: EntryDestination?
    @State private var meetingDestination: MeetingDestination?
    @State private var confirmLinkedNavigation = false
    @State private var entryOrigin: WorkspaceSection?
    @State private var pendingEntryOrigin: WorkspaceSection?
    @State private var paletteDestination: SearchDestination?
    @State private var pendingEntryScope: SharedSearchScope?
    @State private var detailReveal = 0

    private struct SearchDestination {
        let item: SharedSearchItem
        let scope: SharedSearchScope
    }

    public init(model: WorkspaceModel) {
        self.model = model
    }

    public var body: some View {
        let page = detail
        return GeometryReader { window in
            workspace(detail: page)
                .frame(width: window.size.width, height: window.size.height)
        }
        .frame(minWidth: 680, minHeight: 380)
    }

    private func workspace(detail: some View) -> some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            GeometryReader { geometry in
                sidebar(height: geometry.size.height)
            }
            .navigationSplitViewColumnWidth(min: 198, ideal: 218, max: 280)
            .toolbar(removing: .sidebarToggle)
            .background(SidebarCollapsePolicy().accessibilityHidden(true))
        } detail: {
            // Measure the column independently of the editor's current one- or two-pane layout.
            GeometryReader { geometry in
                detail.frame(width: geometry.size.width, height: geometry.size.height)
            }
            .navigationSplitViewColumnWidth(min: 400, ideal: 730)
            .smokeRenderedLabel("workspace-detail")
        }
        .navigationSplitViewStyle(.balanced)
        .tint(TraceTheme.accent)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
                } label: {
                    Label(sidebarTitle, systemImage: "sidebar.left")
                        .labelStyle(.iconOnly)
                        .smokeRenderedLabel("workspace-sidebar-toggle")
                }
                .help(sidebarTitle + " (⌃⌘S)")
                .accessibilityLabel(sidebarTitle)
                .accessibilityIdentifier("workspace-sidebar-toggle")
            }
            ToolbarItemGroup(placement: .automatic) {
                Button("Быстрый переход", systemImage: "command") {
                    model.presentCommandPalette()
                }
                .disabled(!model.canNavigateWorkspace)
                .help("Быстрый переход (⌘K)")
                .accessibilityIdentifier("workspace-command-palette")
                Button("Общий поиск", systemImage: "magnifyingglass") {
                    model.presentCommandPalette(shared: true)
                }
                .disabled(!model.canNavigateWorkspace)
                .help("Общий поиск (⌘⇧F)")
                .accessibilityIdentifier("workspace-shared-search")
            }
            if model.isDevelopment {
                ToolbarItem(placement: .automatic) {
                    Text("Trace Dev")
                        .font(.callout.weight(.medium))
                        .help("Профиль разработки")
                        .accessibilityLabel("Профиль разработки")
                }
            }
            if let section = model.section, section != .overview, section != .inbox {
                ToolbarItem(placement: .primaryAction) {
                    Button("Новая запись", systemImage: "square.and.pencil", action: model.openQuickEntry)
                        .disabled(model.importBusy || model.switchingDatabase)
                        .help("Новая запись (⌘N)")
                        .accessibilityIdentifier("toolbar-quick-entry")
                }
            }
        }
        .onChange(of: model.section) { _, section in
            if section != .inbox { entryOrigin = nil }
        }
        .sheet(isPresented: $model.commandPalettePresented, onDismiss: followPaletteSelection) {
            TraceCommandPalette(model: model) { item in
                if let scope = model.sharedSearchScope {
                    paletteDestination = SearchDestination(item: item, scope: scope)
                }
            }
            .tint(TraceTheme.accent)
        }
        .background {
            SharedSearchShortcut {
                model.presentCommandPalette(shared: true)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .modifier(TraceDesignMonitor())
        .task { await model.startIfNeeded() }
        .confirmationDialog("Открыть другую запись без сохранения правок?", isPresented: $confirmLinkedNavigation) {
            Button("Отбросить правки", role: .destructive) {
                if let pendingEntry, pendingEntryScope == nil || pendingEntryScope == model.sharedSearchScope {
                    let origin = pendingEntryOrigin
                    let scope = pendingEntryScope
                    Task { await revealEntry(pendingEntry, origin: origin, scope: scope) }
                }
                pendingEntry = nil
                pendingEntryScope = nil
            }
            Button("Остаться", role: .cancel) {
                pendingEntry = nil
                pendingEntryScope = nil
            }
            .smokeRenderedLabel("shared-search-stay")
        }
    }

    @ViewBuilder private var detail: some View {
        if model.section == .inbox {
            InboxView(inbox: model.inbox, openQuickEntry: model.openQuickEntry,
                      returnAction: inboxReturn, detailReveal: detailReveal)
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
                                createAt: { startMeeting(.slot($0, $1)) })
                .navigationTitle(WorkspaceSection.calendar.title)
        } else if model.section == .people {
            DirectoryView(model: model.people, openEntry: { openLinkedEntry($0) }, openPerson: openPerson,
                          startPersonMeeting: { startMeeting(.person($0)) }, detailReveal: detailReveal)
                .navigationTitle("Люди")
        } else if model.section == .projects {
            DirectoryView(model: model.projects, openEntry: { openLinkedEntry($0) }, openPerson: openPerson,
                          startProjectMeeting: { startMeeting(.project($0)) },
                          startPreparedMeeting: { startMeeting(.prepared($0, $1)) }, detailReveal: detailReveal)
                .navigationTitle("Проекты")
        } else if model.section == .meetings {
            MeetingView(model: model.meetings, workspace: model, destination: $meetingDestination,
                        openPeople: { model.section = .people }) { openLinkedEntry(EntryDestination($0)) }
                .navigationTitle(WorkspaceSection.meetings.title)
        } else if model.section == .quarter {
            QuarterView(model: model.quarter)
                .navigationTitle("Итоги квартала")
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
        case .entry:
            if model.inbox.selected?.id == item.id {
                guard model.inbox.selected?.isPrivate == false else { return }
                entryOrigin = nil
                model.section = .inbox
                detailReveal += 1
            } else {
                openLinkedEntry(EntryDestination(sharedID: item.id, completed: item.completed),
                                scope: destination.scope)
            }
        case .person:
            if model.people.selected?.id == item.id {
                model.section = .people
                detailReveal += 1
            } else {
                Task { await model.openLinkedPerson(item.id, scope: destination.scope) }
            }
        case .project:
            if model.projects.selected?.id == item.id {
                model.section = .projects
                detailReveal += 1
            } else {
                Task { await model.openLinkedProject(item.id, scope: destination.scope) }
            }
        }
    }

    private func openLinkedEntry(_ destination: EntryDestination, scope: SharedSearchScope? = nil) {
        let origin = scope == nil ? model.section : nil
        if model.inbox.hasChanges && model.inbox.selection != destination.id {
            pendingEntry = destination
            pendingEntryScope = scope
            pendingEntryOrigin = origin
            confirmLinkedNavigation = true
        } else if model.inbox.selection == destination.id && model.inbox.hasChanges {
            entryOrigin = origin
            model.section = .inbox
            detailReveal += 1
        } else {
            Task { await revealEntry(destination, origin: origin, scope: scope) }
        }
    }

    private func revealEntry(_ destination: EntryDestination, origin: WorkspaceSection?, scope: SharedSearchScope?) async {
        await model.openLinkedEntry(destination, scope: scope)
        if model.section == .inbox, model.inbox.selection == destination.id {
            entryOrigin = origin
        }
    }

    private var inboxReturn: InboxView.ReturnAction? {
        switch entryOrigin {
        case .overview:
            return InboxView.ReturnAction(title: "В обзор",
                                          hint: "Вернуться в обзор. Черновик останется в редакторе.",
                                          identifier: "inbox-return") {
                model.section = .overview
            }
        case .planner:
            return InboxView.ReturnAction(title: "В планировщик",
                                          hint: "Вернуться к срокам. Черновик останется в редакторе.",
                                          identifier: "inbox-return-planner") {
                model.section = .planner
            }
        case .calendar:
            return InboxView.ReturnAction(title: "В календарь",
                                          hint: "Вернуться к выбранной дате. Черновик останется в редакторе.",
                                          identifier: "inbox-return-calendar") {
                model.section = .calendar
            }
        default:
            return nil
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

    private var sidebarTitle: String {
        columnVisibility == .detailOnly ? "Показать боковую панель" : "Скрыть боковую панель"
    }

    @ViewBuilder private func sidebar(height: CGFloat) -> some View {
        let layout = WorkspaceSidebarLayout(height: height)
        if layout.showsGroups {
            sidebarList(layout: layout)
                .listStyle(.sidebar)
        } else {
            sidebarList(layout: layout)
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .controlSize(.small)
                .font(.callout)
                .environment(\.defaultMinListRowHeight, layout.compactRowHeight)
                .listRowInsets(EdgeInsets(top: 2, leading: TraceSpacing.inline,
                                          bottom: 2, trailing: TraceSpacing.inline))
        }
    }

    private func sidebarList(layout: WorkspaceSidebarLayout) -> some View {
        let titles = ["Рабочий день", "Связи и коллекции", "Инструменты"]
        return List(selection: $model.section) {
            if layout.showsBrand {
                sidebarBrand
                    .selectionDisabled()
                    .listRowBackground(Color.clear)
            }
            ForEach(WorkspaceSection.commonGroups.indices, id: \.self) { index in
                if layout.showsGroups {
                    Section(titles[index]) { sidebarRows(index) }
                } else {
                    sidebarRows(index)
                }
            }
        }
        .tint(nil)
        .disabled(model.importBusy || model.switchingDatabase || model.planner.saving)
        .smokeRenderedLabel("workspace-sidebar")
    }

    @ViewBuilder private func sidebarRows(_ index: Int) -> some View {
        ForEach(WorkspaceSection.commonGroups[index]) { sidebarRow($0) }
        if index == 1 {
            if model.personalOpen {
                sidebarRow(.personal)
            } else {
                Button(action: model.revealPersonal) { sidebarLabel(.personal) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Открыть личный раздел")
                    .accessibilityIdentifier("personal")
                    .smokeRenderedLabel("sidebar-personal")
                    .help(WorkspaceSection.personal.hint)
                    .listRowSeparator(.hidden)
            }
        }
    }

    private func sidebarRow(_ section: WorkspaceSection) -> some View {
        sidebarLabel(section)
            .tag(section)
            .accessibilityIdentifier(section.rawValue)
            .smokeRenderedLabel("sidebar-" + section.rawValue)
            .help(section.hint)
            .listRowSeparator(.hidden)
    }

    private var sidebarBrand: some View {
        HStack(spacing: TraceSpacing.inline) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: TraceSpacing.iconRail)
                .accessibilityHidden(true)
            Text("Trace").font(.title2.weight(.semibold))
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .smokeRenderedLabel("sidebar-brand")
    }

    private func sidebarLabel(_ section: WorkspaceSection) -> some View {
        HStack(spacing: TraceSpacing.inline) {
            Image(systemName: section.symbol)
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(model.section == section ? Color.primary : Color.secondary)
                .frame(width: TraceSpacing.iconRail)
                .accessibilityHidden(true)
            Text(section.title)
                .fontWeight(model.section == section ? .semibold : .regular)
                .fixedSize(horizontal: false, vertical: true)
                .smokeRenderedLabel("sidebar-text:" + section.rawValue)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityHint(section.hint)
    }

}

// Keep the window width fixed when the native sidebar expands or collapses.
private struct SidebarCollapsePolicy: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let split = view as? NSSplitView,
                   let controller = split.delegate as? NSSplitViewController,
                   let sidebar = controller.splitViewItems.first(where: { $0.behavior == .sidebar }) {
                    sidebar.collapseBehavior = .useConstraints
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
            if model.healthProblem?.code == "DB_UNAVAILABLE" {
                Text(model.isDevelopment
                     ? "Откройте Docker. В Терминале из папки проекта выполните make dev, чтобы запустить базу Trace Dev."
                     : "Откройте Docker и дождитесь его запуска. В разделе «Импорт и экспорт» можно запустить локальную базу.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TraceChoiceRow {
                Button("Импорт и экспорт", systemImage: WorkspaceSection.transfer.symbol) {
                    model.section = .transfer
                }
                .traceAction(primary: !model.isDevelopment)
                .accessibilityIdentifier(dataID)
                .smokeRenderedLabel(dataID)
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
    let open: () -> Void

    static func matches(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == [.command, .shift], let character = event.charactersIgnoringModifiers else { return false }
        if character.lowercased() == "f" { return true }
        return event.keyCode == 3 && !character.unicodeScalars.allSatisfy(\.isASCII)
    }

    func makeNSView(context: Context) -> Monitor { Monitor() }

    func updateNSView(_ view: Monitor, context: Context) { view.open = open }

    final class Monitor: NSView {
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
                      window.attachedSheet == nil, SharedSearchShortcut.matches(event) else { return event }
                self.open?()
                return nil
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
