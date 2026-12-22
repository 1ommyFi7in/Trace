import AppKit
import SwiftUI

public struct WorkspaceView: View {
    @Bindable var model: WorkspaceModel
    @State private var pendingEntry: EntryDestination?
    @State private var meetingDestination: MeetingDestination?
    @State private var confirmLinkedNavigation = false
    @State private var returnToOverview = false
    @State private var pendingOverviewEntry = false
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
        NavigationSplitView {
            GeometryReader { geometry in
                sidebar(compact: geometry.size.height < 620, minimal: geometry.size.height < 510)
            }
            .navigationSplitViewColumnWidth(min: 165, ideal: 196, max: 248)
        } detail: {
            if model.section == .inbox {
                InboxView(inbox: model.inbox, openQuickEntry: model.openQuickEntry,
                          returnToOverview: returnToOverview ? goBackToOverview : nil, detailReveal: detailReveal)
                    .disabled(model.switchingDatabase)
                    .navigationTitle("Входящие")
            } else if model.section == .focus {
                FocusView(model: model.focus, reminders: model.reminders, openEntry: { openLinkedEntry($0) }, openPerson: openPerson, openProject: openProject,
                          openInbox: { model.section = .inbox })
                    .navigationTitle("Фокус")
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
                    .navigationTitle("Встречи")
            } else if model.section == .quarter {
                QuarterView(model: model.quarter)
                    .navigationTitle("Итоги квартала")
            } else if model.section == .personal && model.personalOpen {
                PersonalView(notes: model.personal, meetings: model.personalMeetings, quarter: model.personalQuarter,
                             close: model.closePersonal)
                    .navigationTitle("Личное")
            } else if model.section == .transfer {
                BackupView(model: model)
                    .navigationTitle("Перенос данных")
            } else if model.section == .settings {
                TraceSettingsView(model: model, returnToOverview: true)
                    .navigationTitle("Настройки")
            } else {
                OverviewView(model: model) { openLinkedEntry($0, fromOverview: true) }
                    .navigationTitle("Обзор")
            }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 680, minHeight: 440)
        .tint(TraceTheme.accent)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    model.presentCommandPalette()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "command")
                        Text("Переход")
                        Text("⌘K").font(.caption.monospaced()).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .disabled(!model.canNavigateWorkspace)
                .accessibilityLabel("Быстрый переход")
                .help("Быстрый переход (⌘K)")
                .accessibilityIdentifier("workspace-command-palette")
            }
            ToolbarItem(placement: .automatic) {
                Button("Общий поиск", systemImage: "text.magnifyingglass") {
                    model.presentCommandPalette(shared: true)
                }
                .disabled(!model.canNavigateWorkspace)
                .help("Общий поиск (⌘⇧F)")
                .accessibilityIdentifier("workspace-shared-search")
            }
            if model.isDevelopment {
                ToolbarItem(placement: .automatic) {
                    Text("DEV")
                        .font(.caption.monospaced().weight(.semibold))
                        .accessibilityLabel("Профиль разработки")
                }
            }
            if let section = model.section, section != .overview, section != .inbox {
                ToolbarItem(placement: .primaryAction) {
                Button("Новая запись", systemImage: "square.and.pencil", action: model.openQuickEntry)
                    .help("Быстрая запись (⌘N)")
                    .accessibilityIdentifier("toolbar-quick-entry")
                }
            }
        }
        .onChange(of: model.section) { _, section in
            if section != .inbox { returnToOverview = false }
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
                    returnToOverview = pendingOverviewEntry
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
                returnToOverview = false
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

    private func openLinkedEntry(_ destination: EntryDestination, fromOverview: Bool = false,
                                 scope: SharedSearchScope? = nil) {
        if model.inbox.hasChanges && model.inbox.selection != destination.id {
            pendingEntry = destination
            pendingEntryScope = scope
            pendingOverviewEntry = fromOverview
            confirmLinkedNavigation = true
        } else if model.inbox.selection == destination.id && model.inbox.hasChanges {
            returnToOverview = fromOverview
            model.section = .inbox
        } else {
            returnToOverview = fromOverview
            Task { await model.openLinkedEntry(destination, scope: scope) }
        }
    }

    private func goBackToOverview() {
        returnToOverview = false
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

    private func sidebar(compact: Bool, minimal: Bool) -> some View {
        List(selection: $model.section) {
            if !minimal {
                sidebarBrand
                    .selectionDisabled()
                    .listRowBackground(Color.clear)
            }
            Section {
                ForEach(WorkspaceSection.commonGroups[0]) { sidebarRow($0, compact: compact) }
            } header: {
                if !compact { Text("Работа") }
            }
            Section {
                ForEach(WorkspaceSection.commonGroups[1]) { sidebarRow($0, compact: compact) }
            } header: {
                if !minimal { Text("Коллекции") }
            }
            Section {
                if model.personalOpen {
                    sidebarRow(.personal, compact: compact)
                } else {
                    Button(action: model.revealPersonal) { sidebarLabel(.personal, compact: compact) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Открыть личный раздел")
                        .smokeRenderedLabel("sidebar-personal")
                        .listRowInsets(sidebarInsets(compact))
                }
                ForEach(WorkspaceSection.commonGroups[2]) { sidebarRow($0, compact: compact) }
            } header: {
                if !minimal { Text("Рабочее пространство") }
            }
        }
        .listStyle(.sidebar)
        .environment(\.defaultMinListRowHeight, compact ? 24 : 29)
    }

    private func sidebarInsets(_ compact: Bool) -> EdgeInsets {
        EdgeInsets(top: compact ? 1 : 4, leading: 6, bottom: compact ? 1 : 4, trailing: 6)
    }

    private func sidebarRow(_ section: WorkspaceSection, compact: Bool) -> some View {
        sidebarLabel(section, compact: compact)
            .tag(section)
            .accessibilityIdentifier(section.rawValue)
            .smokeRenderedLabel("sidebar-" + section.rawValue)
            .listRowInsets(sidebarInsets(compact))
    }

    private var sidebarBrand: some View {
        HStack(spacing: TraceSpacing.inline) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(LinearGradient(colors: [.blue, .indigo, .purple], startPoint: .topLeading,
                                           endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            Text("Trace").font(.system(size: 20, weight: .semibold, design: .rounded))
        }
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .smokeRenderedLabel("sidebar-brand")
    }

    private func sidebarLabel(_ section: WorkspaceSection, compact: Bool) -> some View {
        HStack(spacing: TraceSpacing.inline) {
            TraceGlyph(symbol: section.symbol, tint: TraceTheme.tint(for: section), size: compact ? 21 : 25)
            Text(section.title)
                .font(.body.weight(model.section == section ? .semibold : .regular))
                .smokeRenderedLabel("sidebar-text:" + section.rawValue)
        }
        .frame(maxWidth: .infinity, minHeight: compact ? 23 : 29, alignment: .leading)
        .contentShape(Rectangle())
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
