import SwiftUI

public struct WorkspaceView: View {
    @Bindable var model: WorkspaceModel
    @State private var pendingEntry: EntryDestination?
    @State private var meetingDestination: MeetingDestination?
    @State private var confirmLinkedNavigation = false
    @State private var returnToOverview = false
    @State private var pendingOverviewEntry = false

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
                          returnToOverview: returnToOverview ? goBackToOverview : nil)
                    .disabled(model.switchingDatabase)
                    .navigationTitle("Входящие")
            } else if model.section == .focus {
                FocusView(model: model.focus, reminders: model.reminders, openEntry: { openLinkedEntry($0) }, openPerson: openPerson, openProject: openProject,
                          openInbox: { model.section = .inbox })
                    .navigationTitle("Фокус")
            } else if model.section == .people {
                DirectoryView(model: model.people, openEntry: { openLinkedEntry($0) }, openPerson: openPerson,
                              startPersonMeeting: { startMeeting(.person($0)) })
                    .navigationTitle("Люди")
            } else if model.section == .projects {
                DirectoryView(model: model.projects, openEntry: { openLinkedEntry($0) }, openPerson: openPerson,
                              startProjectMeeting: { startMeeting(.project($0)) })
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
                    if model.canNavigateWorkspace { model.commandPalettePresented = true }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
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
        .sheet(isPresented: $model.commandPalettePresented) {
            TraceCommandPalette(model: model)
                .tint(TraceTheme.accent)
        }
        .modifier(TraceDesignMonitor())
        .task { await model.startIfNeeded() }
        .confirmationDialog("Открыть другую запись без сохранения правок?", isPresented: $confirmLinkedNavigation) {
            Button("Отбросить правки", role: .destructive) {
                if let pendingEntry {
                    returnToOverview = pendingOverviewEntry
                    Task { await model.openLinkedEntry(pendingEntry) }
                }
                pendingEntry = nil
            }
            Button("Остаться", role: .cancel) { pendingEntry = nil }
        }
    }

    private func openLinkedEntry(_ destination: EntryDestination, fromOverview: Bool = false) {
        if model.inbox.hasChanges && model.inbox.selection != destination.id {
            pendingEntry = destination
            pendingOverviewEntry = fromOverview
            confirmLinkedNavigation = true
        } else if model.inbox.selection == destination.id && model.inbox.hasChanges {
            returnToOverview = fromOverview
            model.section = .inbox
        } else {
            returnToOverview = fromOverview
            Task { await model.openLinkedEntry(destination) }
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
