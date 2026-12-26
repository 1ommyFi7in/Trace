import AppKit
import SwiftUI

public struct WorkspaceView: View {
    @Bindable var model: WorkspaceModel
    @State private var pendingEntry: EntryDestination?
    @State private var meetingDestination: MeetingDestination?
    @State private var confirmLinkedNavigation = false
    @State private var entryOrigin: WorkspaceSection?
    @State private var pendingEntryOrigin: WorkspaceSection?
    @State private var paletteDestination: SearchDestination?
    @State private var pendingEntryScope: SharedSearchScope?
    @State private var detailReveal = 0
    @Environment(\.appearsActive) private var appearsActive

    private struct SearchDestination {
        let item: SharedSearchItem
        let scope: SharedSearchScope
    }

    public init(model: WorkspaceModel) {
        self.model = model
    }

    public var body: some View {
        NavigationSplitView {
            GeometryReader { geometry in
                sidebar(height: geometry.size.height)
            }
            .navigationSplitViewColumnWidth(min: 198, ideal: 218, max: 280)
        } detail: {
            if model.section == .inbox {
                InboxView(inbox: model.inbox, openQuickEntry: model.openQuickEntry,
                          returnToOverview: entryOrigin == .overview ? goBackToOverview : nil, detailReveal: detailReveal)
                    .disabled(model.switchingDatabase)
                    .navigationTitle("Входящие")
            } else if model.section == .focus {
                FocusView(model: model.focus, reminders: model.reminders, openEntry: { openLinkedEntry($0) }, openPerson: openPerson, openProject: openProject,
                          openInbox: { model.section = .inbox })
                    .navigationTitle("Фокус")
            } else if model.section == .calendar {
                MeetingCalendarView(model: model, openEntry: { openLinkedEntry($0) },
                                    create: { startMeeting(.date($0)) })
                    .navigationTitle(WorkspaceSection.calendar.title)
            } else if model.section == .people {
                DirectoryView(model: model.people, openEntry: { openLinkedEntry($0) }, openPerson: openPerson,
                              startPersonMeeting: { startMeeting(.person($0)) }, detailReveal: detailReveal)
                    .navigationTitle("Люди")
            } else if model.section == .projects {
                DirectoryView(model: model.projects, openEntry: { openLinkedEntry($0) }, openPerson: openPerson,
                              startProjectMeeting: { startMeeting(.project($0)) }, detailReveal: detailReveal)
                    .navigationTitle("Проекты")
            } else if model.section == .meetings {
                MeetingView(model: model.meetings, destination: $meetingDestination,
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
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 680, minHeight: 440)
        .tint(TraceTheme.accent)
        .toolbar {
            if entryOrigin == .calendar && model.section == .inbox {
                ToolbarItem(placement: .navigation) {
                    Button("В календарь", systemImage: "chevron.left") { model.section = .calendar }
                        .help("Вернуться к выбранной дате. Черновик останется в редакторе.")
                        .accessibilityIdentifier("inbox-return-calendar")
                        .smokeRenderedLabel("inbox-return-calendar")
                }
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
                    entryOrigin = pendingEntryOrigin
                    let scope = pendingEntryScope
                    Task { await model.openLinkedEntry(pendingEntry, scope: scope) }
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
            entryOrigin = origin
            Task { await model.openLinkedEntry(destination, scope: scope) }
        }
    }

    private func goBackToOverview() {
        entryOrigin = nil
        model.section = .overview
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

    @ViewBuilder private func sidebar(height: CGFloat) -> some View {
        if height < 510 {
            sidebarList(height: height)
                .listStyle(.inset)
                .environment(\.defaultMinListRowHeight, 24)
        } else {
            sidebarList(height: height)
                .listStyle(.sidebar)
        }
    }

    private func sidebarList(height: CGFloat) -> some View {
        let compact = height < 510
        return List(selection: $model.section) {
            if height >= 610 {
                sidebarBrand
                    .selectionDisabled()
                    .listRowBackground(Color.clear)
            }
            Section {
                ForEach(WorkspaceSection.commonGroups[0]) { sidebarRow($0) }
            } header: {
                if !compact { Text("Рабочий день") }
            }
            Section {
                ForEach(WorkspaceSection.commonGroups[1]) { sidebarRow($0) }
                if model.personalOpen {
                    sidebarRow(.personal)
                } else {
                    Button(action: model.revealPersonal) { sidebarLabel(.personal) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Открыть личный раздел")
                        .accessibilityIdentifier("personal")
                        .smokeRenderedLabel("sidebar-personal")
                        .help(WorkspaceSection.personal.hint)
                }
            } header: {
                if !compact { Text("Связи и коллекции") }
            }
            Section {
                ForEach(WorkspaceSection.commonGroups[2]) { sidebarRow($0) }
            } header: {
                if !compact { Text("Инструменты") }
            }
        }
        .listRowSeparator(.hidden)
        .listRowInsets(compact ? EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8) : nil)
        .tint(nil)
        .disabled(model.importBusy || model.switchingDatabase)
    }

    private func sidebarRow(_ section: WorkspaceSection) -> some View {
        sidebarLabel(section)
            .tag(section)
            .accessibilityIdentifier(section.rawValue)
            .smokeRenderedLabel("sidebar-" + section.rawValue)
            .help(section.hint)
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
                .foregroundStyle(appearsActive && section != model.section ? Color.accentColor : Color.primary)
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
