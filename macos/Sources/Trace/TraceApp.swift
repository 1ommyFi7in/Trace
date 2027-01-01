import AppKit
import Darwin
import SwiftUI
import TraceKit
import UserNotifications

@MainActor
final class TraceDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {
    private var model: WorkspaceModel?
    private var automaticBackups: Task<Void, Never>?
    private var reminderWatch: Task<Void, Never>?
    private var pendingReminder: (ReminderAction, ReminderPayload)?

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == nil,
              !CommandLine.arguments.contains("--ui-test"),
              let identifier = Bundle.main.bundleIdentifier,
              identifier == "local.trace" || identifier == "local.trace.dev" else { return }
        let profile = identifier == "local.trace.dev" ? "dev" : "prod"
        if ReminderCoordinator.wasEnabled(preferences: .standard, profile: profile) {
            SystemReminderCenter().installDelegate(self)
        }
    }

    func attach(_ model: WorkspaceModel, systemReminderCenter: SystemReminderCenter?) {
        guard self.model == nil else { return }
        self.model = model
        systemReminderCenter?.delegate = self
        reminderWatch = Task { await model.watchReminders() }
        let notifications = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, .NSSystemClockDidChange,
                     .NSSystemTimeZoneDidChange, .NSCalendarDayChanged] {
            notifications.addObserver(self, selector: #selector(reminderEnvironmentChanged), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(reminderEnvironmentChanged), name: NSWorkspace.didWakeNotification, object: nil
        )
        if let (action, payload) = pendingReminder {
            pendingReminder = nil
            Task { await model.handleReminder(action, payload: payload) }
        }
        if model.automaticBackupsEnabled {
            automaticBackups = Task { await model.scheduleAutomaticBackups() }
        }
    }

    @objc private func reminderEnvironmentChanged() {
        Task { await model?.pollReminders() }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard let payload = ReminderPayload.decode(userInfo: response.notification.request.content.userInfo) else { return }
        let action = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? ReminderAction.open : ReminderAction(rawValue: response.actionIdentifier)
        if let action { await receiveReminder(action, payload: payload) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        guard let payload = ReminderPayload.decode(userInfo: notification.request.content.userInfo),
              await shouldPresent(payload) else { return [] }
        return notification.request.content.sound == nil ? [.banner, .list] : [.banner, .list, .sound]
    }

    private func receiveReminder(_ action: ReminderAction, payload: ReminderPayload) async {
        if let model {
            _ = await model.handleReminder(action, payload: payload)
        } else {
            pendingReminder = (action, payload)
        }
    }

    private func shouldPresent(_ payload: ReminderPayload) async -> Bool {
        await model?.canPresentReminder(payload) == true
    }

    func syncSaveMenu() {
        // SwiftUI preserves the command's placement in File. AppKit validates it against the key window.
        guard let command = NSApp.mainMenu?.items.lazy.compactMap({ item in
            item.submenu?.item(withTitle: "Сохранить")
        }).first(where: { $0.keyEquivalent == "s" }) else { return }
        command.target = self
        command.action = #selector(saveWorkspaceEntry(_:))
        command.isEnabled = validateMenuItem(command)
    }

    func syncHistoryMenu() {
        guard let model, let menu = NSApp.mainMenu?.item(withTitle: "Переход")?.submenu else { return }
        let commands = [
            ("Назад", "[", #selector(goBack(_:))),
            ("Вперёд", "]", #selector(goForward(_:))),
        ]
        for (title, shortcut, action) in commands {
            guard let item = menu.item(withTitle: title) else { continue }
            item.target = self
            item.action = action
            item.isEnabled = validateMenuItem(item)
            let key = model.workspaceEditingText ? "" : shortcut
            if item.keyEquivalent != key { item.keyEquivalent = key }
            if !key.isEmpty { item.keyEquivalentModifierMask = .command }
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let model else { return false }
        if menuItem.action == #selector(saveWorkspaceEntry(_:)) { return model.canSaveFocusedInboxEntry }
        guard model.workspaceIsKey, model.canNavigateWorkspace, let window = NSApp.keyWindow,
              window.sheetParent == nil else { return false }
        if menuItem.action == #selector(goBack(_:)) { return model.backSection != nil }
        if menuItem.action == #selector(goForward(_:)) { return model.forwardSection != nil }
        return false
    }

    @objc private func goBack(_ item: NSMenuItem) {
        if validateMenuItem(item) { model?.goBack() }
    }

    @objc private func goForward(_ item: NSMenuItem) {
        if validateMenuItem(item) { model?.goForward() }
    }

    @objc private func saveWorkspaceEntry(_ item: NSMenuItem) {
        Task { await model?.saveFocusedInboxEntry() }
    }

    private enum Termination { case ready, closing, closed }
    private var termination = Termination.ready

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        switch termination {
        case .closed:
            return .terminateNow
        case .closing:
            return .terminateCancel
        case .ready:
            termination = .closing
            automaticBackups?.cancel()
            automaticBackups = nil
            reminderWatch?.cancel()
            reminderWatch = nil
            // Returning .terminateLater runs AppKit's modal termination loop.
            // Keep its regular event loop available to the async teardown.
            Task {
                await model.close()
                termination = .closed
                sender.terminate(nil)
            }
            return .terminateCancel
        }
    }
}

@main
@MainActor
struct TraceApp: App {
    @NSApplicationDelegateAdaptor(TraceDelegate.self) private var delegate
    @State private var model: WorkspaceModel
    private let systemReminderCenter: SystemReminderCenter?
    #if TRACE_RELEASE_SMOKE
    @State private var smokeStarted = false
    #endif
    #if DEBUG
    private let harness: UIHarness?
    #elseif TRACE_RELEASE_SMOKE
    private let harness: ReleaseSmokeHarness
    #endif

    init() {
        let args = Array(CommandLine.arguments.dropFirst())
        let bundle = Bundle.main
        var environment: [String: String]?
        var preferences: UserDefaults?
        var offlineDirectory: URL?
        var expectedProfile: String?
        #if DEBUG
        if args.contains(where: ["--ui-test", "--auto-check", "--quick-check", "--focus-check"].contains) {
            guard bundle.bundleIdentifier == "local.trace.dev", let harness = try? UIHarness(args: args) else {
                exit(2)
            }
            self.harness = harness
            environment = ProcessInfo.processInfo.environment
            environment?["HOME"] = harness.home.path
            if let fixture = harness.focusFixture {
                expectedProfile = "test"
                environment?["TRACE_TEST_HOME"] = fixture.home
                environment?["TRACE_TEST_PORT"] = String(fixture.port)
                environment?["TRACE_TEST_PROJECT"] = fixture.project
                environment?["TRACE_TEST_NOW"] = fixture.now
                environment?.removeValue(forKey: "TRACE_TEST_CLOCK_FILE")
            }
        } else {
            harness = nil
            preferences = .standard
        }
        let isDevelopment = true
        #elseif TRACE_RELEASE_SMOKE
        guard bundle.bundleIdentifier == "local.trace.smoke" else { exit(2) }
        let harness: ReleaseSmokeHarness
        do {
            harness = try ReleaseSmokeHarness(args: args)
        } catch {
            FileHandle.standardError.write(Data("Trace smoke fixture: \(error)\n".utf8))
            exit(2)
        }
        self.harness = harness
        offlineDirectory = harness.offlineDirectory
        expectedProfile = "test"
        environment = harness.environment
        let isDevelopment = false
        #else
        guard !args.contains(where: ["--ui-test", "--auto-check", "--quick-check", "--focus-check"].contains) else { exit(2) }
        preferences = .standard
        let isDevelopment = false
        #endif

        if preferences != nil {
            offlineDirectory = URL.applicationSupportDirectory.appending(path: "Trace/Offline", directoryHint: .isDirectory)
        }
        let client = CoreClient(
            executable: bundle.bundleURL.appendingPathComponent("Contents/Helpers/trace-core"),
            environment: environment
        )
        #if TRACE_RELEASE_SMOKE
        systemReminderCenter = nil
        let reminderCenter = harness.reminderCenter
        let reminderNow = harness.reminderNow
        #else
        let center = preferences != nil && ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == nil
            ? SystemReminderCenter() : nil
        systemReminderCenter = center
        let reminderCenter = center
        let reminderNow: @MainActor () -> Date = { Date() }
        #endif
        _model = State(wrappedValue: WorkspaceModel(
            client: client, isDevelopment: isDevelopment, preferences: preferences, expectedProfile: expectedProfile,
            reminderCenter: reminderCenter, offlineDirectory: offlineDirectory, reminderNow: reminderNow
        ))
    }

    var body: some Scene {
        Window("Orbit", id: "workspace") {
            WorkspaceHost(model: model)
                #if TRACE_RELEASE_SMOKE
                .environment(\.traceSmokeAccessibility, model.smokeAccessibility)
                #endif
                .onAppear {
                    delegate.attach(model, systemReminderCenter: systemReminderCenter)
                    model.activateAppearance()
                    delegate.syncSaveMenu()
                    delegate.syncHistoryMenu()
                }
                .onChange(of: WorkspaceHistoryMenuState(model), initial: true) { _, _ in
                    delegate.syncHistoryMenu()
                    Task {
                        await Task.yield()
                        delegate.syncHistoryMenu()
                    }
                }
                .onChange(of: model.canSaveFocusedInboxEntry, initial: true) { _, _ in
                    delegate.syncSaveMenu()
                    Task {
                        await Task.yield()
                        delegate.syncSaveMenu()
                    }
                }
                #if DEBUG
                .task { await harness?.run(model: model) }
                #elseif TRACE_RELEASE_SMOKE
                .onAppear {
                    guard !smokeStarted else { return }
                    smokeStarted = true
                    Task { await harness.run(model: model) }
                }
                #endif
        }
        .defaultSize(width: 1440, height: 900)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            WorkspaceCommands(model: model)
        }

        Window("Быстрая запись", id: "quick-entry") {
            QuickEntryView(workspace: model)
                .traceControlColors(for: model)
        }
        .defaultSize(width: 510, height: 335)
        .windowResizability(.contentMinSize)

        Settings {
            TraceSettingsView(model: model)
                .traceControlColors(for: model)
        }

        MenuBarExtra {
            TraceMenu(model: model)
        } label: {
            Image(nsImage: Self.menuIcon).accessibilityLabel("Orbit")
        }
    }

    private static let menuIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }

            // Give the three turns of the app icon wider gaps at menu-bar size.
            context.translateBy(x: 10, y: 9)
            context.rotate(by: .pi / 5)
            let ribbon = NSBezierPath()
            ribbon.move(to: NSPoint(x: -4.9, y: 0.45))
            ribbon.curve(to: NSPoint(x: 5.2, y: -5.4), controlPoint1: NSPoint(x: -7.6, y: -7.65),
                         controlPoint2: NSPoint(x: 0, y: -10))
            ribbon.curve(to: NSPoint(x: -3, y: -1.8), controlPoint1: NSPoint(x: 1, y: -6.5),
                         controlPoint2: NSPoint(x: -2, y: -5))
            ribbon.curve(to: NSPoint(x: -1.15, y: 3), controlPoint1: NSPoint(x: -3.7, y: 0.5),
                         controlPoint2: NSPoint(x: -2.4, y: 2))
            ribbon.curve(to: NSPoint(x: -4.9, y: 0.45), controlPoint1: NSPoint(x: -3, y: 2),
                         controlPoint2: NSPoint(x: -4.25, y: 2.4))
            NSColor.black.setFill()
            for _ in 0..<3 {
                ribbon.fill()
                context.rotate(by: 2 * .pi / 3)
            }
            return true
        }
        image.isTemplate = true
        return image
    }()
}

private struct WorkspaceHistoryMenuState: Equatable {
    let back: WorkspaceSection?
    let forward: WorkspaceSection?
    let canNavigate: Bool
    let isKey: Bool
    let editingText: Bool

    @MainActor init(_ model: WorkspaceModel) {
        back = model.backSection
        forward = model.forwardSection
        canNavigate = model.canNavigateWorkspace
        isKey = model.workspaceIsKey
        editingText = model.workspaceEditingText
    }
}

private struct WorkspaceCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @Bindable var model: WorkspaceModel

    var body: some Commands {
        SidebarCommands()
        CommandGroup(replacing: .appInfo) {
            Button(model.isDevelopment ? "О Orbit Dev" : "О Orbit") {
                NSApp.orderFrontStandardAboutPanel(nil)
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("Новая запись", action: model.openQuickEntry).keyboardShortcut("n")
        }
        CommandGroup(after: .saveItem) {
            Divider()
            dataAction("Экспортировать базу…", .exportDatabase)
            dataAction("Импортировать базу…", .importDatabase)
            if !model.isDevelopment {
                Divider()
                dataAction("Импортировать Obsidian…", .obsidian)
                dataAction("Импортировать саммари…", .summary)
            }
        }
        CommandGroup(replacing: .saveItem) {
            Button("Сохранить") {
                Task { await model.saveFocusedInboxEntry() }
            }
            .keyboardShortcut("s")
        }
        CommandMenu("Переход") {
            Button("Назад", action: model.goBack)
                .keyboardShortcut(model.workspaceEditingText ? nil : KeyboardShortcut("["))
                .disabled(!model.canNavigateWorkspace || !model.workspaceIsKey || model.backSection == nil)
            Button("Вперёд", action: model.goForward)
                .keyboardShortcut(model.workspaceEditingText ? nil : KeyboardShortcut("]"))
                .disabled(!model.canNavigateWorkspace || !model.workspaceIsKey || model.forwardSection == nil)
            Button("Быстрый переход…") {
                guard model.canNavigateWorkspace else { return }
                openWindow(id: "workspace")
                NSApplication.shared.activate(ignoringOtherApps: true)
                model.presentCommandPalette()
            }
            .keyboardShortcut("k")
            .disabled(!model.canNavigateWorkspace)
            Button("Общий поиск…") {
                guard model.canNavigateWorkspace else { return }
                openWindow(id: "workspace")
                NSApplication.shared.activate(ignoringOtherApps: true)
                model.presentCommandPalette(shared: true)
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(!model.canNavigateWorkspace)
            Divider()
            ForEach(WorkspaceSection.commonGroups.indices, id: \.self) { index in
                if index > 0 { Divider() }
                ForEach(WorkspaceSection.commonGroups[index]) { section in
                    if let key = section.navigationKey, let character = key.first {
                        destination(section).keyboardShortcut(KeyEquivalent(character))
                    } else {
                        destination(section)
                    }
                }
            }
        }
        CommandGroup(after: .toolbar) {
            Button("Повторить подключение") { Task { await model.refresh() } }
                .keyboardShortcut("r")
                .disabled(!model.canRefresh)
        }
    }

    private func destination(_ section: WorkspaceSection) -> some View {
        Button(section.title) {
            navigate { model.section = section }
        }
        .disabled(!model.canNavigateWorkspace)
    }

    private func dataAction(_ title: String, _ action: WorkspaceDataAction) -> some View {
        Button(title) {
            navigate { model.presentDataAction(action) }
        }
        .disabled(!model.canNavigateWorkspace)
    }

    private func navigate(_ route: () -> Void) {
        guard model.canNavigateWorkspace else { return }
        route()
        openWindow(id: "workspace")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

private struct WorkspaceHost: View {
    @Environment(\.openWindow) private var openWindow
    let model: WorkspaceModel

    var body: some View {
        WorkspaceView(model: model)
            .background {
                WorkspaceWindowObserver(
                    onClose: {
                        model.closePersonal()
                        model.commandPalettePresented = false
                    },
                    onAttach: model.attachWorkspaceWindow,
                    onKeyChange: model.trackWorkspaceWindow,
                    onResponderChange: model.trackWorkspaceResponder,
                    onSheetChange: model.trackWorkspaceSheet
                )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onAppear {
                model.connectReminderWindow {
                    openWindow(id: "workspace")
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                model.connectQuickEntry {
                    openWindow(id: "quick-entry")
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
            }
    }
}

private struct WorkspaceWindowObserver: NSViewRepresentable {
    let onClose: () -> Void
    let onAttach: (NSWindow) -> Void
    let onKeyChange: (NSWindow?, Bool) -> Void
    let onResponderChange: (NSWindow) -> Void
    let onSheetChange: (Bool) -> Void

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        view.onClose = onClose
        view.onAttach = onAttach
        view.onKeyChange = onKeyChange
        view.onResponderChange = onResponderChange
        view.onSheetChange = onSheetChange
        return view
    }

    func updateNSView(_ view: Observer, context: Context) {}

    final class Observer: NSView {
        var onClose: (() -> Void)?
        var onAttach: ((NSWindow) -> Void)?
        var onKeyChange: ((NSWindow?, Bool) -> Void)?
        var onResponderChange: ((NSWindow) -> Void)?
        var onSheetChange: ((Bool) -> Void)?
        private var responderObservation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self)
            responderObservation = nil
            if let window {
                notifications.addObserver(self, selector: #selector(windowWillClose),
                                          name: NSWindow.willCloseNotification, object: window)
                notifications.addObserver(self, selector: #selector(windowBecameKey),
                                          name: NSWindow.didBecomeKeyNotification, object: window)
                notifications.addObserver(self, selector: #selector(windowResignedKey),
                                          name: NSWindow.didResignKeyNotification, object: window)
                notifications.addObserver(self, selector: #selector(windowWillBeginSheet),
                                          name: NSWindow.willBeginSheetNotification, object: window)
                notifications.addObserver(self, selector: #selector(windowDidEndSheet),
                                          name: NSWindow.didEndSheetNotification, object: window)
                Task { [weak self, weak window] in
                    guard let window, self?.window === window else { return }
                    self?.onAttach?(window)
                    self?.onKeyChange?(window, window.isKeyWindow)
                    self?.onResponderChange?(window)
                    self?.responderObservation = window.observe(\.firstResponder, options: [.new]) {
                        [weak self] observed, _ in
                        MainActor.assumeIsolated {
                            guard self?.window === observed else { return }
                            self?.onResponderChange?(observed)
                        }
                    }
                }
            }
        }

        @objc private func windowWillClose() {
            onKeyChange?(window, false)
            onSheetChange?(false)
            onClose?()
        }

        @objc private func windowBecameKey() { onKeyChange?(window, true) }
        @objc private func windowResignedKey() { onKeyChange?(window, false) }
        @objc private func windowWillBeginSheet() { onSheetChange?(true) }
        @objc private func windowDidEndSheet() { onSheetChange?(false) }
    }
}

private struct TraceMenu: View {
    @Environment(\.openWindow) private var openWindow
    let model: WorkspaceModel

    var body: some View {
        Button("Открыть Orbit", systemImage: "macwindow") {
            openWindow(id: "workspace")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Button("Новая запись", systemImage: "square.and.pencil", action: model.openQuickEntry)
        Divider()
        Button("Завершить Orbit", systemImage: "power") { NSApplication.shared.terminate(nil) }
    }
}
