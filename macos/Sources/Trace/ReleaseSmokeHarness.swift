#if TRACE_RELEASE_SMOKE
import AppKit
import Darwin
import Foundation
import ScreenCaptureKit
import TraceKit
import UserNotifications

@MainActor
private final class SmokeReminderCenter: ReminderCenter {
    // Accept system request objects without contacting Notification Center.
    private(set) var requests: [String: UNNotificationRequest] = [:]
    var delivered = Set<String>()
    var clock = ISO8601DateFormatter().date(from: "2035-01-15T12:00:00Z")!
    private(set) var removals: [String] = []
    private(set) var permissionRequests = 0
    private var permission: ReminderAuthorization = .notDetermined

    func authorization() async -> ReminderAuthorization { permission }
    func requestAuthorization() async throws -> Bool {
        permissionRequests += 1
        permission = .allowed
        return true
    }
    func pendingIdentifiers() async -> [String] { Array(requests.keys) }
    func deliveredIdentifiers() async -> [String] { Array(delivered) }
    func add(_ request: UNNotificationRequest) async throws { requests[request.identifier] = request }
    func remove(_ identifiers: [String]) {
        removals.append(contentsOf: identifiers)
        for identifier in identifiers {
            requests.removeValue(forKey: identifier)
            delivered.remove(identifier)
        }
    }
}

@MainActor
private final class SmokeKeyboard {
    private var dispatched: NSEvent?

    func install() -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            // Only the exact event sent by the harness may reach the editor.
            // Never inspect or retain the contents of incoming keyboard events.
            if event === self?.dispatched { return event }
            if event.keyCode == 12,
               event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command {
                return event // Leave Command-Q available to terminate the smoke app.
            }
            return nil
        }
    }

    func send(_ event: NSEvent) {
        let previous = dispatched
        dispatched = event
        defer { dispatched = previous }
        NSApp.sendEvent(event)
    }
}

@MainActor
struct ReleaseSmokeHarness {
    private struct Fixture: Decodable {
        let phase: String
        let home: String
        let port: UInt16
        let project: String
        let files: String
    }

    private let root: URL
    private let fixture: Fixture
    var offlineDirectory: URL? {
        guard fixture.phase.hasPrefix("offline-") else { return nil }
        return URL(fileURLWithPath: fixture.files, isDirectory: true).appending(path: "Offline")
    }

    private var isProductScenario: Bool {
        offlineDirectory != nil ||
        ["glass-navigation", "control-accent", "growth", "transfer-spacing", "commitments", "one-to-one", "meeting-analysis", "precise-meeting-analysis", "project-health", "manager-reports", "apple-calendar"].contains(fixture.phase)
    }
    private var isWorkspaceScenario: Bool {
        (isProductScenario || ["work-tools", "planning-tools", "daily-workspace", "glass-workspace"].contains(fixture.phase))
    }
    let environment: [String: String]
    private let recordedReminders = SmokeReminderCenter()
    private let keyboard = SmokeKeyboard()
    var reminderCenter: (any ReminderCenter)? { recordedReminders }
    var reminderNow: @MainActor () -> Date {
        if fixture.phase == "reminders" { return { recordedReminders.clock } }
        return { Date() }
    }

    init(args: [String]) throws {
        guard args.count == 2, args[0] == "--release-check", args[1].hasPrefix("/") else {
            throw ReleaseSmokeModel.Failure.check("arguments")
        }
        let root = URL(fileURLWithPath: args[1], isDirectory: true).resolvingSymlinksInPath()
        let files = FileManager.default
        let temporary = files.temporaryDirectory.resolvingSymlinksInPath()
        let attributes = try files.attributesOfItem(atPath: root.path)
        let marker = root.appendingPathComponent("fixture.json")
        let info = try marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        let env = ProcessInfo.processInfo.environment
        let isolatedHome = root.appendingPathComponent("Home", isDirectory: true).path
        guard root.deletingLastPathComponent().path == temporary.path,
              root.lastPathComponent.hasPrefix("trace-release-ui-"),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            throw ReleaseSmokeModel.Failure.check("private_temporary_root")
        }
        guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 5000) <= 4096 else {
            throw ReleaseSmokeModel.Failure.check("fixture_file")
        }
        let homes = [env["HOME"], env["CFFIXED_USER_HOME"], NSHomeDirectory()]
        guard homes.allSatisfy({ candidate in
            guard let candidate, candidate.hasPrefix("/") else { return false }
            return URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path == isolatedHome
        }),
              env["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin",
              env["DOCKER_HOST"]?.hasPrefix("unix:///") == true else {
            throw ReleaseSmokeModel.Failure.check("isolated_environment")
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: marker))
        let profile = URL(fileURLWithPath: fixture.home, isDirectory: true).resolvingSymlinksInPath()
        let profileRoot = profile.deletingLastPathComponent()
        let shared = URL(fileURLWithPath: fixture.files, isDirectory: true).resolvingSymlinksInPath()
        guard profileRoot.deletingLastPathComponent().path == temporary.path,
              profileRoot.lastPathComponent.hasPrefix("trace-core-test-"),
              shared.deletingLastPathComponent().path == profileRoot.path,
              shared.lastPathComponent == "Fixture files",
              fixture.project.range(of: "^trace_test_[a-f0-9]{12}$", options: .regularExpression) != nil,
              fixture.port > 1024, fixture.port != 55432, fixture.port != 55433 else {
            throw ReleaseSmokeModel.Failure.check("test_profile_scope")
        }
        var environment = [
            "HOME": isolatedHome, "CFFIXED_USER_HOME": isolatedHome,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": temporary.path,
            "DOCKER_HOST": env["DOCKER_HOST"]!,
            "DOCKER_CONFIG": root.appendingPathComponent("Docker", isDirectory: true).path,
            "TRACE_TEST_HOME": profile.path, "TRACE_TEST_PROJECT": fixture.project,
            "TRACE_TEST_PORT": String(fixture.port),
        ]
        if fixture.phase == "docker" { environment["TRACE_TEST_DOCKER_UNAVAILABLE"] = "1" }
        if ["control-accent", "growth", "transfer-spacing"].contains(fixture.phase) { environment["TRACE_TEST_NATIVE"] = "1" }
        self.environment = environment
        self.root = root
        self.fixture = fixture
    }

    func run(model: WorkspaceModel) async {
        let monitor = keyboard.install()
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        let pid = ProcessInfo.processInfo.processIdentifier
        try? String(pid).write(to: root.appendingPathComponent("ui-pid"), atomically: true, encoding: .utf8)
        let result: [String: Any]
        do {
            guard monitor != nil else { throw ReleaseSmokeModel.Failure.check("smoke_keyboard_monitor") }
            if isWorkspaceScenario || ["macos-layout", "workspace-design", "smart-input", "project-summary"].contains(fixture.phase),
               let session = CGSessionCopyCurrentDictionary() as? [String: Any],
               session["CGSSessionScreenIsLocked"] as? Bool == true {
                throw ReleaseSmokeModel.Failure.check("macos_session_screen_locked")
            }
            let window = try await wait("workspace_window") {
                NSApplication.shared.windows.first(where: {
                    $0.isVisible && ["Обзор", "Orbit"].contains($0.title)
                })
            }
            NSApplication.shared.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.setContentSize(NSSize(width: 1120, height: 740))
            if fixture.phase == "patch20" || fixture.phase == "offline-cache" {
                _ = try await wait("patch20_no_database") { model.healthProblem?.code == "DB_UNAVAILABLE" ? true : nil }
                try await press("overview-open-data", window: window)
                if fixture.phase == "offline-cache" {
                    try await see("Запустить локальную базу", in: window)
                    try await capture(window, name: "launch-postgres")
                }
                try await press("Запустить локальную базу", window: window)
            }
            if fixture.phase == "schema-upgrade" {
                _ = try await wait("upgrade_required") {
                    model.healthProblem?.code == "DB_UPGRADE_REQUIRED" ? true : nil
                }
                try await planningClick("overview-open-data", window: window)
                try await see("Обновить базу", in: window)
                try await capture(window, name: "upgrade-prompt")
                try await planningClick("Обновить базу", window: window)
                let deadline = ContinuousClock.now + .seconds(60)
                while ContinuousClock.now < deadline {
                    if case .connected = model.connection { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            let _ = try await wait("test_connection") {
                if fixture.phase == "offline-edit" {
                    return model.healthProblem?.code == "DB_UNAVAILABLE" ? true : nil
                }
                if case .connected = model.connection { return true }
                return nil
            }
            let observe: ReleaseSmokeModel.Observe = { step, label in
                do {
                    if step == "import-preview" {
                        // Test the app's reveal before any accessibility lookup can scroll to it.
                        _ = try await wait("restore_button_visible") { () -> Bool? in
                            guard let button = visibleLabel(label, window: window),
                                  button.visibleRect.width >= button.bounds.width - 1,
                                  button.visibleRect.height >= button.bounds.height - 1 else { return nil }
                            return true
                        }
                    }
                    try await checkRendered(window, step: step, label: label)
                } catch {
                    try? await capture(window, name: "failed-" + step)
                    try? accessibilityStrings(window).joined(separator: "\n").write(
                        to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
                    )
                    throw error
                }
                try await capture(window, name: step)
            }
            let files = URL(fileURLWithPath: fixture.files)
            let snapshot: [String: String]
            if fixture.phase == "schema-upgrade" {
                guard case .connected(let health) = model.connection, health.schema == 3 else {
                    throw ReleaseSmokeModel.Failure.check("upgrade_reconnect")
                }
                try await capture(window, name: "upgrade-connected")
                snapshot = ["schema": "1→3", "action": "backup+upgrade+reconnect"]
            } else if fixture.phase == "layout" {
                do {
                    snapshot = try await layout(model: model, window: window, files: files, observe: observe)
                } catch {
                    try? await capture(window, name: "failed-layout")
                    throw error
                }
            } else if fixture.phase == "usability" {
                do {
                    snapshot = try await usability(model: model, window: window, files: files, observe: observe)
                } catch {
                    try? await capture(window, name: "failed-usability")
                    throw error
                }
            } else if fixture.phase == "macos-layout" {
                do {
                    snapshot = try await macOSLayout(model: model, window: window, files: files, observe: observe)
                } catch {
                    let active = NSApp.keyWindow ?? window.attachedSheet ?? window
                    let states = NSApp.windows.filter { $0.isVisible || $0 === window }.map { candidate in
                        "window: \(candidate.title), visible: \(candidate.isVisible), key: \(candidate.isKeyWindow), "
                            + "can become key: \(candidate.canBecomeKey), first responder: \(String(describing: candidate.firstResponder.map { type(of: $0) }))"
                    }
                    let labels = ["application active: \(NSApp.isActive), policy: \(NSApp.activationPolicy().rawValue)"]
                        + states + accessibilityStrings(active)
                    try? labels.joined(separator: "\n").write(
                        to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
                    )
                    try? await capture(active, name: "failed-macos-layout")
                    throw error
                }
            } else if fixture.phase == "reminders" {
                do {
                    snapshot = try await reminders(model: model, window: window, files: files)
                } catch {
                    let active = window.attachedSheet ?? window
                    try? await capture(window, name: "failed-reminders")
                    try? accessibilityStrings(active).joined(separator: "\n").write(
                        to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
                    )
                    throw error
                }
            } else if fixture.phase == "focus-markdown" {
                do {
                    snapshot = try await focusMarkdown(model: model, window: window)
                } catch {
                    let active = NSApp.keyWindow ?? window.attachedSheet ?? window
                    try? await capture(window, name: "failed-focus-markdown")
                    let diagnostics = root.appendingPathComponent("accessibility.txt")
                    if !FileManager.default.fileExists(atPath: diagnostics.path) {
                        try? accessibilityStrings(active).joined(separator: "\n").write(
                            to: diagnostics, atomically: true, encoding: .utf8
                        )
                    }
                    throw error
                }
            } else if fixture.phase == "adaptive-workspace" {
                do {
                    snapshot = try await adaptiveWorkspace(model: model, window: window)
                } catch {
                    let active = window.attachedSheet ?? window
                    try? await capture(window, name: "failed-adaptive-workspace")
                    try? accessibilityStrings(active).joined(separator: "\n").write(
                        to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
                    )
                    throw error
                }
            } else if isWorkspaceScenario {
                do {
                    if fixture.phase == "glass-navigation" {
                        snapshot = try await glassNavigation(model: model, window: window)
                    } else if fixture.phase == "control-accent" {
                        snapshot = try await controlAccent(model: model, window: window, directory: root)
                    } else if fixture.phase == "growth" {
                        snapshot = try await growth(model: model, window: window)
                    } else if fixture.phase == "transfer-spacing" {
                        snapshot = try await transferSpacing(model: model, window: window)
                    } else if offlineDirectory != nil {
                        snapshot = try await offlineScenario(phase: fixture.phase, window: window)
                    } else if fixture.phase == "apple-calendar" {
                        snapshot = try await appleCalendar(model: model, window: window)
                    } else if fixture.phase == "project-health" {
                        snapshot = try await projectHealth(model: model, window: window)
                    } else if fixture.phase == "manager-reports" {
                        snapshot = try await managerReports(model: model, window: window, files: files)
                    } else if fixture.phase == "meeting-analysis" {
                        snapshot = try await meetingAnalysis(model: model, window: window)
                    } else if fixture.phase == "precise-meeting-analysis" {
                        snapshot = try await preciseMeetingAnalysis(model: model, window: window, files: files)
                    } else if fixture.phase == "one-to-one" {
                        snapshot = try await oneOnOne(model: model, window: window)
                    } else if fixture.phase == "commitments" {
                        snapshot = try await commitments(model: model, window: window)
                    } else if fixture.phase == "glass-workspace" {
                        snapshot = try await glassWorkspace(model: model, window: window)
                    } else if fixture.phase == "daily-workspace" {
                        snapshot = try await dailyWorkspace(model: model, window: window)
                    } else if fixture.phase == "planning-tools" {
                        snapshot = try await planningTools(model: model, window: window)
                    } else {
                        snapshot = try await workTools(model: model, window: window, files: files)
                    }
                } catch {
                    let active = NSApp.keyWindow ?? window.attachedSheet ?? window
                    try? await capture(active, name: "failed-" + fixture.phase)
                    try? accessibilityStrings(active).joined(separator: "\n").write(
                        to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
                    )
                    throw error
                }
            } else if fixture.phase == "project-summary" {
                do {
                    snapshot = try await projectSummary(model: model, window: window, files: files)
                } catch {
                    try? await capture(window, name: "failed-project-summary")
                    throw error
                }
            } else if fixture.phase == "smart-input" {
                do {
                    snapshot = try await smartInput(model: model, window: window)
                } catch {
                    let active = NSApp.windows.first { $0.isVisible && $0.title == "Быстрая запись" } ?? window
                    try? accessibilityStrings(active).joined(separator: "\n").write(
                        to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
                    )
                    throw error
                }
            } else if fixture.phase == "workspace-design" {
                do {
                    snapshot = try await workspaceDesign(model: model, window: window, files: files)
                } catch {
                    try? await capture(window, name: "failed-workspace-design")
                    try? sidebarDiagnostics(window).joined(separator: "\n").write(
                        to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
                    )
                    throw error
                }
            } else if fixture.phase == "patch20" {
                do {
                    snapshot = try await patch20(model: model, window: window, files: files)
                } catch {
                    let active = window.attachedSheet ?? NSApp.keyWindow ?? window
                    try? await capture(window, name: "failed-patch20")
                    try? accessibilityStrings(active).joined(separator: "\n").write(
                        to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
                    )
                    if let sheet = window.attachedSheet {
                        if visibleLabel("import-cancel", window: sheet) != nil {
                            try? await press("import-cancel", window: sheet)
                        } else {
                            try? key("\u{1b}", code: 53, window: sheet)
                        }
                        try? await Task.sleep(for: .milliseconds(500))
                        if window.attachedSheet === sheet {
                            window.endSheet(sheet, returnCode: .cancel)
                            sheet.orderOut(nil)
                        }
                    }
                    window.makeKeyAndOrderFront(nil)
                    throw error
                }
            } else if fixture.phase == "shared-search" {
                do {
                    snapshot = try await sharedSearch(model: model, window: window)
                } catch {
                    let active = NSApp.keyWindow ?? window.attachedSheet ?? window
                    try? await capture(window, name: "failed-shared-search")
                    try? accessibilityStrings(active).joined(separator: "\n").write(
                        to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
                    )
                    throw error
                }
            } else {
                snapshot = try await ReleaseSmokeModel.run(fixture.phase, model: model, files: files, observe: observe)
            }
            guard let helper = await model.childIdentifier() else { throw ReleaseSmokeModel.Failure.check("helper_pid") }
            var report: [String: Any] = ["ok": true, "profile": "test", "helperPID": helper, "snapshot": snapshot]
            if fixture.phase == "glass-workspace" {
                report["phase"] = fixture.phase
                report["sections"] = Int(snapshot["sections"] ?? "")
                report["checks"] = Int(snapshot["checks"] ?? "")
            }
            result = report
        } catch ReleaseSmokeModel.Failure.check(let step) {
            result = ["ok": false, "check": step]
        } catch {
            result = ["ok": false, "check": "harness"]
        }
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted]) {
            try? data.write(to: root.appendingPathComponent("ui-result.json"), options: .atomic)
        }
        if fixture.phase == "patch20", result["ok"] as? Bool == false {
            await model.close()
            // The parent inspects the failed UI report and copies the diagnostics.
            exit(0)
        }
        if isWorkspaceScenario || ["macos-layout", "reminders", "focus-markdown", "adaptive-workspace", "shared-search", "patch20", "workspace-design", "smart-input"].contains(fixture.phase) {
            model.commandPalettePresented = false
            for window in NSApp.windows {
                if let sheet = window.attachedSheet {
                    window.endSheet(sheet, returnCode: .cancel)
                    if isWorkspaceScenario { sheet.orderOut(nil) }
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        if isWorkspaceScenario, result["ok"] as? Bool == false {
            await model.close()
            exit(EXIT_FAILURE)
        }
        NSApplication.shared.terminate(nil)
    }

    private func focusMarkdown(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        let quickText = "Согласовать план демонстрации"
        let privateText = "TRACE-16-PRIVATE-SYNTHETIC"
        let actionText = "Собрать замечания к макетам и подготовить список решений для следующего обсуждения с командой"
        let waitingText = "Дождаться подтверждения времени встречи"
        let actionSource = "**" + actionText + "**"
        let projectName = "Подготовка демонстрации"
        let personName = "Мария Ветрова"
        model.appearance = .light
        FocusMarkdownReleaseSmoke.useUTCDates(model)
        try route(.focus)
        try await checkRendered(window, step: "focus_add_action", label: "focus-add-action")
        try await capture(window, name: "focus-wide-light")

        let quick = try await openMarkdownQuickEntry(from: window)
        let quickSource = try await formatMarkdown(quickText, in: quick)
        try await capture(quick, name: "quick-entry-markdown-edit-light")
        try await previewMarkdown(id: "quick-entry-text", text: quickText, in: quick)
        try await capture(quick, name: "quick-entry-markdown-light")
        model.appearance = .dark
        _ = try await wait("quick_entry_dark") {
            quick.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? true : nil
        }
        try await capture(quick, name: "quick-entry-markdown-dark")
        try await waitForKeySmokeWindow(quick, step: "quick_markdown_key_before_save")
        try key("\r", code: 36, modifiers: .command, window: quick)
        _ = try await wait("quick_markdown_source_preserved") {
            !quick.isVisible && ReleaseSmokeModel.layoutSelection(model) == quickSource ? true : nil
        }
        model.appearance = .light
        window.makeKeyAndOrderFront(nil)
        try route(.focus)

        let personal = try await openMarkdownQuickEntry(from: window)
        try key("    " + privateText + "  ", code: 0, window: personal)
        try key("\r", code: 36, window: personal)
        _ = try await wait("private_markdown_indentation_and_line_break") {
            (personal.firstResponder as? NSTextView)?.string == "    " + privateText + "  \n" ? true : nil
        }
        try await press("quick-entry-private", window: personal)
        _ = try await wait("private_capture_toggle") { FocusMarkdownReleaseSmoke.quickDraftIsPrivate(model) ? true : nil }
        try await waitForKeySmokeWindow(personal, step: "private_quick_key_before_save")
        try key("\r", code: 36, modifiers: .command, window: personal)
        _ = try await wait("private_quick_markdown_saved") {
            !personal.isVisible && model.section == .focus ? true : nil
        }
        window.makeKeyAndOrderFront(nil)

        try await press("focus-add-action", window: window)
        let actionSheet = try await wait("focus_action_create_sheet") { window.attachedSheet }
        let formatted = try await formatMarkdown(actionText, in: actionSheet)
        guard formatted == actionSource else { throw ReleaseSmokeModel.Failure.check("focus_markdown_exact") }
        try await previewMarkdown(id: "focus-create-description", text: actionText, in: actionSheet)
        try await capture(window, name: "focus-editor-light")
        try await press("focus-create-save", window: actionSheet)
        _ = try await wait("focus_action_sheet_closed") { window.attachedSheet == nil ? true : nil }
        try await checkRendered(window, step: "saved_action_row", label: "focus-move:" + actionSource)

        try await press("focus-add-waiting", window: window)
        let waitingSheet = try await wait("focus_waiting_create_sheet") { window.attachedSheet }
        let waitingSource = try await formatMarkdown(waitingText, in: waitingSheet)
        _ = try await wait("focus_relationship_options") {
            FocusMarkdownReleaseSmoke.relationshipOptionsLoaded(model, project: projectName, person: personName) ? true : nil
        }
        try await press("focus-create-more", window: waitingSheet)
        try await pickMenuOption(projectName, using: "focus-create-project", in: waitingSheet)
        try await pickMenuOption(personName, using: "focus-create-owner", in: waitingSheet)
        try await press("focus-create-save", window: waitingSheet)
        _ = try await wait("focus_waiting_sheet_closed") { window.attachedSheet == nil ? true : nil }
        try await checkRendered(window, step: "saved_waiting_row", label: "focus-complete:" + waitingSource)
        try await checkRendered(window, step: "focus_visible_text_without_markdown_delimiters",
                                label: "focus-rendered:" + waitingText)
        try await capture(window, name: "focus-filled-wide-light")

        model.appearance = .dark
        window.setContentSize(NSSize(width: 680, height: 480))
        _ = try await wait("focus_markdown_narrow_dark") {
            guard let width = window.contentView?.bounds.width, width <= 720,
                  window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua else { return nil as Bool? }
            return true
        }
        try await capture(window, name: "focus-narrow-dark")
        let visible = accessibilityStrings(window)
        guard !visible.contains(where: { $0.contains(privateText) }) else {
            throw ReleaseSmokeModel.Failure.check("focus_does_not_show_private_markdown")
        }
        func clickFocusButton(_ marker: String) async throws {
            let button = try await wait("focus_button:" + marker) { nativeLabel(marker, window: window) }
            button.scrollToVisible(button.bounds.insetBy(dx: 0, dy: -10))
            _ = try await wait("focus_button_visible:" + marker) {
                guard let current = nativeLabel(marker, window: window), !current.bounds.isEmpty else {
                    return nil as Bool?
                }
                guard current.visibleRect.contains(current.bounds) else {
                    current.scrollToVisible(current.bounds.insetBy(dx: 0, dy: -10))
                    return nil
                }
                return true
            }
            try await planningClick(marker, window: window)
        }
        try await checkRendered(window, step: "narrow_move_action", label: "focus-move:" + actionSource)
        try await clickFocusButton("focus-move:" + actionSource)
        let move = try await wait("focus_move_popover") {
            NSApp.windows.first(where: {
                $0.isVisible && nativeLabel("focus-move-tomorrow", window: $0) != nil
            })
        }
        try await press("focus-move-tomorrow", window: move)
        _ = try await wait("focus_move_popover_closed") {
            nativeLabel("focus-move-tomorrow", window: move) == nil || !move.isVisible ? true : nil
        }
        _ = try await wait("focus_move_saved") {
            FocusMarkdownReleaseSmoke.ready(model) && nativeLabel("focus-move:" + actionSource, window: window) == nil
                ? true : nil
        }
        try await checkRendered(window, step: "narrow_complete_waiting", label: "focus-complete:" + waitingSource)
        try await clickFocusButton("focus-complete:" + waitingSource)
        _ = try await wait("focus_waiting_disappears_after_complete") {
            nativeLabel("focus-complete:" + waitingSource, window: window) == nil ? true : nil
        }
        return ["markdown": "keyboard+selection+preview+exact-source", "quick": "public+private-indented-code",
                "focus": "action+waiting+move+complete", "links": "project+owner",
                "size": "wide+narrow", "theme": "light+dark"]
    }

    private func openMarkdownQuickEntry(from window: NSWindow) async throws -> NSWindow {
        try shortcut("n", code: 45, window: window)
        return try await wait("quick_markdown_window") {
            guard NSApp.isActive, let quick = NSApp.keyWindow, quick.isVisible,
                  quick.title == "Быстрая запись", let editor = quick.firstResponder as? NSTextView,
                  editor.isEditable, !editor.isFieldEditor else { return nil as NSWindow? }
            return quick
        }
    }

    private func formatMarkdown(_ text: String, in window: NSWindow) async throws -> String {
        let editor = try await wait("markdown_first_responder") {
            guard NSApp.isActive, window.isKeyWindow, NSApp.keyWindow === window,
                  let editor = window.firstResponder as? NSTextView, editor.isEditable,
                  !editor.isFieldEditor else { return nil as NSTextView? }
            return editor
        }
        try key(text, code: 0, window: window)
        _ = try await wait("markdown_typed_source") { editor.string == text ? true : nil }
        try await selectAllText(in: window)
        _ = try await wait("native_markdown_selection") {
            window.firstResponder === editor && editor.selectedRange() == NSRange(location: 0, length: text.utf16.count)
                ? true : nil
        }
        try key("b", code: 11, modifiers: .command, window: window)
        let source = "**" + text + "**"
        _ = try await wait("markdown_keyboard_bold") { editor.string == source ? true : nil }
        return source
    }

    private func previewMarkdown(id: String, text: String, in window: NSWindow) async throws {
        try await press("markdown-preview-" + id, window: window)
        try await checkRendered(window, step: "markdown_preview", label: "markdown-rendered-" + id)
        do {
            _ = try await wait("preview_omits_markdown_delimiters") {
                accessibilityStrings(window, reveal: text).contains(text) ? true : nil
            }
        } catch {
            try? await capture(window, name: window.attachedSheet == nil ? "quick-entry-preview-failed" : "preview-failed")
            try? accessibilityStrings(window).joined(separator: "\n").write(
                to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
            )
            throw error
        }
    }

    @MainActor
    private final class MenuChoice {
        var performed = false
        var ended = false
        weak var menu: NSMenu?
        var selection: Task<Void, Never>?
    }

    func pickMenuOption(_ title: String, using marker: String, in window: NSWindow,
                                trailing: Bool = false) async throws {
        let choice = MenuChoice()
        let center = NotificationCenter.default
        let opening = center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil,
                                         queue: .main) { notification in
            MainActor.assumeIsolated {
                guard let menu = notification.object as? NSMenu, choice.menu == nil else { return }
                choice.menu = menu
                // The tracking notification arrives before the popup consumes the
                // mouse-up. Closing it then can immediately reopen the same menu.
                choice.selection = Task { @MainActor in
                    do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                    guard !choice.ended else { return }
                    if let index = menu.items.firstIndex(where: { $0.title == title && $0.isEnabled }) {
                        menu.performActionForItem(at: index)
                        choice.performed = true
                    }
                    menu.cancelTrackingWithoutAnimation()
                }
            }
        }
        let closing = center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil,
                                         queue: .main) { notification in
            MainActor.assumeIsolated {
                if let menu = notification.object as? NSMenu, choice.menu === menu { choice.ended = true }
            }
        }
        defer {
            center.removeObserver(opening)
            center.removeObserver(closing)
            choice.selection?.cancel()
            choice.menu?.cancelTrackingWithoutAnimation()
        }
        try await press(marker, window: window, trailing: trailing)
        _ = try await wait("menu_option_popup_closed_" + marker) { choice.ended ? true : nil }
        guard choice.performed else { throw ReleaseSmokeModel.Failure.check("menu_option_not_found_" + marker) }
    }

    private static func reminderDate(_ value: String) -> Date {
        // Compile-time test fixture literals in UTC.
        ISO8601DateFormatter().date(from: value)!
    }

    private struct RecordedOccurrence {
        let request: UNNotificationRequest
        let payload: ReminderPayload
        let date: Date
    }

    private func occurrences() -> [RecordedOccurrence] {
        recordedReminders.requests.values.compactMap { request in
            guard let payload = ReminderPayload.decode(userInfo: request.content.userInfo),
                  let trigger = request.trigger as? UNCalendarNotificationTrigger, !trigger.repeats,
                  let date = trigger.nextTriggerDate(),
                  trigger.dateComponents.timeZone?.secondsFromGMT(for: date) == 0,
                  request.identifier == payload.identifier,
                  request.content.categoryIdentifier == SystemReminderCenter.category else { return nil }
            return RecordedOccurrence(request: request, payload: payload, date: date)
        }.sorted { $0.date < $1.date }
    }

    private func reminders(model: WorkspaceModel, window: NSWindow, files: URL) async throws -> [String: String] {
        let coordinator = model.reminders
        let publicId = UUID(uuidString: "15000000-0000-0000-0000-000000000001")!
        let restoredId = UUID(uuidString: "15000000-0000-0000-0000-000000000003")!
        let title = "Trace 15 synthetic deadline"
        let due = Self.reminderDate("2035-01-16T17:45:00Z")
        let followUp = Self.reminderDate("2035-01-17T17:00:00Z")
        let recurrence = Self.reminderDate("2035-03-04T14:30:00Z")
        let afterDST = Self.reminderDate("2035-03-11T13:30:00Z")
        let moved = Self.reminderDate("2035-01-18T16:30:00Z")
        let shifted = moved.addingTimeInterval(-30 * 60)
        let scope = try await wait("reminders_initial_scope") { coordinator.scope }
        guard scope.profile == "test", !coordinator.settings.enabled, recordedReminders.permissionRequests == 0 else {
            throw ReleaseSmokeModel.Failure.check("reminders_opt_in")
        }
        model.appearance = .light
        ReminderReleaseSmoke.setTimeZone(model, to: "America/New_York")
        try route(.focus)
        try await checkRendered(window, step: "focus_reminders", label: "focus-reminders")
        try await capture(window, name: "focus-reminders")
        try await press("focus-reminders", window: window)
        let sheet = try await wait("reminders_sheet") { window.attachedSheet }
        try await checkRendered(sheet, step: "settings_reminders", label: "reminders-enable")
        try await capture(window, name: "reminders-settings")

        let rule = ReminderRule(entryId: publicId, date: recurrence, repeatRule: .weekly)
        coordinator.settings.leadMinutes = 30
        coordinator.saveRule(rule)
        await coordinator.reconcile()
        guard recordedReminders.requests.isEmpty, recordedReminders.permissionRequests == 0,
              !coordinator.upcoming.isEmpty, coordinator.upcoming.allSatisfy({ $0.payload.entryId == publicId }) else {
            throw ReleaseSmokeModel.Failure.check("reminders_off_keeps_planning_only")
        }
        try await checkRendered(sheet, step: "future_reminders_off", label: "reminders-upcoming")
        try await checkRendered(sheet, step: "future_reminder_entry", label: "reminder-item:" + title)
        try await capture(window, name: "reminders-planned")
        try await press("reminders-enable", window: sheet)
        _ = try await wait("reminders_turn_on") {
            coordinator.settings.enabled && self.recordedReminders.permissionRequests == 1 ? true : nil
        }
        await coordinator.reconcile()

        let scheduled = occurrences()
        guard scheduled.count == recordedReminders.requests.count, scheduled.count >= 4,
              scheduled.allSatisfy({ $0.payload.scope == scope && $0.payload.entryId == publicId }),
              let firstDue = scheduled.first(where: { $0.date == due }),
              firstDue.request.content.sound != nil,
              scheduled.contains(where: { $0.date == followUp }),
              scheduled.contains(where: { $0.date == recurrence }),
              scheduled.contains(where: { $0.date == afterDST }),
              !scheduled.contains(where: { $0.request.content.title.contains(title) || $0.request.content.body.contains(title) }) else {
            throw ReleaseSmokeModel.Failure.check("native_requests_redacted_scope_and_dates")
        }
        coordinator.settings.showTitle = true
        coordinator.settings.sound = false
        await coordinator.reconcile()
        guard occurrences().contains(where: {
            $0.date == due && ($0.request.content.title.contains(title) || $0.request.content.body.contains(title)) &&
            $0.request.content.sound == nil
        }) else { throw ReleaseSmokeModel.Failure.check("native_requested_preview_and_silent_sound") }
        try await press("reminders-done", window: sheet)
        _ = try await wait("reminders_sheet_close") { window.attachedSheet == nil ? true : nil }

        guard await model.handleReminder(.open, payload: firstDue.payload) else {
            throw ReleaseSmokeModel.Failure.check("reminder_open")
        }
        _ = try await wait("reminder_opens_right_entry") {
            ReminderReleaseSmoke.selected(model, entry: publicId) ? true : nil
        }
        recordedReminders.clock = due
        recordedReminders.delivered.insert(firstDue.request.identifier)
        guard await model.handleReminder(.snooze, payload: firstDue.payload) else {
            throw ReleaseSmokeModel.Failure.check("reminder_snooze")
        }
        await coordinator.reconcile()
        let snooze = due.addingTimeInterval(600)
        guard !recordedReminders.delivered.contains(firstDue.request.identifier),
              recordedReminders.requests[firstDue.request.identifier] == nil,
              occurrences().contains(where: { $0.date == snooze && $0.payload.entryId == publicId }) else {
            throw ReleaseSmokeModel.Failure.check("native_snooze_date")
        }
        coordinator.removeRule(rule.id)
        await coordinator.reconcile()
        guard !occurrences().contains(where: { $0.date == recurrence }) else {
            throw ReleaseSmokeModel.Failure.check("remove_repeat")
        }
        guard await ReminderReleaseSmoke.moveDeadline(model, entry: publicId, date: moved) else {
            throw ReleaseSmokeModel.Failure.check("reminder_move_deadline")
        }
        guard !(await model.handleReminder(.complete, payload: firstDue.payload)) else {
            throw ReleaseSmokeModel.Failure.check("decline_stale_revision")
        }
        await coordinator.reconcile()
        let revised = occurrences()
        guard !revised.contains(where: { $0.date == due || $0.payload.revision == firstDue.payload.revision }),
              let newDue = revised.first(where: { $0.date == shifted }),
              newDue.payload.revision > firstDue.payload.revision,
              await model.handleReminder(.complete, payload: newDue.payload) else {
            throw ReleaseSmokeModel.Failure.check("refresh_request_from_changed_deadline")
        }
        await coordinator.reconcile()
        guard await ReminderReleaseSmoke.done(model, entry: publicId), recordedReminders.requests.isEmpty else {
            throw ReleaseSmokeModel.Failure.check("complete_persists_and_cancels")
        }

        let switchRule = ReminderRule(entryId: restoredId, date: followUp)
        coordinator.saveRule(switchRule)
        await coordinator.reconcile()
        guard let toRemove = occurrences().first(where: { $0.payload.entryId == restoredId }) else {
            throw ReleaseSmokeModel.Failure.check("pending_before_database_switch")
        }
        coordinator.settings.enabled = false
        await coordinator.reconcile()
        guard recordedReminders.requests.isEmpty else { throw ReleaseSmokeModel.Failure.check("disable_cancels") }
        coordinator.settings.enabled = true
        await coordinator.reconcile()
        recordedReminders.delivered.insert(toRemove.request.identifier)

        let archivePath = try String(contentsOf: files.appendingPathComponent("reminders-archive.txt"), encoding: .utf8)
        guard await ReminderReleaseSmoke.restore(model, from: URL(fileURLWithPath: archivePath)),
              let restored = coordinator.scope, restored.workspace == scope.workspace, restored.database != scope.database,
              recordedReminders.removals.contains(toRemove.request.identifier),
              !recordedReminders.delivered.contains(toRemove.request.identifier) else {
            throw ReleaseSmokeModel.Failure.check("restore_changes_reminder_namespace")
        }
        await coordinator.reconcile()
        guard recordedReminders.requests.isEmpty, !(await model.handleReminder(.complete, payload: toRemove.payload)) else {
            throw ReleaseSmokeModel.Failure.check("stale_scope_cannot_change_restored_entry")
        }
        await ReminderReleaseSmoke.rollback(model, to: scope.database)
        await coordinator.reconcile()
        guard coordinator.scope == scope,
              occurrences().map(\.request.identifier) == [toRemove.request.identifier] else {
            throw ReleaseSmokeModel.Failure.check("rollback_reminder_scope")
        }
        return ["authorization": "recorded-only", "schedule": "deadline+follow-up+repeat+time-zone",
                "actions": "open+snooze+conflict+complete", "scope": "private-excluded+restore+rollback",
                "removal": "repeat+disable", "preview": "redacted+explicit", "future": "visible"]
    }

    private func macOSLayout(model: WorkspaceModel, window: NSWindow, files: URL,
                             observe: ReleaseSmokeModel.Observe) async throws -> [String: String] {
        model.appearance = .light
        let first = "Подготовить план релиза к пятнице"
        let second = "Обсудить макеты с командой и записать решения"
        try await observe("overview-empty-wide-light", "overview-empty-recent")
        _ = try await ReleaseSmokeModel.layoutSeed(model, files: files, usability: true) { step, label in
            try await observe(step + "-wide-light", label)
        }
        try await captureNote(first, from: window, model: model)
        try await captureNote(second, from: window, model: model)
        let filename = "Synthetic attachment.txt"
        let _ = try await wait("attachment_ready_for_setup") {
            ReleaseSmokeModel.layoutAttachmentsReady(model) ? true : nil
        }
        await ReleaseSmokeModel.layoutAttachFile(model, file: files.appendingPathComponent(filename))
        guard ReleaseSmokeModel.layoutAttachmentsReady(model, filename: filename) else {
            throw ReleaseSmokeModel.Failure.check("attachment_setup")
        }

        let menu = try await wait("navigation_menu", navigationMenu)
        let expected = WorkspaceSection.commonGroups.flatMap { $0 }
        let editing = (window.firstResponder as? NSTextView)?.isEditable == true
        func historyShortcut(_ title: String, key: String) -> Bool {
            guard let item = menu.item(withTitle: title) else { return false }
            if editing { return item.keyEquivalent.isEmpty }
            return item.keyEquivalent == key &&
                item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == .command
        }
        let historyItems = ["Назад", "Вперёд"]
        let paletteItems = ["Быстрый переход…", "Общий поиск…"]
        guard menu.items.filter({ !$0.isSeparatorItem }).map(\.title) == historyItems + paletteItems + expected.map(\.title),
              historyShortcut("Назад", key: "["), historyShortcut("Вперёд", key: "]"),
              menu.items.filter(\.isSeparatorItem).count == 3,
              let searchShortcut = menu.item(withTitle: "Общий поиск…"),
              searchShortcut.keyEquivalent.lowercased() == "f",
              searchShortcut.keyEquivalentModifierMask.contains([.command, .shift]) else {
            throw ReleaseSmokeModel.Failure.check("navigation_items")
        }
        for section in expected where section != .overview {
            try route(section)
            let _ = try await wait("navigation_" + section.rawValue) { model.section == section ? true : nil }
        }
        try shortcut("1", code: 18, window: window)
        let _ = try await wait("overview_keyboard") {
            model.section == .overview && ReleaseSmokeModel.overviewShowsOnlyPublic(model) ? true : nil
        }
        try await observe("overview-wide-light", "layout-overview-row:" + second)
        try await checkMacOSRhythm(window, row: second)

        window.setContentSize(NSSize(width: 930, height: 580))
        let _ = try await wait("standard_size") { window.contentView?.bounds.width == 930 ? true : nil }
        try await capture(window, name: "overview-standard-light")
        try await exercisePalette(model: model, window: window)
        try route(.overview)
        let _ = try await wait("before_private_open") { model.section == .overview ? true : nil }
        window.setContentSize(NSSize(width: 1120, height: 740))
        try await press("sidebar-personal", window: window)
        let _ = try await wait("private_open") { model.section == .personal ? true : nil }
        try route(.focus)
        let _ = try await wait("private_cleared_by_menu") {
            model.section == .focus && ReleaseSmokeModel.layoutPersonalCleared(model) ? true : nil
        }
        try await observe("focus-wide-light", ReleaseSmokeModel.usabilityFocusText)
        try await checkAligned(window, names: [
            "layout-focus-filters", "layout-focus-title:Просрочено", ReleaseSmokeModel.usabilityFocusText,
        ], step: "focus_text_alignment")

        try shortcut("3", code: 20, window: window)
        let _ = try await wait("transfer_keyboard") { model.section == .transfer ? true : nil }
        try shortcut("2", code: 19, window: window)
        let _ = try await wait("settings_keyboard") { model.section == .settings ? true : nil }
        try await waitForKeySmokeWindow(window, step: "workspace_key_before_preferences")
        try shortcut(",", code: 43, window: window)
        let preferences = try await wait("preferences_keyboard") {
            NSApp.windows.first { $0 !== window && $0.isVisible && $0.isKeyWindow }
        }
        preferences.close()
        window.makeKeyAndOrderFront(nil)

        window.close()
        try route(.overview)
        let reopened = try await wait("menu_reopens_workspace") {
            NSApp.windows.first { $0.isVisible && ["Обзор", "Orbit"].contains($0.title) }
        }
        reopened.setContentSize(NSSize(width: 690, height: 690))
        model.appearance = .dark
        let _ = try await wait("narrow_dark") {
            guard let width = reopened.contentView?.bounds.width, width <= 720,
                  reopened.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua else {
                return nil as Bool?
            }
            return true
        }
        try await checkRendered(reopened, step: "narrow-overview", label: "layout-overview-row:" + second)
        try await checkSidebarGeometry(reopened)
        try await checkMacOSRhythm(reopened, row: second)
        try await capture(reopened, name: "overview-narrow-dark")

        try route(.focus)
        try await checkRendered(reopened, step: "narrow-focus", label: ReleaseSmokeModel.usabilityFocusText)
        try await checkAligned(reopened, names: ["layout-focus-filters", "layout-focus-title:Просрочено",
                                                ReleaseSmokeModel.usabilityFocusText], step: "focus_narrow_alignment")
        try await capture(reopened, name: "focus-narrow-dark")
        reopened.setContentSize(NSSize(width: 680, height: 440))
        let _ = try await wait("minimum_size") { reopened.contentView?.bounds.height == 440 ? true : nil }
        try await checkSidebarGeometry(reopened, reveal: false)
        try await capture(reopened, name: "sidebar-minimum-dark")
        try route(.inbox)
        reopened.setContentSize(NSSize(width: 690, height: 690))
        let compactDetail = try await wait("narrow_inbox_pane") {
            if self.visibleLabel("inbox-back", window: reopened) != nil { return true }
            return self.visibleLabel("inbox-row:" + second, window: reopened) != nil ? false : nil
        }
        if compactDetail { try await press("inbox-back", window: reopened) }
        try await checkRendered(reopened, step: "narrow-inbox", label: "inbox-row:" + second)
        try await press("inbox-row:" + second, window: reopened)
        let editor = try await wait("menu_save_editor") { findTextEditor(reopened.contentView, text: second) }
        guard reopened.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("menu_save_focus") }
        let edited = "Обсудить макеты с командой и записать решения до обеда"
        try await selectAllText(in: reopened)
        try key(edited, code: 0, window: reopened)
        let _ = try await wait("menu_save_enabled") { model.canSaveInboxEntry ? true : nil }
        try shortcut("n", code: 45, window: reopened)
        let otherWindow = try await wait("inbox_save_other_window") {
            NSApp.windows.first { $0.title == "Быстрая запись" && $0.isKeyWindow && $0.isVisible }
        }
        let _ = try await wait("save_command_is_disabled_elsewhere") {
            guard !model.workspaceIsKey, let command = saveCommand(), !command.isEnabled else { return nil as Bool? }
            return true
        }
        try key("s", code: 1, modifiers: .command, window: otherWindow)
        try await Task.sleep(for: .milliseconds(150))
        guard ReleaseSmokeModel.usabilityHasDraft(model, edited) else {
            throw ReleaseSmokeModel.Failure.check("save_in_background")
        }
        otherWindow.close()
        reopened.makeKeyAndOrderFront(nil)
        do {
            let _ = try await wait("inbox_save_command_available") {
                reopened.isKeyWindow && model.canSaveFocusedInboxEntry && saveCommand()?.isEnabled == true ? true : nil
            }
            guard reopened.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("menu_save_return_focus") }
            try key("s", code: 1, modifiers: .command, window: reopened)

            let _ = try await wait("menu_save_success") { ReleaseSmokeModel.layoutSelection(model) == edited ? true : nil }
        } catch {
            let diagnostics = [
                ReleaseSmokeModel.layoutDiagnostics(model),
                "windowKey=\(reopened.isKeyWindow), tracked=\(model.workspaceIsKey), canNavigate=\(model.canNavigateWorkspace)",
                "canSave=\(model.canSaveInboxEntry), menuEnabled=\(saveCommand()?.isEnabled.description ?? "absent")",
            ]
            try? diagnostics.joined(separator: "\n").write(to: root.appendingPathComponent("accessibility.txt"),
                                                            atomically: true, encoding: .utf8)
            throw error
        }
        guard await ReleaseSmokeModel.layoutSaved(model, body: edited) else {
            throw ReleaseSmokeModel.Failure.check("menu_save_persisted")
        }
        try await press("inbox-back", window: reopened)
        try await press("inbox-row:" + first, window: reopened)
        let _ = try await wait("attachment_switch_away") {
            ReleaseSmokeModel.layoutSelection(model) == first ? true : nil
        }
        try await press("inbox-back", window: reopened)
        try await press("inbox-row:" + edited, window: reopened)
        let _ = try await wait("attachment_switch_back") {
            ReleaseSmokeModel.layoutSelection(model) == edited &&
            ReleaseSmokeModel.layoutAttachmentsReady(model, filename: filename) ? true : nil
        }
        try await checkRendered(reopened, step: "attachment_after_edit", label: filename)
        try await capture(reopened, name: "inbox-narrow-dark")
        return ["menu": "public+shortcuts+reopens", "privacy": "cleared", "text": "aligned", "save": "command",
                "size": "wide+standard+narrow", "theme": "light+dark", "palette": "search+arrows+return+escape",
                "attachments": "loaded+isolated"]
    }

    private func exercisePalette(model: WorkspaceModel, window: NSWindow) async throws {
        try shortcut("k", code: 40, window: window)
        let sheet = try await wait("palette_focus") {
            guard let sheet = window.attachedSheet, sheet.firstResponder is NSTextView,
                  nativeLabel("palette-selected:Обзор", window: sheet) != nil else { return nil as NSWindow? }
            return sheet
        }
        try key("\u{f701}", code: 125, window: sheet)
        let _ = try await wait("palette_moves_down") { nativeLabel("palette-selected:Входящие", window: sheet) }
        try key("\u{f700}", code: 126, window: sheet)
        let _ = try await wait("palette_moves_up") { nativeLabel("palette-selected:Обзор", window: sheet) }
        guard let menu = NSApp.mainMenu?.item(withTitle: "Переход")?.submenu,
              menu.indexOfItem(withTitle: "Входящие") >= 0 else {
            throw ReleaseSmokeModel.Failure.check("palette_navigation_menu")
        }
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Входящие"))
        try key("k", code: 40, modifiers: .command, window: sheet)
        try await Task.sleep(for: .milliseconds(200))
        guard model.section == .overview, window.attachedSheet === sheet, !model.canNavigateWorkspace else {
            throw ReleaseSmokeModel.Failure.check("palette_blocks_menu")
        }
        try key("проект", code: 0, window: sheet)
        let _ = try await wait("palette_filter_typed") {
            (sheet.firstResponder as? NSTextView)?.string == "проект" ? true : nil
        }
        try await capture(window, name: "command-palette-search")
        do {
            let _ = try await wait("palette_filter") {
                nativeLabel("palette-selected:Проекты", window: sheet) != nil &&
                nativeLabel("palette-row:Личное", window: sheet) == nil ? true : nil
            }
        } catch {
            try? accessibilityStrings(sheet).filter { $0.hasPrefix("palette-") }.joined(separator: "\n").write(
                to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
            )
            throw error
        }
        try key("\r", code: 36, window: sheet)
        let _ = try await wait("palette_navigates") {
            model.section == .projects && window.attachedSheet == nil ? true : nil
        }
        try shortcut("k", code: 40, window: window)
        let reopened = try await wait("palette_reopened") { window.attachedSheet }
        try key("\u{1b}", code: 53, window: reopened)
        let _ = try await wait("palette_escape") {
            window.attachedSheet == nil && model.section == .projects ? true : nil
        }
    }

    private func saveCommand() -> NSMenuItem? {
        for item in NSApp.mainMenu?.items ?? [] {
            item.submenu?.update()
            if let command = item.submenu?.item(withTitle: "Сохранить"), command.keyEquivalent == "s" {
                return command
            }
        }
        return nil
    }

    func navigationMenu() -> NSMenu? {
        let menu = NSApp.mainMenu?.item(withTitle: "Переход")?.submenu
        menu?.update()
        return menu
    }

    func route(_ section: WorkspaceSection) throws {
        guard let menu = navigationMenu() else { throw ReleaseSmokeModel.Failure.check("navigation_menu_missing") }
        let index = menu.indexOfItem(withTitle: section.title)
        guard index >= 0, let item = menu.item(at: index), item.isEnabled, item.action != nil else {
            throw ReleaseSmokeModel.Failure.check("menu_item_" + section.rawValue)
        }
        menu.performActionForItem(at: index)
    }

    func checkMacOSRhythm(_ window: NSWindow, row: String) async throws {
        try await checkAligned(window, names: ["layout-overview-title", "layout-overview-date",
                                              "layout-overview-heading:Требуют внимания"],
                               step: "overview_header_alignment")
        try await checkAligned(window, names: [
            "layout-overview-heading:Расписание", "layout-overview-heading:Проекты с риском",
            "layout-overview-heading:Последние записи",
            "layout-overview-row:" + row,
        ], step: "overview_text_alignment")
        let _: Bool = try await wait("overview_adaptive_columns") {
            guard let content = window.contentView,
                  let left = nativeLabel("layout-overview-heading:Требуют внимания", window: window),
                  let right = nativeLabel("layout-overview-heading:Расписание", window: window) else { return nil }
            let l = left.convert(left.bounds, to: content)
            let r = right.convert(right.bounds, to: content)
            let fits = content.bounds.width >= 1100 ? r.minX > l.maxX : abs(l.minX - r.minX) <= 2
            return fits ? true : nil
        }
        try await checkAligned(window, names: [
            "sidebar-text:overview", "sidebar-text:inbox", "sidebar-text:settings", "sidebar-text:personal",
        ], step: "sidebar_text_alignment")
    }

    private func checkAligned(_ window: NSWindow, names: [String], step: String) async throws {
        let _: Bool = try await wait(step) {
            guard let content = window.contentView else { return nil }
            let frames = names.compactMap { name -> NSRect? in
                guard let label = nativeLabel(name, window: window) else { return nil }
                return label.convert(label.bounds, to: content)
            }
            guard frames.count == names.count, let first = frames.first,
                  frames.allSatisfy({ frame in
                      frame.width > 0 && frame.height > 0 && frame.minX >= 0 &&
                      frame.maxX <= content.bounds.maxX + 1 && abs(frame.minX - first.minX) <= 2
                  }) else { return nil }
            return true
        }
    }

    private func usability(model: WorkspaceModel, window: NSWindow, files: URL,
                           observe: ReleaseSmokeModel.Observe) async throws -> [String: String] {
        model.appearance = .light
        try await checkRendered(window, step: "empty_priority", label: "overview-empty-priorities")
        try await observe("overview-empty-light", "overview-empty-recent")
        try await checkRendered(window, step: "first_entry", label: "overview-create")
        model.section = .inbox
        _ = try await ReleaseSmokeModel.layoutSeed(model, files: files, usability: true, observe: observe)

        let entered = "Подготовить план релиза"
        let other = "Обсудить макеты с командой"
        try await captureNote(entered, from: window, model: model)
        try await captureNote(other, from: window, model: model)
        try shortcut("1", code: 18, window: window)
        try await checkRendered(window, step: "filled_recent", label: "overview-recent:" + entered)
        try await observe("overview-filled-light", "overview-priority:" + ReleaseSmokeModel.usabilityFocusText)
        let _ = try await wait("public_overview") { ReleaseSmokeModel.overviewShowsOnlyPublic(model) ? true : nil }
        try await revealRow("overview-recent:" + entered, window: window)
        try await planningClick("overview-recent:" + entered, window: window)
        let _ = try await wait("overview_opens_target") {
            model.section == .inbox && ReleaseSmokeModel.layoutSelection(model) == entered ? true : nil
        }

        let search = try await wait("inbox_filter") { filterField(window.contentView) }
        guard window.makeFirstResponder(search), let filterEditor = window.firstResponder as? NSTextView else {
            throw ReleaseSmokeModel.Failure.check("filter_focus")
        }
        try key("релиза", code: 0, window: window)
        let _ = try await wait("local_filter") {
            filterEditor.string == "релиза" && nativeLabel("inbox-row:" + entered, window: window) != nil &&
            nativeLabel("inbox-row:" + other, window: window) == nil ? true : nil
        }
        try await capture(window, name: "inbox-filtered")
        let editor = try await wait("usability_editor") { findTextEditor(window.contentView, text: entered) }
        guard window.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("usability_editor_focus") }
        try await selectAllText(in: window)
        let edited = "Подготовить план релиза к пятнице"
        try key(edited, code: 0, window: window)
        let _ = try await wait("usability_draft") { ReleaseSmokeModel.usabilityHasDraft(model, edited) ? true : nil }
        try await planningClick("inbox-return", window: window)
        let _ = try await wait("overview_back_preserves_draft") {
            model.section == .overview && ReleaseSmokeModel.usabilityHasDraft(model, edited) ? true : nil
        }
        try await checkRendered(window, step: "return_target", label: "overview-recent:" + entered)
        try await revealRow("overview-recent:" + entered, window: window)
        try await planningClick("overview-recent:" + entered, window: window)
        let _ = try await wait("same_entry_retains_draft") {
            model.section == .inbox && model.canSaveInboxEntry && ReleaseSmokeModel.usabilityHasDraft(model, edited) ? true : nil
        }
        try await planningClick("Сохранить", window: window)
        try await observe("inbox-saved", "Изменения сохранены")
        guard await ReleaseSmokeModel.layoutSaved(model, body: edited) else {
            throw ReleaseSmokeModel.Failure.check("usability_saved")
        }

        try await planningClick("inbox-return", window: window)
        let _ = try await wait("overview_before_resize") { model.section == .overview ? true : nil }
        window.setContentSize(NSSize(width: 680, height: 440))
        model.appearance = .dark
        let _ = try await wait("usability_narrow_dark") {
            guard let width = window.contentView?.bounds.width, width <= 720,
                  window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua else { return nil as Bool? }
            return true
        }
        try await observe("overview-narrow-dark", "overview-priority:" + ReleaseSmokeModel.usabilityFocusText)
        model.smokeAccessibility = true
        window.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        try await observe("overview-contrast", "design:standard:true:true")
        return ["overview": "empty+filled+public", "capture": "keyboard", "navigation": "record+return",
                "filter": "local", "draft": "retained+saved", "theme": "light+dark+contrast", "size": "wide+narrow"]
    }

    private func smartInput(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        let task = "**Задача** #Сол @Солотов 2028-06-10 в 10:30"
        let note = "**Обычная запись**"
        let quick = try await openMarkdownQuickEntry(from: window)
        try await waitForKeySmokeWindow(quick, step: "smart_input_focus")
        quick.setContentSize(NSSize(width: 700, height: 425))
        try await applySmartInput(task, in: quick, model: model, capturePreview: true)
        try await press("quick-entry-clear", window: quick)
        _ = try await wait("smart_input_cleared") { visibleLabel("quick-entry-apply", window: quick) }
        try await press("quick-entry-apply", window: quick)
        _ = try await wait("smart_input_reapplied") { visibleLabel("quick-entry-clear", window: quick) }

        let editor = try await wait("smart_input_editor") { findTextEditor(quick.contentView, text: task) }
        guard quick.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("smart_input_refocus") }
        try await selectAllText(in: quick)
        try key(note, code: 0, window: quick)
        _ = try await wait("smart_input_stale_removed") {
            ReleaseSmokeModel.quickCanSave(model, text: note) &&
                visibleLabel("quick-entry-suggestion", window: quick) == nil &&
                visibleLabel("quick-entry-clear", window: quick) == nil ? true : nil
        }
        try await submitSmartInput(note, in: quick, model: model)
        try await waitForWorkspaceKey(window, step: "smart_input_return")
        let second = try await openMarkdownQuickEntry(from: window)
        try await waitForKeySmokeWindow(second, step: "smart_input_second_focus")
        try await applySmartInput(task, in: second, model: model)
        try await submitSmartInput(task, in: second, model: model)
        try await capture(window, name: "smart-input-saved")
        return ["draft": "apply+clear+edit", "saved": "inbox+action",
                "timeZone": TimeZone.autoupdatingCurrent.identifier]
    }

    private func applySmartInput(_ text: String, in quick: NSWindow, model: WorkspaceModel,
                                 capturePreview: Bool = false) async throws {
        try key(text, code: 0, window: quick)
        _ = try await wait("smart_input_suggestion") {
            ReleaseSmokeModel.quickCanSave(model, text: text) &&
                visibleLabel("quick-entry-suggestion", window: quick) != nil ? true : nil
        }
        if capturePreview { try await capture(quick, name: "smart-input-preview") }
        try await press("quick-entry-apply", window: quick)
        _ = try await wait("smart_input_applied") { visibleLabel("quick-entry-clear", window: quick) }
    }

    private func submitSmartInput(_ text: String, in quick: NSWindow, model: WorkspaceModel) async throws {
        try await waitForKeySmokeWindow(quick, step: "smart_input_submit_focus")
        try key("\r", code: 36, modifiers: .command, window: quick)
        _ = try await wait("smart_input_saved") {
            !quick.isVisible && ReleaseSmokeModel.layoutSelection(model) == text ? true : nil
        }
    }

    private func captureNote(_ text: String, from window: NSWindow, model: WorkspaceModel) async throws {
        try shortcut("n", code: 45, window: window)
        let quick = try await wait("usability_quick_focus") {
            NSApp.windows.first { $0.isVisible && $0.title == "Быстрая запись" && $0.firstResponder is NSTextView }
        }
        try key(text, code: 0, window: quick)
        let _ = try await wait("usability_quick_text") {
            (quick.firstResponder as? NSTextView)?.string == text && ReleaseSmokeModel.quickCanSave(model, text: text)
                ? true : nil
        }
        try await capture(quick, name: "quick-entry-" + (text.contains("релиза") ? "first" : "second"))
        try await saveKeyboardDraft(text, in: quick, model: model)
        let _ = try await wait("usability_quick_save") {
            !quick.isVisible && ReleaseSmokeModel.layoutSelection(model) == text ? true : nil
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func saveKeyboardDraft(_ text: String, in quick: NSWindow, model: WorkspaceModel) async throws {
        try await waitForKeySmokeWindow(quick, step: "quick_key_before_save")
        _ = try await wait("quick_ready_before_save") {
            guard NSApp.isActive, quick.isKeyWindow,
                  (quick.firstResponder as? NSTextView)?.string == text,
                  ReleaseSmokeModel.quickCanSave(model, text: text) else { return nil as Bool? }
            return true
        }
        try key("\r", code: 36, modifiers: .command, window: quick)
    }

    func waitForKeySmokeWindow(_ window: NSWindow, step: String) async throws {
        // A foreground app switch can land between sheet dismissal and ⌘Return.
        // Never redirect a key event away from a different active window.
        var nextActivation = ContinuousClock.now + .milliseconds(300)
        var attempts = 0
        _ = try await wait(step) { () -> Bool? in
            if NSApp.isActive, NSApp.keyWindow === window, window.isKeyWindow { return true }
            guard !NSApp.isActive, window.isVisible, !window.isMiniaturized,
                  window.canBecomeKey, window.attachedSheet == nil,
                  NSApp.modalWindow == nil || NSApp.modalWindow === window,
                  NSApp.keyWindow == nil || NSApp.keyWindow === window,
                  attempts < 2, ContinuousClock.now >= nextActivation else { return nil }
            attempts += 1
            nextActivation = ContinuousClock.now + .milliseconds(300)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return nil
        }
    }

    private func filterField(_ view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.placeholderString == "Найти запись" { return field }
        return view.subviews.lazy.compactMap { filterField($0) }.first
    }

    private func layout(model: WorkspaceModel, window: NSWindow, files: URL,
                        observe: ReleaseSmokeModel.Observe) async throws -> [String: String] {
        model.appearance = .light
        let native = TraceControlSurface.nativeAvailable ? "glass" : "standard"
        try await observe("wide-light", "design:" + native)
        let wide = window.contentView?.bounds.width ?? 0

        try shortcut("n", code: 45, window: window)
        let quick = try await wait("quick_default_focus") {
            NSApp.windows.first {
                $0.isVisible && $0.title == "Быстрая запись" && $0.firstResponder is NSTextView
            }
        }
        let input = "Synthetic keyboard capture"
        try await waitForKeySmokeWindow(quick, step: "quick_key_before_input")
        let editor = try await wait("quick_editor") { quick.firstResponder as? NSTextView }
        try key(input, code: 0, window: quick)
        let _ = try await wait("quick_keyboard_text") { editor.string == input ? true : nil }
        try await capture(quick, name: "quick-entry-light")
        try await saveKeyboardDraft(input, in: quick, model: model)
        let _ = try await wait("quick_keyboard_save") {
            !quick.isVisible && ReleaseSmokeModel.layoutSelection(model) == input ? true : nil
        }

        window.makeKeyAndOrderFront(nil)
        try await waitForWorkspaceKey(window, step: "inbox_key_after_quick_save")
        let inboxEditor = try await wait("inbox_editor") {
            findTextEditor(window.contentView, text: input)
        }
        guard window.makeFirstResponder(inboxEditor), window.firstResponder === inboxEditor else {
            throw ReleaseSmokeModel.Failure.check("inbox_focus")
        }
        try await selectAllText(in: window)
        let edited = "Synthetic keyboard edit persisted"
        try key(edited, code: 0, window: window)
        let _ = try await wait("inbox_keyboard_text") { inboxEditor.string == edited ? true : nil }
        let _ = try await wait("inbox_edit_ready") { model.canSaveInboxEntry ? true : nil }
        try await press("Сохранить", window: window)
        do {
            let _ = try await wait("inbox_save") {
                ReleaseSmokeModel.layoutSelection(model) == edited ? true : nil
            }
        } catch {
            try? await capture(window, name: "failed-inbox-save")
            try? ReleaseSmokeModel.layoutDiagnostics(model).write(
                to: root.appendingPathComponent("accessibility.txt"), atomically: true, encoding: .utf8
            )
            throw error
        }
        guard await ReleaseSmokeModel.layoutSaved(model, body: edited) else {
            throw ReleaseSmokeModel.Failure.check("inbox_edit_reloaded")
        }
        try await capture(window, name: "inbox-edited")

        let _ = try await ReleaseSmokeModel.layoutSeed(model, files: files, observe: observe)
        model.section = .focus
        try await observe("focus-filled", ReleaseSmokeModel.layoutFocusText)

        try shortcut("2", code: 19, window: window)
        let _ = try await wait("settings_keyboard") { model.section == .settings ? true : nil }
        try await observe("settings-light", "Оформление")
        try shortcut("1", code: 18, window: window)
        let _ = try await wait("overview_keyboard") { model.section == .overview ? true : nil }

        window.setContentSize(NSSize(width: 680, height: 440))
        let _ = try await wait("narrow_window") {
            guard let width = window.contentView?.bounds.width, width <= 720, wide - width >= 350 else { return nil as Bool? }
            return true
        }
        model.appearance = .dark
        let _ = try await wait("dark_appearance") {
            window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? true : nil
        }
        try await see("workspace-menu", in: window)
        try await checkSidebarGeometry(window)
        try await observe("narrow-dark", "design:" + native)
        model.smokeAccessibility = true
        window.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        try await observe("contrast-opaque", "design:standard:true:true")
        window.appearance = nil
        model.smokeAccessibility = false

        model.section = .people
        try await observe("narrow-long-person", ReleaseSmokeModel.layoutLongTitle)
        try await checkSidebarGeometry(window)
        model.section = .inbox
        try await observe("inbox-narrow", "Сохранить")
        ReleaseSmokeModel.layoutOpenPersonal(model)
        let _ = try await wait("personal_before_close") { model.section == .personal ? true : nil }
        window.performClose(nil)
        let _ = try await wait("personal_cleared_on_close") {
            !window.isVisible && ReleaseSmokeModel.layoutPersonalCleared(model) ? true : nil
        }

        return ["privacy": "closed-and-cleared", "native": native, "sidebar": "nonoverlapping", "injected": "standard:true:true", "focus": "quick+inbox",
                "keyboard": "capture+edit+settings+return", "save": "native-button", "size": "wide+narrow", "theme": "light+dark"]
    }

    func findTextEditor(_ view: NSView?, text: String) -> NSTextView? {
        guard let view else { return nil }
        if let editor = view as? NSTextView, editor.string == text, editor.isEditable { return editor }
        return view.subviews.lazy.compactMap { findTextEditor($0, text: text) }.first
    }

    func nativeLabel(_ text: String, window: NSWindow) -> SmokeRenderedLabel? {
        func find(_ view: NSView) -> SmokeRenderedLabel? {
            if let label = view as? SmokeRenderedLabel, label.text == text,
               !label.isHiddenOrHasHiddenAncestor {
                return label
            }
            // Avoid re-evaluating the first non-nil subtree at each nesting level.
            for child in view.subviews {
                if let label = find(child) { return label }
            }
            return nil
        }
        if (text.hasPrefix("workspace-") || (isProductScenario || ["patch20", "workspace-design", "daily-workspace", "glass-workspace"].contains(fixture.phase))),
           let frame = window.contentView?.superview {
            return find(frame)
        }
        return window.contentView.flatMap(find)
    }

    private func checkSidebarGeometry(_ window: NSWindow, reveal: Bool = true) async throws {
        // This scenario measures the explicitly expanded panel at minimum width.
        if visibleLabel("workspace-menu", window: window) != nil {
            try await toggleSidebarShortcut(window)
            _ = try await sidebarWidth(window, visible: true)
        }
        let personal = try await wait("sidebar_private_row") { nativeLabel("sidebar-personal", window: window) }
        if reveal { personal.scrollToVisible(personal.bounds) }
        try await Task.sleep(for: .milliseconds(200))
        let _ = try await wait("sidebar_rows_fit") {
            guard let personal = nativeLabel("sidebar-personal", window: window),
                  let settings = nativeLabel("sidebar-settings", window: window), let content = window.contentView else {
                return nil as Bool?
            }
            let privateRect = personal.convert(personal.bounds, to: content)
            let settingsRect = settings.convert(settings.bounds, to: content)
            guard !personal.visibleRect.isEmpty, !settings.visibleRect.isEmpty,
                  personal.visibleRect.height >= personal.bounds.height - 1,
                  settings.visibleRect.height >= settings.bounds.height - 1,
                  content.bounds.contains(privateRect), content.bounds.contains(settingsRect),
                  !privateRect.intersects(settingsRect) else { return nil }
            return true
        }
    }

    func press(_ text: String, window: NSWindow, trailing: Bool = false) async throws {
        let label = try await wait("native_button_placement:" + text) {
            guard let label = nativeLabel(text, window: window), !label.visibleRect.isEmpty else {
                return nil as SmokeRenderedLabel?
            }
            return label
        }
        // A Form picker spans the entire row, with its popup at the trailing edge.
        let x = trailing ? label.bounds.maxX - 14 : label.bounds.midX
        let location = label.convert(NSPoint(x: x, y: label.bounds.midY), to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw ReleaseSmokeModel.Failure.check("mouse_event")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }

    func shortcut(_ value: String, code: UInt16, window: NSWindow) throws {
        let event = try keyEvent(value, code: code, modifiers: .command, window: window)
        guard NSApp.mainMenu?.performKeyEquivalent(with: event) == true else {
            throw ReleaseSmokeModel.Failure.check("shortcut_" + value)
        }
    }

    // AppKit sends editing commands through the key window, while a plain
    // character can reach an inactive editor. Never replace a partial selection.
    func selectAllText(in window: NSWindow) async throws {
        try await waitForKeySmokeWindow(window, step: "select_all_key_window")
        let editor = try await wait("select_all_active_editor") {
            guard NSApp.isActive, NSApp.keyWindow === window, window.isKeyWindow,
                  let editor = window.firstResponder as? NSTextView, editor.isEditable else {
                return nil as NSTextView?
            }
            return editor
        }
        let range = NSRange(location: 0, length: editor.string.utf16.count)
        try key("a", code: 0, modifiers: .command, window: window)
        _ = try await wait("select_all_entire_editor") {
            window.firstResponder === editor && editor.selectedRange() == range ? true : nil
        }
    }

    func key(_ value: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [],
                     window: NSWindow) throws {
        let event = try keyEvent(value, code: code, modifiers: modifiers, window: window)
        keyboard.send(event)
    }

    private func keyEvent(_ value: String, code: UInt16, modifiers: NSEvent.ModifierFlags,
                          window: NSWindow) throws -> NSEvent {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, characters: value,
                                         charactersIgnoringModifiers: value, isARepeat: false, keyCode: code) else {
            throw ReleaseSmokeModel.Failure.check("key_event")
        }
        return event
    }

    func wait<T>(_ step: String, _ value: () -> T?) async throws -> T {
        let until = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < until {
            if let result = value() { return result }
            try await Task.sleep(for: .milliseconds(45))
        }
        throw ReleaseSmokeModel.Failure.check(step)
    }

    func checkRendered(_ window: NSWindow, step: String, label: String) async throws {
        let _ = try await wait("render_" + step) {
            accessibilityStrings(window, reveal: label).contains(where: { $0.contains(label) }) ? true : nil
        }
    }

    private func accessibilityStrings(_ window: NSWindow, reveal: String? = nil) -> [String] {
        var work: [Any] = [window]
        if let view = window.contentView { work.append(view) }
        var seen = Set<ObjectIdentifier>()
        var labels: [String] = []
        while let node = work.popLast(), seen.count < 2000 {
            guard let item = node as? any NSAccessibilityProtocol,
                  seen.insert(ObjectIdentifier(item)).inserted else { continue }
            labels.append(contentsOf: [item.accessibilityLabel(), item.accessibilityTitle(),
                                      item.accessibilityValue() as? String].compactMap { $0 })
            work.append(contentsOf: item.accessibilityChildren() ?? [])
            if let view = item as? NSView {
                work.append(contentsOf: view.subviews)
                if let label = view as? SmokeRenderedLabel, label.window === window,
                   !label.isHiddenOrHasHiddenAncestor {
                    if label.visibleRect.isEmpty, let reveal, label.text.contains(reveal) {
                        label.scrollToVisible(label.bounds)
                    }
                    if !label.visibleRect.isEmpty { labels.append(label.text) }
                }
            }
        }
        return labels
    }

    private func bitmap(_ window: NSWindow) throws -> NSBitmapImageRep {
        guard let content = window.contentView,
              let view = (isProductScenario || ["layout", "usability", "macos-layout", "adaptive-workspace", "shared-search", "patch20", "workspace-design", "daily-workspace", "glass-workspace"].contains(fixture.phase)) ? content.superview ?? window.contentView : window.contentView,
              view.window === window,
              let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw ReleaseSmokeModel.Failure.check("capture")
        }
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: image)
        }
        return image
    }

    func capture(_ window: NSWindow, name: String) async throws {
        if fixture.phase == "glass-workspace", name == "glass-menu" {
            guard NSApp.windows.contains(where: {
                $0.isVisible && visibleLabel("workspace-menu-panel", window: $0) != nil
            }) else { throw ReleaseSmokeModel.Failure.check("menu_missing_at_capture") }
        } else if (isProductScenario || ["planning-tools", "daily-workspace", "glass-workspace"].contains(fixture.phase)), !name.hasPrefix("failed-") {
            try await waitForPlanningKey(window, step: "capture_key:" + name)
        }
        let image: NSBitmapImageRep
        #if compiler(>=5.10)
        if (isProductScenario || ["source", "destination", "layout", "usability", "macos-layout", "reminders", "focus-markdown", "adaptive-workspace", "shared-search", "patch20", "workspace-design", "smart-input", "project-summary", "work-tools", "planning-tools", "daily-workspace", "glass-workspace", "schema-upgrade"].contains(fixture.phase)), #available(macOS 14.4, *) {
            try await Task.sleep(for: .milliseconds(480))
            let target = fixture.phase == "growth" ? window.sheetParent ?? window : window
            image = NSBitmapImageRep(cgImage: try await captureOwnWindow(target, name: name))
        } else {
            image = try bitmap(window)
        }
        #else
        image = try bitmap(window)
        #endif
        guard let data = image.representation(using: .png, properties: [:]) else {
            throw ReleaseSmokeModel.Failure.check("png_" + name)
        }
        try data.write(to: root.appendingPathComponent(name + ".png"), options: .atomic)
    }
    #if compiler(>=5.10)
    @available(macOS 14.4, *)
    private func captureOwnWindow(_ window: NSWindow, name: String) async throws -> CGImage {
        // A newly presented or resized sheet may not yet be available to ScreenCaptureKit.
        // Retry only the read, never the clicks or writes leading up to it.
        let started = ContinuousClock.now
        for attempt in 0..<SmokeWindowCapture.attempts {
            try Task.checkCancellation()
            do {
                return try await captureWindowFrame(window)
            } catch let error as ReleaseSmokeModel.Failure {
                throw error
            } catch {
                let issue = error as NSError
                let step = "capture_\(name)_\(issue.domain)_\(issue.code)"
                guard SmokeWindowCapture.shouldRetry(issue, attempt: attempt, elapsed: started.duration(to: .now)) else {
                    guard SmokeWindowCapture.canRenderLocally(issue) else {
                        throw ReleaseSmokeModel.Failure.check(step)
                    }
                    FileHandle.standardError.write(Data((step + "_AppKit\n").utf8))
                    return try renderOwnedWindows(window, name: name)
                }
                FileHandle.standardError.write(Data((step + "\n").utf8))
                try await Task.sleep(for: .milliseconds(350))
            }
        }
        throw ReleaseSmokeModel.Failure.check("capture_" + name)
    }

    // AppKit renders only this test process's visible window hierarchy. Sheets and popovers
    // have their own views, so caching the parent alone would omit the UI under test.
    private func renderOwnedWindows(_ window: NSWindow, name: String) throws -> CGImage {
        let frame = window.frame
        let scale = window.backingScaleFactor
        guard window.isVisible, !window.isMiniaturized, !frame.isEmpty,
              let context = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw ReleaseSmokeModel.Failure.check("render_window_" + name) }
        context.scaleBy(x: scale, y: scale)
        var drawn = Set<ObjectIdentifier>()
        func draw(_ item: NSWindow) throws {
            guard item.isVisible, item.frame.intersects(frame), drawn.insert(ObjectIdentifier(item)).inserted else { return }
            item.displayIfNeeded()
            guard let content = item.contentView, let view = content.superview ?? item.contentView,
                  view.window === item, !view.bounds.isEmpty,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { throw ReleaseSmokeModel.Failure.check("render_view_" + name) }
            item.effectiveAppearance.performAsCurrentDrawingAppearance {
                view.cacheDisplay(in: view.bounds, to: rep)
            }
            guard let image = rep.cgImage else { throw ReleaseSmokeModel.Failure.check("render_image_" + name) }
            context.draw(image, in: item.frame.offsetBy(dx: -frame.minX, dy: -frame.minY))
            for child in item.childWindows ?? [] { try draw(child) }
            if let sheet = item.attachedSheet { try draw(sheet) }
        }
        try draw(window)
        if name == "glass-menu", let menu = NSApp.windows.first(where: {
            $0.isVisible && visibleLabel("workspace-menu-panel", window: $0) != nil
        }) { try draw(menu) }
        guard let result = context.makeImage() else { throw ReleaseSmokeModel.Failure.check("render_" + name) }
        return result
    }

    @available(macOS 14.4, *)
    private func captureWindowFrame(_ window: NSWindow) async throws -> CGImage {
        let content = try await SCShareableContent.currentProcess
        let process = ProcessInfo.processInfo.processIdentifier
        let identifier = CGWindowID(window.windowNumber)
        guard let own = content.windows.first(where: {
            $0.windowID == identifier && $0.owningApplication?.processID == process
        }) else { throw ReleaseSmokeModel.Failure.check("owned_window_capture") }
        let filter = SCContentFilter(desktopIndependentWindow: own)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(window.frame.width * window.backingScaleFactor)
        configuration.height = Int(window.frame.height * window.backingScaleFactor)
        configuration.showsCursor = false
        if (isProductScenario || ["reminders", "focus-markdown", "adaptive-workspace", "shared-search", "patch20", "workspace-design", "daily-workspace", "glass-workspace", "schema-upgrade"].contains(fixture.phase)) {
            configuration.includeChildWindows = true
        }
        configuration.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }
    #endif

}

// Shared in-process UI interactions for signed smoke scenarios.
@MainActor
extension ReleaseSmokeHarness {
    private func checkWorkspaceKeyTransfer(_ window: NSWindow) async throws {
        try await waitForWorkspaceKey(window, step: "workspace_key_before_panel")
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 220, height: 90),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.orderOut(nil) }
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        _ = try await wait("workspace_key_lost") {
            window.isVisible && !window.isKeyWindow && panel.isVisible && panel.isKeyWindow &&
                NSApp.keyWindow === panel ? true : nil
        }
        var recovery = WorkspaceKeyRecovery()
        guard !workspaceHasKey(window, recovery: &recovery), recovery.attempts == 0,
              panel.isKeyWindow, NSApp.keyWindow === panel, !window.isKeyWindow else {
            throw ReleaseSmokeModel.Failure.check("workspace_panel_retains_key")
        }
    }

    struct WorkspaceKeyRecovery {
        var attempts = 0
        var nextAttempt: ContinuousClock.Instant?
    }

    func waitForWorkspaceKey(_ window: NSWindow, step: String) async throws {
        var recovery = WorkspaceKeyRecovery()
        _ = try await wait(step) { workspaceHasKey(window, recovery: &recovery) ? true : nil }
    }

    func waitForPlanningKey(_ window: NSWindow, step: String) async throws {
        guard let parent = window.sheetParent else {
            try await waitForWorkspaceKey(window, step: step)
            return
        }
        var recovery = WorkspaceKeyRecovery()
        _ = try await wait(step) { workspaceHasKey(window, recovery: &recovery, attachedTo: parent) ? true : nil }
    }

    private func hasOtherWorkspaceWindow(_ window: NSWindow, excluding parent: NSWindow? = nil) -> Bool {
        NSApp.windows.contains {
            $0 !== window && $0 !== parent && $0.isVisible && ($0.canBecomeKey || $0.canBecomeMain || $0.isSheet)
        }
    }

    func workspaceHasKey(_ window: NSWindow, recovery: inout WorkspaceKeyRecovery,
                                 attachedTo parent: NSWindow? = nil) -> Bool {
        if let parent {
            guard parent.isVisible, !parent.isMiniaturized, parent.attachedSheet === window,
                  !parent.sheets.contains(where: { $0 !== window }) else { return false }
        }
        guard window.isVisible, !window.isMiniaturized, window.canBecomeKey,
              window.sheetParent === parent, window.attachedSheet == nil, NSApp.modalWindow == nil,
              NSApp.keyWindow == nil || NSApp.keyWindow === window,
              !hasOtherWorkspaceWindow(window, excluding: parent) else { return false }
        if NSApp.isActive && window.isKeyWindow && NSApp.keyWindow === window { return true }
        guard recovery.attempts < 2 else { return false }
        // Let AppKit finish the focus transfer before requesting activation.
        let now = ContinuousClock.now
        guard let nextAttempt = recovery.nextAttempt else {
            recovery.nextAttempt = now + .milliseconds(300)
            return false
        }
        guard now >= nextAttempt else { return false }
        recovery.attempts += 1
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
        recovery.nextAttempt = ContinuousClock.now + .milliseconds(300)
        return false
    }

    func sidebarWidth(_ window: NSWindow, visible: Bool, reference: CGFloat? = nil) async throws -> CGFloat {
        let titles = visible ? ["Скрыть боковую панель", "Hide Sidebar"] : ["Показать боковую панель", "Show Sidebar"]
        let stage = visible ? "open" : "closed"
        var previousToggle: NSRect?
        let width = try await wait("workspace_sidebar_geometry_" + stage) { () -> CGFloat? in
            let previous = previousToggle
            previousToggle = nil
            guard let content = window.contentView, let detail = visibleLabel("workspace-detail", window: window),
                  let toggle = visibleLabel("workspace-sidebar-toggle", window: window),
                  toggle.visibleRect.contains(NSPoint(x: toggle.bounds.midX, y: toggle.bounds.midY)),
                  (visibleLabel("sidebar-overview", window: window) != nil) == visible,
                  (visibleLabel("sidebar-settings", window: window) != nil) == visible else { return nil }
            let frame = detail.convert(detail.bounds, to: content)
            let inset = frame.minX - content.bounds.minX
            guard visible ? inset >= 190 : abs(inset) <= 2 else { return nil }
            if let reference {
                guard visible ? abs(frame.width - reference) <= 2 : frame.width >= reference + 190 else { return nil }
            }
            let toggleFrame = toggle.convert(toggle.bounds, to: nil)
            previousToggle = toggleFrame
            return previous == toggleFrame ? frame.width : nil
        }
        var recovery = WorkspaceKeyRecovery()
        _ = try await wait("workspace_sidebar_menu_" + stage) { () -> Bool? in
            guard workspaceHasKey(window, recovery: &recovery) else { return nil }
            let items = sidebarCommands().filter {
                $0.keyEquivalent == "s" &&
                    $0.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == [.command, .control]
            }
            guard items.count == 1, titles.contains(items[0].title), items[0].isEnabled else { return nil }
            return true
        }
        return width
    }

    private func sidebarCommands() -> [NSMenuItem] {
        (NSApp.mainMenu?.items ?? []).compactMap(\.submenu).flatMap { menu in
            menu.update()
            return menu.items.filter { $0.keyEquivalent.lowercased() == "s" || $0.title.contains("боковую панель") }
        }
    }

    func sourceEditor(_ view: NSView?, containing text: String) -> NSTextView? {
        guard let view else { return nil }
        if let editor = view as? NSTextView, editor.isEditable, !editor.isFieldEditor, editor.string.contains(text) {
            return editor
        }
        return view.subviews.lazy.compactMap { sourceEditor($0, containing: text) }.first
    }

    func searchTools(_ query: String, marker: String, in window: NSWindow) async throws {
        try await press(marker, window: window)
        let field = try await wait(marker + "_focus") {
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, editor.isEditable,
                  editor.string.isEmpty else { return nil as NSTextView? }
            return editor
        }
        try key(query, code: 0, window: window)
        _ = try await wait(marker + "_value") { field.string == query ? true : nil }
    }

    func adaptiveAppearance(_ appearance: TraceAppearance, model: WorkspaceModel, window: NSWindow) async throws {
        model.appearance = appearance
        let expected: NSAppearance.Name = appearance == .dark ? .darkAqua : .aqua
        _ = try await wait("adaptive_appearance") {
            window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == expected ? true : nil
        }
    }

    func visibleLabel(_ text: String, window: NSWindow) -> SmokeRenderedLabel? {
        guard let label = nativeLabel(text, window: window), !label.visibleRect.isEmpty else { return nil }
        return label
    }
}

@MainActor
extension ReleaseSmokeHarness {
    func workTools(model: WorkspaceModel, window: NSWindow, files: URL) async throws -> [String: String] {
        try await adaptiveAppearance(.light, model: model, window: window)
        try await checkProjectMaterials(window, model: model, files: files)
        try await checkPlanner(window, model: model)
        try await checkQuickTemplate(window, model: model)
        try await checkCalendarExport(window, files: files)
        return ["materials": "blockers+report+agenda+edit+preview+meeting",
                "planner": "week+undated+overdue+workload+move", "template": "append", "calendar": "day+month"]
    }

    func toolsID(_ index: Int) -> String {
        String(format: "23000000-0000-4000-8000-%012d", index)
    }

    func checkProjectMaterials(_ window: NSWindow, model: WorkspaceModel, files: URL) async throws {
        try await planningClick("sidebar-projects", window: window)
        _ = try await wait("project_directory_visible") {
            model.section == .projects && visibleLabel("directory-search", window: window) != nil &&
                nativeLabel("layout-overview-title", window: window) == nil ? true : nil
        }
        try await planningClick("directory-row:Атлас", window: window)
        try await press("project-materials", window: window)
        let sheet = try await wait("materials_sheet") { window.attachedSheet }
        try await press("materials-blockers", window: sheet)
        _ = try await wait("materials_blockers_loaded") {
            guard self.visibleLabel("materials-row:" + self.toolsID(329), window: sheet) != nil,
                  self.visibleLabel("materials-row:" + self.toolsID(320), window: sheet) == nil else { return nil as Bool? }
            return true
        }
        try await press("materials-all", window: sheet)
        _ = try await wait("materials_blocker_selection") { self.visibleLabel("materials-selected:3", window: sheet) }
        try await press("materials-compose", window: sheet)
        _ = try await wait("materials_blockers_text") {
            guard let editor = sourceEditor(sheet.contentView, containing: "## Риски"),
                  editor.string.contains("Получить смету"), editor.string.contains("Задержка поставки"),
                  !editor.string.contains("Проверить макеты") else { return nil as NSTextView? }
            return editor
        }
        try await press("materials-report", window: sheet)
        _ = try await wait("materials_report_ready") { self.visibleLabel("materials-days", window: sheet) }
        try await press("materials-all", window: sheet)
        _ = try await wait("materials_report_selection") { self.visibleLabel("materials-selected:8", window: sheet) }
        try await press("materials-compose", window: sheet)
        _ = try await wait("materials_report_text") {
            guard let editor = sourceEditor(sheet.contentView, containing: "# Отчёт за"),
                  editor.string.contains("Согласовать сценарий"), editor.string.contains("Собрать отзывы"),
                  !editor.string.contains("TRACE-23-PRIVATE-SYNTHETIC") else { return nil as NSTextView? }
            return editor
        }
        try await press("materials-agenda", window: sheet)
        _ = try await wait("materials_agenda_ready") { self.visibleLabel("materials-days", window: sheet) == nil ? true : nil }
        try await press("materials-clear", window: sheet)
        _ = try await wait("materials_selection_cleared") { self.visibleLabel("materials-selected:0", window: sheet) }
        try await searchTools("Проверить макеты", marker: "materials-search", in: sheet)
        _ = try await wait("materials_search") {
            self.visibleLabel("materials-row:" + self.toolsID(320), window: sheet) != nil &&
            self.visibleLabel("materials-row:" + self.toolsID(329), window: sheet) == nil ? true : nil
        }
        try await press("materials-row:" + toolsID(320), window: sheet)
        _ = try await wait("materials_agenda_selection") { self.visibleLabel("materials-selected:1", window: sheet) }
        try await press("materials-compose", window: sheet)
        let editor = try await wait("materials_agenda_text") {
            guard let editor = sourceEditor(sheet.contentView, containing: "# Повестка встречи"),
                  editor.string.contains("Проверить макеты"), editor.string.contains("Анна Орлова"),
                  !editor.string.contains("Получить смету") else { return nil as NSTextView? }
            return editor
        }
        let addition = "\n\nСверить сроки"
        let text = editor.string + addition
        guard sheet.makeFirstResponder(editor), sheet.firstResponder === editor, editor.isEditable, !editor.isFieldEditor
        else { throw ReleaseSmokeModel.Failure.check("materials_focus") }
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.insertText(addition, replacementRange: editor.selectedRange())
        _ = try await wait("materials_edit") {
            sheet.firstResponder === editor && editor.string == text ? true : nil
        }
        try await previewMarkdown(id: "project-materials", text: "Сверить сроки", in: sheet)
        _ = try await wait("materials_preview_heading") {
            self.visibleLabel("Повестка встречи · Атлас", window: sheet)
        }
        let output = files.appendingPathComponent("agenda.md")
        ProjectMaterialsSmoke.destination = output
        defer { ProjectMaterialsSmoke.destination = nil }
        try await press("materials-save", window: sheet)
        _ = try await wait("materials_export") { (try? String(contentsOf: output, encoding: .utf8)) == text ? true : nil }
        ProjectMaterialsSmoke.destination = nil
        try await capture(sheet, name: "materials-light")
        try await press("materials-meeting", window: sheet)
        let meeting = try await wait("materials_meeting") {
            guard let meeting = window.attachedSheet, meeting !== sheet,
                  self.findTextEditor(meeting.contentView, text: text) != nil else { return nil as NSWindow? }
            return meeting
        }
        let body = try await wait("materials_meeting_text") { self.findTextEditor(meeting.contentView, text: text) }
        try await press("meeting-schedule", window: meeting)
        try await checkRendered(meeting, step: "scheduled_project_date", label: "meeting-date")
        try await checkRendered(meeting, step: "scheduled_project_time", label: "meeting-time")
        try await press("meeting-schedule", window: meeting)
        _ = try await wait("meeting_schedule_cleared") { self.visibleLabel("meeting-date", window: meeting) == nil ? true : nil }
        guard meeting.makeFirstResponder(body), meeting.firstResponder === body, body.isEditable, !body.isFieldEditor
        else { throw ReleaseSmokeModel.Failure.check("meeting_focus") }
        try await selectAllText(in: meeting)
        try key("\u{7f}", code: 51, window: meeting)
        _ = try await wait("meeting_cleared") { body.string.isEmpty && meeting.firstResponder === body ? true : nil }
        try await press("meeting-cancel", window: meeting)
        _ = try await wait("materials_meeting_closed") { window.attachedSheet == nil && window.isKeyWindow ? true : nil }
    }

    func checkPlanner(_ window: NSWindow, model: WorkspaceModel) async throws {
        try await press("sidebar-planner", window: window)
        let first = "planner-select:" + toolsID(320)
        let second = "planner-select:" + toolsID(321)
        try await searchTools("Атлас", marker: "planner-search", in: window)
        try await planningClick("planner-undated", window: window)
        _ = try await wait("planner_undated") {
            guard self.visibleLabel("planner-select:" + self.toolsID(324), window: window) != nil,
                  self.visibleLabel("planner-select:" + self.toolsID(100), window: window) == nil else { return nil as Bool? }
            return true
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        calendar.firstWeekday = 2
        guard let current = calendar.dateInterval(of: .weekOfYear, for: Date()) else {
            throw ReleaseSmokeModel.Failure.check("planner_week_interval")
        }
        let start = "planner-week-start:\(Int(current.start.timeIntervalSince1970))"
        let next = "planner-week-start:\(Int(current.end.timeIntervalSince1970))"
        _ = try await wait("planner_current_week") { self.visibleLabel(start, window: window) }
        try await planningClick("planner-next", window: window)
        _ = try await wait("planner_next_week") { self.visibleLabel(next, window: window) }
        try await planningClick("planner-previous", window: window)
        _ = try await wait("planner_previous_week") { self.visibleLabel(start, window: window) }
        try await planningClick("planner-overdue", window: window)
        _ = try await wait("planner_overdue") {
            self.visibleLabel(first, window: window) != nil && self.visibleLabel(second, window: window) != nil ? true : nil
        }
        try await capture(window, name: "planner-light")
        try await planningClick("planner-workload", window: window)
        _ = try await wait("planner_workload") {
            self.visibleLabel("planner-load:Анна Орлова", window: window) != nil &&
            self.visibleLabel("planner-load:Илья Ветров", window: window) != nil ? true : nil
        }
        try await adaptiveAppearance(.dark, model: model, window: window)
        try await capture(window, name: "workload-dark")
        try await planningClick("planner-workload", window: window)
        _ = try await wait("planner_rows_restored") { self.visibleLabel(first, window: window) }
        try await planningClick(first, window: window)
        _ = try await wait("planner_first_selected") { self.visibleLabel("planner-selected:1", window: window) }
        try await planningClick(second, window: window)
        _ = try await wait("planner_second_selected") { self.visibleLabel("planner-selected:2", window: window) }
        try await planningClick("planner-move", window: window)
        let sheet = try await wait("planner_confirmation") { window.attachedSheet }
        try await checkRendered(sheet, step: "planner_date", label: "planner-date")
        for index in [320, 321] {
            let marker = "planner-confirm-task:" + toolsID(index)
            _ = try await wait(marker) { self.visibleLabel(marker, window: sheet) }
        }
        try await press("planner-confirm", window: sheet)
        _ = try await wait("planner_batch_move") { self.visibleLabel("planner-result:2:0", window: window) }
        _ = try await wait("planner_moved") { self.visibleLabel("planner-empty", window: window) }
    }

    func checkQuickTemplate(_ window: NSWindow, model: WorkspaceModel) async throws {
        let quick = try await openMarkdownQuickEntry(from: window)
        let prefix = "Тема встречи"
        _ = try await wait("template_editor_focus") {
            guard let editor = quick.firstResponder as? NSTextView, !editor.isFieldEditor, editor.isEditable,
                  editor.string.isEmpty else { return nil as NSTextView? }
            return editor
        }
        try key(prefix, code: 0, window: quick)
        _ = try await wait("template_original") { self.findTextEditor(quick.contentView, text: prefix) }
        try await press("quick-entry-templates", window: quick)
        let sheet = try await wait("template_library") { quick.attachedSheet }
        try await press("quick-entry-template-insert", window: sheet)
        let source = try await wait("template_appended") {
            guard quick.attachedSheet == nil, let editor = sourceEditor(quick.contentView, containing: "## Встреча 1:1"),
                  editor.string.hasPrefix(prefix + "\n\n"), !editor.string.contains("{{date}}"),
                  ReleaseSmokeModel.quickCanSave(model, text: editor.string) else { return nil as String? }
            return editor.string
        }
        try await submitSmartInput(source, in: quick, model: model)
        try await waitForWorkspaceKey(window, step: "template_return")
    }

    func checkCalendarExport(_ window: NSWindow, files: URL) async throws {
        try await press("sidebar-calendar", window: window)
        _ = try await wait("calendar_scheduled") { self.visibleLabel("calendar-entry:" + self.toolsID(330), window: window) }
        defer { CalendarExportSmoke.destination = nil }
        for period in ["day", "month"] {
            try await press("calendar-export", window: window)
            let sheet = try await wait("calendar_export_" + period) { window.attachedSheet }
            let url = files.appendingPathComponent(period + ".ics")
            CalendarExportSmoke.destination = url
            try await press("calendar-export-" + period, window: sheet)
            _ = try await wait("calendar_saved_" + period) {
                guard window.attachedSheet == nil, FileManager.default.fileExists(atPath: url.path) else {
                    return nil as SmokeRenderedLabel?
                }
                return self.visibleLabel("calendar-export-saved", window: window)
            }
            CalendarExportSmoke.destination = nil
        }
        try await capture(window, name: "calendar-export-dark")
    }

    func projectSummary(model: WorkspaceModel, window: NSWindow, files: URL) async throws -> [String: String] {
        struct Dates: Decodable {
            let due: Date
            let follow: Date
            let meeting: Date
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let dates = try decoder.decode(Dates.self, from: Data(contentsOf: files.appendingPathComponent("dates.json")))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "dd.MM.yyyy HH:mm"
        let taskID = UUID(uuidString: "23000000-0000-4000-8000-000000000320")!
        let meetingID = UUID(uuidString: "23000000-0000-4000-8000-000000000325")!
        let task = "project-summary-item:" + taskID.uuidString
        let meeting = "project-summary-meeting:" + meetingID.uuidString
        let labels = [
            "project-summary-action-count:3", "project-summary-waiting-count:2",
            "project-summary-overdue-count:2", "project-summary-owner:Анна Орлова",
            "project-summary-due:" + formatter.string(from: dates.due),
            "project-summary-follow-up:" + formatter.string(from: dates.follow),
            "project-summary-at:" + formatter.string(from: dates.meeting), task, meeting,
        ]
        try await adaptiveAppearance(.light, model: model, window: window)
        try await planningClick("sidebar-projects", window: window)
        _ = try await wait("project_directory_visible") {
            model.section == .projects && visibleLabel("directory-search", window: window) != nil &&
                nativeLabel("layout-overview-title", window: window) == nil ? true : nil
        }
        try await planningClick("directory-row:Атлас", window: window)
        for label in labels {
            try await checkRendered(window, step: label, label: label)
        }
        try await press("directory-row:Маяк", window: window)
        _ = try await wait("project_summary_empty") {
            guard self.visibleLabel("project-summary-empty", window: window) != nil,
                  self.visibleLabel("project-summary-no-meeting", window: window) != nil,
                  self.visibleLabel("project-summary-action-count:0", window: window) != nil,
                  self.visibleLabel(task, window: window) == nil, self.visibleLabel(meeting, window: window) == nil else {
                return nil as Bool?
            }
            return true
        }
        try await press("directory-row:Атлас", window: window)
        try await checkRendered(window, step: "project_summary_again", label: task)
        try await capture(window, name: "summary-wide-light")
        try await openSummaryRecord(task, id: taskID, body: "Проверить макеты", model: model, window: window)
        try await press("sidebar-projects", window: window)
        try await checkRendered(window, step: "project_summary_return", label: meeting)
        window.setContentSize(NSSize(width: 690, height: 740))
        try await adaptiveAppearance(.dark, model: model, window: window)
        _ = try await wait("project_summary_compact") {
            guard self.visibleLabel("directory-back", window: window) != nil,
                  self.visibleLabel("directory-row:Атлас", window: window) == nil else { return nil as Bool? }
            return self.visibleLabel(meeting, window: window) != nil ? true : nil
        }
        try await capture(window, name: "summary-compact-dark")
        try await openSummaryRecord(meeting, id: meetingID, body: "Обсудить запуск", model: model, window: window)
        try route(.projects)
        try await checkRendered(window, step: "project_summary_meeting_return", label: meeting)
        return ["projects": "atlas+empty+atlas", "records": "action+meeting", "layout": "wide-light+compact-dark"]
    }

    func openSummaryRecord(_ marker: String, id: UUID, body: String, model: WorkspaceModel,
                           window: NSWindow) async throws {
        try await press(marker, window: window)
        _ = try await wait("project_summary_editor:" + id.uuidString) {
            guard ReleaseSmokeModel.projectSummaryEntry(model, id: id) else { return nil as NSTextView? }
            return self.findTextEditor(window.contentView, text: body)
        }
    }

    func workspaceDesign(model: WorkspaceModel, window: NSWindow, files: URL) async throws -> [String: String] {
        let original = "Идеи для следующей версии"
        let draft = "Проверить черновик после изменения ширины"
        let day = try String(contentsOf: files.appendingPathComponent("day.txt"), encoding: .utf8)
        try await waitForWorkspaceKey(window, step: "workspace_key")
        try await adaptiveAppearance(.light, model: model, window: window)
        _ = try await wait("workspace_overview") {
            ReleaseSmokeModel.overviewShowsOnlyPublic(model) ? true : nil
        }
        try await capture(window, name: "overview-wide-light")
        try route(.inbox)
        try await press("inbox-row:" + original, window: window)
        let editor = try await wait("workspace_editor") { findTextEditor(window.contentView, text: original) }
        guard window.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("workspace_focus") }
        try await selectAllText(in: window)
        try key(draft, code: 0, window: window)
        _ = try await wait("workspace_draft") {
            ReleaseSmokeModel.usabilityHasDraft(model, draft) && editor.string == draft ? true : nil
        }

        var widths: [String: String] = [:]
        for (name, size, appearance) in [
            ("wide-light", NSSize(width: 1120, height: 740), TraceAppearance.light),
            ("medium-light", NSSize(width: 820, height: 580), TraceAppearance.light),
            ("compact-dark", NSSize(width: 680, height: 440), TraceAppearance.dark),
        ] {
            window.setContentSize(size)
            try await adaptiveAppearance(appearance, model: model, window: window)
            _ = try await wait("workspace_size_" + name) { window.contentView?.bounds.size == size ? true : nil }
            try await checkSidebarGeometry(window, reveal: false)
            let expanded = try await sidebarWidth(window, visible: true)
            let selection = NSRange(location: 6, length: 8)
            editor.setSelectedRange(selection)
            try await capture(window, name: "inbox-open-" + name)
            try await planningClick("workspace-sidebar-toggle", window: window)
            if name == "wide-light" {
                _ = try await wait("workspace_sidebar_clicked") {
                    visibleLabel("sidebar-overview", window: window) == nil ? true : nil
                }
                try await checkWorkspaceKeyTransfer(window)
                try await waitForWorkspaceKey(window, step: "workspace_key_restored")
            }
            let collapsed = try await sidebarWidth(window, visible: false, reference: expanded)
            if name == "medium-light" {
                _ = try await wait("workspace_editor_wide") { visibleLabel("inbox-row:" + original, window: window) }
            }
            try await capture(window, name: "inbox-closed-" + name)
            try await toggleSidebarShortcut(window)
            _ = try await sidebarWidth(window, visible: true, reference: expanded)
            try await toggleSidebarShortcut(window)
            _ = try await sidebarWidth(window, visible: false, reference: expanded)
            try await planningClick("workspace-sidebar-toggle", window: window)
            _ = try await sidebarWidth(window, visible: true, reference: expanded)
            if name == "medium-light" {
                _ = try await wait("workspace_editor_compact") { visibleLabel("inbox-back", window: window) }
            }
            guard model.section == .inbox, ReleaseSmokeModel.layoutSelection(model) == original,
                  ReleaseSmokeModel.usabilityHasDraft(model, draft),
                  findTextEditor(window.contentView, text: draft) === editor, editor.selectedRange() == selection else {
                throw ReleaseSmokeModel.Failure.check("workspace_editor_preserved_" + name)
            }
            widths[name] = "\(Int(expanded.rounded()))+\(Int(collapsed.rounded()))"
        }

        try await toggleSidebarShortcut(window)
        _ = try await sidebarWidth(window, visible: false)
        try route(.calendar)
        try await press("calendar-today", window: window)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let today = Date()
        guard let nextWeek = Calendar.current.date(byAdding: .day, value: 7, to: today) else {
            throw ReleaseSmokeModel.Failure.check("workspace_calendar_week")
        }
        try await press("calendar-next", window: window)
        try await checkRendered(window, step: "workspace_next_week", label: "calendar-day:" + formatter.string(from: nextWeek))
        try await press("calendar-prev", window: window)
        try await checkRendered(window, step: "workspace_previous_week", label: "calendar-day:" + formatter.string(from: today))
        try await press("calendar-period", window: window)
        try await press("calendar-day:" + day, window: window)
        for suffix in ["20", "21", "22"] {
            try await checkRendered(window, step: "workspace_calendar_" + suffix,
                                    label: "calendar-entry:20000000-0000-4000-8000-0000000000" + suffix)
        }
        let lastMeeting = try await wait("workspace_last_meeting") {
            nativeLabel("calendar-entry:20000000-0000-4000-8000-000000000022", window: window)
        }
        lastMeeting.scrollToVisible(lastMeeting.bounds)
        _ = try await wait("workspace_meeting_visible") {
            lastMeeting.visibleRect.height >= lastMeeting.bounds.height - 1 ? true : nil
        }
        _ = try await sidebarWidth(window, visible: false)
        try await capture(window, name: "calendar-closed-compact-dark")
        try await planningClick("workspace-sidebar-toggle", window: window)
        _ = try await sidebarWidth(window, visible: true)
        try await capture(window, name: "calendar-open-compact-dark")
        window.setContentSize(NSSize(width: 1120, height: 740))
        try await adaptiveAppearance(.light, model: model, window: window)
        try await capture(window, name: "calendar-open-wide-light")
        try await press("sidebar-settings", window: window)
        try await checkRendered(window, step: "workspace_settings", label: "settings-version")
        try await capture(window, name: "settings-wide-light")
        try await waitForWorkspaceKey(window, step: "workspace_transfer_key")
        try shortcut("3", code: 20, window: window)
        try await checkRendered(window, step: "workspace_transfer", label: "Экспорт базы…")
        try await capture(window, name: "transfer-wide-light")
        try route(.inbox)
        _ = try await wait("workspace_return_to_draft") {
            model.section == .inbox && ReleaseSmokeModel.usabilityHasDraft(model, draft)
                && findTextEditor(window.contentView, text: draft) != nil ? true : nil
        }
        widths["navigation"] = "menu+keyboard"
        widths["editor"] = "draft+selection"
        return widths
    }

    func toggleSidebarShortcut(_ window: NSWindow) async throws {
        try await waitForWorkspaceKey(window, step: "workspace_sidebar_key")
        let event = try keyEvent("s", code: 1, modifiers: [.command, .control], window: window)
        guard NSApp.mainMenu?.performKeyEquivalent(with: event) == true else {
            throw ReleaseSmokeModel.Failure.check("workspace_sidebar_shortcut")
        }
    }

    private func sidebarDiagnostics(_ window: NSWindow) -> [String] {
        guard let content = window.contentView else { return ["missing content view"] }
        var lines = ["content=\(content.bounds), key=\(window.isKeyWindow), active=\(NSApp.isActive)"]
        lines.append("keyWindowMatches=\(NSApp.keyWindow === window) otherWindow=\(hasOtherWorkspaceWindow(window))")
        lines.append("windowMin=\(window.minSize) contentMin=\(window.contentMinSize) fitting=\(content.fittingSize)")
        for name in ["workspace-sidebar-toggle", "workspace-detail", "sidebar-overview", "sidebar-settings"] {
            guard let label = nativeLabel(name, window: window) else {
                lines.append(name + " missing or hidden")
                continue
            }
            lines.append("\(name) frame=\(label.convert(label.bounds, to: content)) visible=\(label.visibleRect)")
        }
        var ancestor = nativeLabel("workspace-detail", window: window)?.superview
        while let view = ancestor {
            if let split = view as? NSSplitView, let controller = split.delegate as? NSSplitViewController {
                lines.append("split=\(split.frame) sidebarMinimum=\(controller.minimumThicknessForInlineSidebars)")
                for item in controller.splitViewItems {
                    lines.append("item=\(item.behavior.rawValue) collapse=\(item.collapseBehavior.rawValue) "
                                 + "min=\(item.minimumThickness) max=\(item.maximumThickness)")
                    if item.viewController.isViewLoaded {
                        let pane = item.viewController.view
                        lines.append("frame=\(pane.frame) fitting=\(pane.fittingSize) intrinsic=\(pane.intrinsicContentSize)")
                    }
                }
            }
            ancestor = view.superview
        }
        for item in sidebarCommands() {
            lines.append("menu=\(item.menu?.title ?? "") title=\(item.title) key=\(item.keyEquivalent) "
                         + "mask=\(item.keyEquivalentModifierMask.rawValue) enabled=\(item.isEnabled)")
        }
        return lines
    }

    func patch20(model: WorkspaceModel, window: NSWindow, files: URL) async throws -> [String: String] {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else {
            throw ReleaseSmokeModel.Failure.check("patch20_version")
        }
        let day = try String(contentsOf: files.appendingPathComponent("day.txt"), encoding: .utf8)
        let calendarRow = "calendar-entry:20000000-0000-4000-8000-000000000020"
        let person = "Марина Волкова"
        try await adaptiveAppearance(.light, model: model, window: window)
        try await press("sidebar-overview", window: window)
        _ = try await wait("patch20_overview") {
            ReleaseSmokeModel.overviewShowsOnlyPublic(model) ? true : nil
        }
        try await patch20Images("overview", model: model, window: window,
                                labels: ["overview-create", "overview-new-meeting", "overview-import"])
        try await press("overview-create", window: window)
        let quick = try await wait("patch20_quick_entry") {
            NSApp.windows.first {
                $0.isVisible && $0.title == "Быстрая запись" && $0.isKeyWindow && $0.firstResponder is NSTextView
            }
        }
        try key("\u{1b}", code: 53, window: quick)
        _ = try await wait("patch20_quick_dismissed") { !quick.isVisible ? true : nil }
        try await waitForWorkspaceKey(window, step: "patch20_quick_return")
        try await press("overview-new-meeting", window: window)
        try await dismissAdaptiveSheet(window, content: "meeting-time", cancel: "meeting-cancel")
        try await press("sidebar-overview", window: window)
        try await pickMenuOption("Импортировать саммари…", using: "overview-import", in: window)
        try await patch20Wizard(window, title: "Импорт саммари встречи", previewSummary: true)
        try await press("sidebar-settings", window: window)
        try await checkRendered(window, step: "patch20_settings", label: "settings-version")
        try await checkRendered(window, step: "patch20_version", label: "Версия \(version) · сборка \(build)")
        try await press("sidebar-calendar", window: window)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        guard let selected = formatter.date(from: day),
              let previous = Calendar.current.date(byAdding: .month, value: -1, to: selected),
              let following = Calendar.current.date(byAdding: .month, value: 1, to: selected) else {
            throw ReleaseSmokeModel.Failure.check("patch20_fixture_date")
        }
        try await press("calendar-prev", window: window)
        try await checkRendered(window, step: "patch20_prev", label: "calendar-day:" + formatter.string(from: previous))
        try await press("calendar-next", window: window)
        try await checkRendered(window, step: "patch20_next", label: "calendar-day:" + day)
        try await press("calendar-next", window: window)
        try await checkRendered(window, step: "patch20_following", label: "calendar-day:" + formatter.string(from: following))
        try await press("calendar-today", window: window)
        try await checkRendered(window, step: "patch20_today", label: "calendar-entry:20000000-0000-4000-8000-000000000023")
        try await press("calendar-day:" + day, window: window)
        try await patch20Images("calendar", model: model, window: window, labels: [calendarRow, "calendar-new"])
        let labels = accessibilityStrings(window)
        guard !labels.contains(where: { $0.contains("TRACE-20-PRIVATE-SYNTHETIC") || $0.hasSuffix("000000000025") }) else {
            throw ReleaseSmokeModel.Failure.check("patch20_private_meeting")
        }
        try await revealRow(calendarRow, window: window)
        try await planningClick(calendarRow, window: window)
        _ = try await wait("patch20_open_entry") {
            model.section == .inbox && ReleaseSmokeModel.layoutSelection(model) == "Обсуждение прототипа"
                ? true : nil
        }
        try await press("inbox-return-calendar", window: window)
        try await checkRendered(window, step: "patch20_return", label: calendarRow)
        try await revealRow("calendar-new", window: window)
        try await planningClick("calendar-new", window: window)
        let sheet = try await wait("patch20_meeting_sheet") { window.attachedSheet }
        try await checkRendered(sheet, step: "patch20_meeting_time", label: "meeting-time")
        try await checkRendered(sheet, step: "patch20_meeting_date", label: "meeting-date")
        let editor = try await wait("patch20_meeting_editor") {
            findTextEditor(sheet.contentView, text: "")
        }
        guard sheet.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("patch20_meeting_focus") }
        try key("Встреча по календарю", code: 0, window: sheet)
        _ = try await wait("patch20_meeting_typed") { editor.string == "Встреча по календарю" ? true : nil }
        try await pickMenuOption(person, using: "meeting-calendar-person", in: sheet, trailing: true)
        try await press("meeting-save", window: sheet)
        _ = try await wait("patch20_meeting_saved") { window.attachedSheet == nil && window.isKeyWindow ? true : nil }
        try await press("sidebar-transfer", window: window)
        try await patch20Images("transfer", model: model, window: window,
                                labels: ["Экспорт базы…", "Импорт базы…", "Импорт саммари…", "Импорт из Obsidian…"])
        try await press("Импорт саммари…", window: window)
        try await patch20Wizard(window, title: "Импорт саммари встречи")
        try await press("Импорт из Obsidian…", window: window)
        try await patch20Wizard(window, title: "Импорт из Obsidian")
        try await patch20Imports(model: model, files: files)
        return ["calendar": "months+day+open+return+create", "overview": "capture+meeting+import",
                "data": "start+export+inspect+summary+obsidian", "imports": "preview+stale+apply+repeat",
                "settings": "\(version) (\(build))", "layout": "wide+compact+light+dark"]
    }

    func patch20Images(_ section: String, model: WorkspaceModel, window: NSWindow, labels: [String]) async throws {
        for label in labels { try await checkRendered(window, step: section, label: label) }
        for size in ["wide", "compact"] {
            let width: CGFloat = size == "wide" ? 1120 : 690
            let height: CGFloat = size == "wide" ? 740 : 500
            window.setContentSize(NSSize(width: width, height: height))
            for appearance in [TraceAppearance.light, .dark] {
                try await adaptiveAppearance(appearance, model: model, window: window)
                let name = section + "-" + size + "-" + appearance.rawValue
                try await capture(window, name: name)
            }
        }
        window.setContentSize(NSSize(width: 1120, height: 740))
        try await adaptiveAppearance(.light, model: model, window: window)
        try await Task.sleep(for: .milliseconds(300))
    }

    var patch20SummarySource: String {
        "# Обсуждение выпуска\nУчастники: Марина Волкова\n## Поручения\n"
            + "- Марина: Сверить макеты\n- Я: Подготовить отчёт"
    }

    func patch20Wizard(_ window: NSWindow, title: String, previewSummary: Bool = false) async throws {
        let sheet = try await wait("patch20_wizard:" + title) { window.attachedSheet }
        try await checkRendered(sheet, step: "patch20_wizard_title", label: title)
        try await checkRendered(sheet, step: "patch20_wizard_preview", label: "Предпросмотр")
        if title == "Импорт саммари встречи" {
            try await checkRendered(sheet, step: "patch20_wizard_projects", label: "import-project")
        }
        if previewSummary {
            try await pickMenuOption("Маяк", using: "import-project", in: sheet, trailing: true)
            let editor = try await wait("patch20_summary_editor") {
                findTextEditor(sheet.contentView, text: "")
            }
            guard sheet.makeFirstResponder(editor) else {
                throw ReleaseSmokeModel.Failure.check("patch20_summary_focus")
            }
            try key(patch20SummarySource, code: 0, window: sheet)
            _ = try await wait("patch20_summary_source") { editor.string == patch20SummarySource ? true : nil }
            try await capture(window, name: "summary-wide-light")
            try await press("Предпросмотр", window: sheet)
            try await checkRendered(sheet, step: "patch20_summary_preview", label: "import-confirm")
            try await capture(window, name: "summary-preview-wide-light")
        } else if title == "Импорт из Obsidian" {
            try await capture(window, name: "obsidian-wide-light")
        }
        try await waitForKeySmokeWindow(sheet, step: "patch20_wizard_focus:" + title)
        try await press("import-cancel", window: sheet)
        _ = try await wait("patch20_wizard_close:" + title) { window.attachedSheet == nil ? true : nil }
        try await waitForKeySmokeWindow(window, step: "patch20_wizard_return:" + title)
    }

    func patch20Imports(model: WorkspaceModel, files: URL) async throws {
        guard case .connected(let health) = model.connection, health.profile == "test",
              let workspace = health.workspace, let database = health.database else {
            throw ReleaseSmokeModel.Failure.check("patch20_import_scope")
        }
        func request(_ fields: [String: Any], expecting status: String) async throws -> [String: Any] {
            var input = fields
            input["workspace"] = workspace.uuidString.lowercased()
            input["database"] = database
            let payload = try JSONSerialization.data(withJSONObject: input)
            let response: Data
            do {
                response = try await model.runImport(payload)
            } catch {
                let operation = fields["kind"] as? String ?? "unknown"
                let reason = (error as? CoreClientError).map { String(describing: $0) } ?? "transport"
                throw ReleaseSmokeModel.Failure.check("patch20_\(operation)_\(status)_\(reason)")
            }
            guard let reply = try JSONSerialization.jsonObject(with: response) as? [String: Any],
                  reply["status"] as? String == status else {
                throw ReleaseSmokeModel.Failure.check("patch20_import_" + (fields["kind"] as? String ?? "") + "_" + status)
            }
            return reply
        }
        let projects = try await request(["kind": "projects"], expecting: "preview")
        guard let list = projects["projects"] as? [[String: String]], let project = list.first,
              project["title"] == "Маяк", let id = project["id"] else {
            throw ReleaseSmokeModel.Failure.check("patch20_projects")
        }
        let source = patch20SummarySource
        var summary: [String: Any] = ["kind": "summary", "sourceId": "trace-test-20-summary",
                                      "project": id, "source": source, "private": false,
                                      "createMissing": false, "timeZone": "Europe/Moscow"]
        let preview = try await request(summary, expecting: "preview")
        guard let fingerprint = preview["fingerprint"] as? String,
              let lines = preview["lines"] as? [String],
              lines.contains(where: { $0.contains("Сверить макеты → Марина Волкова") }),
              lines.contains(where: { $0.contains("Подготовить отчёт → Я") }) else {
            throw ReleaseSmokeModel.Failure.check("patch20_summary_preview")
        }
        summary["fingerprint"] = fingerprint
        summary["source"] = source.replacingOccurrences(of: "Обсуждение выпуска", with: "Изменённый источник")
        _ = try await request(summary, expecting: "error")
        summary["source"] = source
        _ = try await request(summary, expecting: "applied")
        summary["fingerprint"] = nil
        _ = try await request(summary, expecting: "blocked")

        let vault = files.appendingPathComponent("Vault")
        var obsidian: [String: Any] = ["kind": "obsidian", "sourceId": "trace-test-20-vault",
                                       "vault": vault.path, "tasks": true, "attachments": true, "catalogs": true]
        let plan = try await request(obsidian, expecting: "preview")
        guard let approval = plan["fingerprint"] as? String, let vaultLines = plan["lines"] as? [String],
              vaultLines.contains(where: { $0.contains("Вложения · новых 1") }) else {
            throw ReleaseSmokeModel.Failure.check("patch20_vault_preview")
        }
        obsidian["fingerprint"] = approval
        let note = vault.appendingPathComponent("Work/Дневник/2025-02-01.md")
        let original = try Data(contentsOf: note)
        try (original + Data("\nИзменённый источник".utf8)).write(to: note)
        _ = try await request(obsidian, expecting: "error")
        try original.write(to: note)
        _ = try await request(obsidian, expecting: "applied")
        obsidian["fingerprint"] = nil
        _ = try await request(obsidian, expecting: "blocked")
    }

    func adaptiveWorkspace(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        let original = "Синтетическая запись для проверки адаптивного редактора"
        let updated = "**Синтетический черновик**"
        let row = "inbox-row:" + original

        try await adaptiveAppearance(.light, model: model, window: window)
        try route(.inbox)
        try await press(row, window: window)
        _ = try await wait("wide_inbox_has_both_panes") {
            guard self.visibleLabel(row, window: window) != nil,
                  self.visibleInboxSearch(window) != nil,
                  self.findTextEditor(window.contentView, text: original) != nil,
                  self.visibleLabel("inbox-back", window: window) == nil else { return nil as Bool? }
            return true
        }
        try await capture(window, name: "inbox-wide-light")
        try await adaptiveAppearance(.dark, model: model, window: window)
        try await capture(window, name: "inbox-wide-dark")

        let wideEditor = try await wait("wide_editor_can_be_focused") {
            self.findTextEditor(window.contentView, text: original)
        }
        guard window.makeFirstResponder(wideEditor) else {
            throw ReleaseSmokeModel.Failure.check("wide_editor_focus")
        }
        let selection = NSRange(location: 4, length: 9)
        wideEditor.setSelectedRange(selection)

        window.setContentSize(NSSize(width: 690, height: 500))
        let editor = try await wait("compact_inbox_has_editor_space") {
            guard let content = window.contentView, content.bounds.width <= 720,
                  let editor = self.findTextEditor(content, text: original),
                  editor.bounds.width >= 280,
                  self.visibleLabel(row, window: window) == nil,
                  self.visibleInboxSearch(window) == nil,
                  self.visibleLabel("inbox-back", window: window) != nil else { return nil as NSTextView? }
            return editor
        }
        guard editor === wideEditor, window.firstResponder === editor, editor.selectedRange() == selection else {
            throw ReleaseSmokeModel.Failure.check("resize_preserves_native_focus_and_selection")
        }
        try await capture(window, name: "inbox-compact-dark")
        try await adaptiveAppearance(.light, model: model, window: window)
        try await capture(window, name: "inbox-compact-light")

        guard window.makeFirstResponder(editor) else { throw ReleaseSmokeModel.Failure.check("compact_edit_focus") }
        try await selectAllText(in: window)
        try key(updated, code: 0, window: window)
        _ = try await wait("compact_edit_input") {
            ReleaseSmokeModel.usabilityHasDraft(model, updated) && editor.string == updated ? true : nil
        }
        try await checkInboxDraftGuard(model: model, window: window, row: row, original: original, updated: updated)
        try await waitForWorkspaceKey(window, step: "inbox_draft_guard_dismissed")
        try await see("inbox-back", in: window)
        try key("f", code: 3, modifiers: .command, window: window)
        let search = try await wait("cmd_f_returns_to_list_and_focuses_search") {
            guard let field = self.visibleInboxSearch(window),
                  let fieldEditor = field.currentEditor() as? NSTextView,
                  window.firstResponder === fieldEditor,
                  self.visibleLabel(row, window: window) != nil,
                  self.findTextEditor(window.contentView, text: updated) == nil else { return nil as NSTextField? }
            return field
        }
        try await checkPinnedSearch(search, row: row, window: window)
        try key("синтетический запрос без совпадений", code: 0, window: window)
        try await checkRendered(window, step: "inbox_filter_empty", label: "inbox-search-empty")
        guard visibleLabel(row, window: window) == nil,
              visibleInboxSearch(window) != nil,
              ReleaseSmokeModel.usabilityHasDraft(model, updated) else {
            throw ReleaseSmokeModel.Failure.check("empty_search_retains_draft")
        }
        try await capture(window, name: "inbox-empty-compact-light")
        try await press("inbox-search-clear", window: window)
        _ = try await wait("cleared_search_is_focused") {
            guard let field = self.visibleInboxSearch(window), let editor = field.currentEditor() as? NSTextView,
                  window.firstResponder === editor && editor.string.isEmpty else { return nil as Bool? }
            return true
        }
        try key("проверки адаптивного редактора", code: 0, window: window)
        _ = try await wait("unique_filtered_row") { self.visibleLabel(row, window: window) }
        try key("\r", code: 36, window: window)
        _ = try await wait("compact_reopened_unchanged_source") {
            self.findTextEditor(window.contentView, text: updated)
        }
        try await press("inbox-back", window: window)
        try await press(row, window: window)
        let reopened = try await wait("compact_back_button_preserves_source") {
            self.findTextEditor(window.contentView, text: updated)
        }
        guard window.makeFirstResponder(reopened) else {
            throw ReleaseSmokeModel.Failure.check("focus_editor_before_escape")
        }
        try key("\u{1b}", code: 53, window: window)
        _ = try await wait("compact_escape_returns_to_list") {
            self.visibleLabel(row, window: window)
        }
        try await press(row, window: window)
        _ = try await wait("compact_escape_preserves_source") {
            self.findTextEditor(window.contentView, text: updated)
        }
        try await press("Сохранить", window: window)
        try await checkRendered(window, step: "compact_save_result", label: "Изменения сохранены")

        try await adaptiveCards(model: model, window: window)
        return ["inbox": "pinned-search+empty+open+back+draft-guard+save",
                "cards": "person+project+personal+meeting", "actions": "edit+project-meeting+person-meeting-saved+inbox-save",
                "keyboard": "find+return+escape+resize-focus", "size": "wide+compact", "theme": "light+dark"]
    }

    func checkInboxDraftGuard(model: WorkspaceModel, window: NSWindow, row: String,
                              original: String, updated: String) async throws {
        try await press("inbox-back", window: window)
        try await press("inbox-row:Синтетическая строка для прокрутки 33", window: window)
        let alert = try await wait("changing_record_prompts_for_draft") {
            NSApp.windows.first { candidate in
                guard candidate.isVisible else { return false }
                let labels = self.accessibilityStrings(candidate)
                return labels.contains("Отбросить изменения") && labels.contains("Остаться")
            }
        }
        guard ReleaseSmokeModel.layoutSelection(model) == original,
              ReleaseSmokeModel.usabilityHasDraft(model, updated) else {
            throw ReleaseSmokeModel.Failure.check("record_switch_mutates_unsaved_draft")
        }
        try key("\u{1b}", code: 53, window: alert)
        _ = try await wait("cancel_record_switch_stays_on_list") {
            guard let row = self.visibleLabel(row, window: window),
                  !self.accessibilityStrings(alert).contains("Отбросить изменения") else { return nil as SmokeRenderedLabel? }
            return row
        }
        try await press(row, window: window)
        _ = try await wait("draft_survives_cancelled_record_switch") {
            self.findTextEditor(window.contentView, text: updated)
        }
    }

    func adaptiveCards(model: WorkspaceModel, window: NSWindow) async throws {
        let person = "Вымышленный специалист по подготовке испытаний адаптивного интерфейса"
        let project = "Синтетический проект по проверке адаптивных списков и карточек"
        let personal = "**Синтетическая личная заметка**"
        let personalRow = "personal-row:Синтетическая личная заметка"

        try await adaptiveAppearance(.dark, model: model, window: window)
        try route(.people)
        try await press("directory-row:" + person, window: window)
        try await checkRendered(window, step: "compact_long_person", label: person)
        _ = try await wait("compact_person_title_and_action") {
            guard let title = self.visibleLabel(person, window: window),
                  title.visibleRect.height >= title.bounds.height - 1,
                  self.visibleLabel("directory-edit", window: window) != nil,
                  self.visibleLabel("directory-row:" + person, window: window) == nil else { return nil as Bool? }
            return true
        }
        try await capture(window, name: "person-compact-dark")
        try await press("directory-edit", window: window)
        try await dismissAdaptiveSheet(window, content: "directory-save", cancel: "directory-cancel")
        try await press("directory-back", window: window)
        _ = try await wait("directory_returns_to_list") {
            self.visibleLabel("directory-row:" + person, window: window)
        }
        try await press("directory-row:" + person, window: window)
        try await press("directory-person-meeting", window: window)
        let personMeeting = try await wait("person_card_opens_1_to_1") { window.attachedSheet }
        try await checkRendered(personMeeting, step: "person_card_presets_1_to_1_contact",
                                label: "meeting-person-name:" + person)
        try await capture(window, name: "person-meeting-compact-dark")
        let meetingBody = "**Синтетический итог встречи один на один**"
        let editor = try await wait("person_card_1_to_1_body_editor") {
            guard let editor = personMeeting.firstResponder as? NSTextView,
                  editor.isEditable, !editor.isFieldEditor, editor.string.isEmpty else { return nil as NSTextView? }
            return editor
        }
        try key(meetingBody, code: 0, window: personMeeting)
        _ = try await wait("person_card_1_to_1_body_entered") { editor.string == meetingBody ? true : nil }
        try await press("meeting-save", window: personMeeting)
        _ = try await wait("person_card_1_to_1_saved") { window.attachedSheet == nil ? true : nil }
        try await checkRendered(window, step: "person_card_1_to_1_appears_in_agenda", label: meetingBody)

        window.setContentSize(NSSize(width: 1120, height: 740))
        try await adaptiveAppearance(.light, model: model, window: window)
        try route(.projects)
        try await press("directory-row:" + project, window: window)
        _ = try await wait("wide_project_title_and_action") {
            guard self.visibleLabel(project, window: window) != nil,
                  self.visibleLabel("directory-row:" + project, window: window) != nil else { return nil as SmokeRenderedLabel? }
            return self.visibleLabel("directory-project-meeting", window: window)
        }
        try await capture(window, name: "project-wide-light")
        window.setContentSize(NSSize(width: 690, height: 500))
        try await adaptiveAppearance(.dark, model: model, window: window)
        try await see("workspace-menu", in: window)
        try await see("directory-back", in: window)
        try await planningClick("directory-project-meeting", window: window)
        try await dismissAdaptiveSheet(window, content: "markdown-preview-meeting-body", cancel: "meeting-cancel")
        try await pickMenuOption("Синтетический второй собеседник", using: "meeting-person", in: window)
        try await checkRendered(window, step: "compact_empty_meeting_agenda", label: "meeting-agenda-empty")
        try await capture(window, name: "meeting-compact-dark")
        try await planningClick("meeting-create", window: window)
        try await dismissAdaptiveSheet(window, content: "markdown-preview-meeting-body", cancel: "meeting-cancel")

        if visibleLabel("workspace-menu", window: window) != nil {
            try await toggleSidebarShortcut(window)
            _ = try await sidebarWidth(window, visible: true)
        }
        try await press("sidebar-personal", window: window)
        try await press(personalRow, window: window)
        try await checkRendered(window, step: "compact_personal_markdown", label: "Синтетическая личная заметка")
        _ = try await wait("personal_renders_without_markdown_delimiters") {
            self.visibleLabel("Синтетическая личная заметка", window: window)
        }
        guard visibleLabel(personalRow, window: window) == nil else {
            throw ReleaseSmokeModel.Failure.check("compact_personal_detail_only")
        }
        try await capture(window, name: "personal-compact-dark")
        try await press("personal-edit", window: window)
        let sheet = try await wait("personal_editor_sheet") { window.attachedSheet }
        _ = try await wait("personal_markdown_source") { self.findTextEditor(sheet.contentView, text: personal) }
        try await dismissAdaptiveSheet(window, content: "markdown-preview-Текст личной записи", cancel: "personal-cancel")
        try await press("personal-back", window: window)
        _ = try await wait("personal_returns_to_list") { self.visibleLabel(personalRow, window: window) }
    }

    func dismissAdaptiveSheet(_ window: NSWindow, content: String, cancel: String) async throws {
        let sheet = try await planningSheet(window, first: content)
        try await checkRendered(sheet, step: "adaptive_action_sheet_content:" + content, label: content)
        if visibleLabel(cancel, window: sheet) != nil {
            try await planningClick(cancel, window: sheet)
        } else {
            try await waitForPlanningKey(sheet, step: "adaptive_escape_key:" + content)
            try key("\u{1b}", code: 53, window: sheet)
        }
        try await planningDismissed(window, step: "adaptive_sheet_dismissed:" + content)
    }

    func visibleInboxSearch(_ window: NSWindow) -> NSTextField? {
        guard let search = filterField(window.contentView), !search.isHiddenOrHasHiddenAncestor,
              !search.visibleRect.isEmpty else { return nil }
        return search
    }

    func checkPinnedSearch(_ search: NSTextField, row: String, window: NSWindow) async throws {
        let scroll = try await wait("inbox_rows_are_scrollable") {
            self.visibleLabel(row, window: window)?.enclosingScrollView
        }
        let clip = scroll.contentView
        let origin = clip.bounds.origin
        let fieldFrame = search.convert(search.bounds, to: nil)
        let rowListFrame = scroll.convert(scroll.bounds, to: nil)
        guard fieldFrame.minY >= rowListFrame.maxY - 1 else {
            throw ReleaseSmokeModel.Failure.check("inbox_search_above_rows")
        }
        clip.scroll(to: NSPoint(x: origin.x, y: origin.y + 440))
        scroll.reflectScrolledClipView(clip)
        _ = try await wait("inbox_search_stays_visible_while_rows_scroll") {
            guard abs(clip.bounds.origin.y - origin.y) > 80,
                  search.convert(search.bounds, to: nil) == fieldFrame,
                  search.visibleRect.height >= search.bounds.height - 1 else { return nil as Bool? }
            return true
        }
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
    }
}

extension ReleaseSmokeHarness {
    func sharedSearch(model: WorkspaceModel, window: NSWindow) async throws -> [String: String] {
        let original = "Синтетическая экспедиция %_ к дальнему полигону проверки общего поиска"
        let person = "Синтетическая экспедиция и вымышленный координатор дальнего полигона"
        let project = "Синтетическая экспедиция и вымышленный проект дальнего полигона"
        let draft = "Синтетический несохранённый черновик"

        try await adaptiveAppearance(.light, model: model, window: window)
        let palette = try await openLocalCommandPalette(window)
        try key("экспедиция", code: 0, window: palette)
        try await checkRendered(palette, step: "commands_keep_local_filter", label: "palette-commands-empty")
        try key("\u{1b}", code: 53, window: palette)
        _ = try await wait("local_command_palette_escape") { window.attachedSheet == nil ? true : nil }
        try await checkSharedSearchOffer(window)

        let sheet = try await openSharedSearch(window)
        try await replaceSharedQuery(#"тип:проект "экспедиция" -архив"#, sheet: sheet)
        guard let field = (sheet.firstResponder as? NSTextView)?.delegate as? NSTextField,
              field.focusRingType == .none else {
            throw ReleaseSmokeModel.Failure.check("shared_search_no_inner_focus_ring")
        }
        try await expectSharedSelection(3, sheet: sheet, step: "shared_pattern_selection")
        let patternRows = accessibilityStrings(sheet).filter { $0.hasPrefix("shared-search-row:") }
        guard Set(patternRows) == ["shared-search-row:" + sharedID(3)] else {
            throw ReleaseSmokeModel.Failure.check("shared_pattern_scope")
        }
        try await capture(window, name: "shared-pattern-light")
        try await replaceSharedQuery("экспедиция", sheet: sheet)
        let rows = Set([1, 2, 3, 8, 9].map { "shared-search-row:" + sharedID($0) })
        _ = try await wait("shared_exact_scope") {
            let labels = self.accessibilityStrings(sheet)
            return Set(labels.filter { $0.hasPrefix("shared-search-row:") }) == rows &&
                !labels.contains(where: { $0.contains("закрытый-синтетический-маркер") }) ? true : nil
        }
        try await checkRendered(sheet, step: "shared_person_type", label: "shared-search-type:" + sharedID(2) + ":person")
        try await checkRendered(sheet, step: "shared_project_type", label: "shared-search-type:" + sharedID(3) + ":project")
        let initial = try await wait("shared_selects_first") { selectedSharedRow(sheet) }
        try key("\u{f701}", code: 125, window: sheet)
        _ = try await wait("shared_arrow_down") {
            guard let row = selectedSharedRow(sheet), row != initial else { return nil as String? }
            return row
        }
        try key("\u{f700}", code: 126, window: sheet)
        _ = try await wait("shared_arrow_up") { selectedSharedRow(sheet) == initial ? true : nil }

        try await capture(window, name: "shared-wide-light")
        try await adaptiveAppearance(.dark, model: model, window: window)
        try await capture(window, name: "shared-wide-dark")
        window.setContentSize(NSSize(width: 690, height: 500))
        _ = try await wait("shared_compact_window") {
            guard let view = window.contentView,
                  view.bounds.width <= 720, sheet.frame.width <= window.frame.width,
                  sheet.firstResponder is NSTextView,
                  selectedSharedRow(sheet) == initial else { return nil as Bool? }
            return true
        }
        try await capture(window, name: "shared-compact-dark")
        try await adaptiveAppearance(.light, model: model, window: window)
        try await capture(window, name: "shared-compact-light")
        try await adaptiveAppearance(.dark, model: model, window: window)

        try await replaceSharedQuery("закрытый-синтетический-маркер", sheet: sheet)
        try await checkRendered(sheet, step: "shared_no_private_match", label: "shared-search-empty")
        try await capture(window, name: "shared-empty-compact-dark")

        try await replaceSharedQuery("постраничная-выдача", sheet: sheet)
        try await expectSharedSelection(100, sheet: sheet, step: "shared_first_page_selected")
        for _ in 0..<20 { try key("\u{f701}", code: 125, window: sheet) }
        try await checkRendered(sheet, step: "shared_continuation", label: "shared-search-more")
        try key("\r", code: 36, window: sheet)
        try await checkRendered(sheet, step: "shared_next_page_arrived", label: "shared-search-row:" + sharedID(120))
        if selectedSharedRow(sheet) != "shared-search-selected:" + sharedID(120) {
            try key("\u{f701}", code: 125, window: sheet)
        }
        try await expectSharedSelection(120, sheet: sheet, step: "shared_next_page_selected")

        try await replaceSharedQuery("координатор", sheet: sheet)
        try await replaceSharedQuery("%_", sheet: sheet)
        try await expectSharedSelection(1, sheet: sheet, step: "shared_latest_query_entry")
        try await checkRendered(sheet, step: "shared_entry_type", label: "shared-search-type:" + sharedID(1) + ":entry")
        try key("\r", code: 36, window: sheet)
        let editor = try await wait("shared_opens_unloaded_entry") {
            guard window.attachedSheet == nil, model.section == .inbox else { return nil as NSTextView? }
            return findTextEditor(window.contentView, text: original)
        }
        guard window.makeFirstResponder(editor) else {
            throw ReleaseSmokeModel.Failure.check("shared_entry_editor_focus")
        }
        try await selectAllText(in: window)
        try key(draft, code: 0, window: window)
        _ = try await wait("shared_entry_draft_changed") {
            ReleaseSmokeModel.usabilityHasDraft(model, draft) ? true : nil
        }

        let guarded = try await openSharedSearch(window)
        try await replaceSharedQuery("% отдельно", sheet: guarded)
        try await expectSharedSelection(8, sheet: guarded, step: "shared_other_entry_with_draft")
        try key("\r", code: 36, window: guarded)
        let alert = try await wait("shared_route_checks_draft") {
            NSApp.windows.first { candidate in
                guard candidate.isVisible else { return false }
                let labels = self.accessibilityStrings(candidate)
                return labels.contains("Отбросить правки") && labels.contains("Остаться")
            }
        }
        try key("\u{1b}", code: 53, window: alert)
        let retained = try await wait("shared_cancel_preserves_entry_draft") {
            guard model.section == .inbox, window.attachedSheet == nil,
                  ReleaseSmokeModel.usabilityHasDraft(model, draft) else { return nil as NSTextView? }
            return findTextEditor(window.contentView, text: draft)
        }
        guard window.makeFirstResponder(retained) else {
            throw ReleaseSmokeModel.Failure.check("shared_retained_draft_focus")
        }
        try await selectAllText(in: window)
        try key(original, code: 0, window: window)
        _ = try await wait("shared_restore_original_body") { retained.string == original ? true : nil }

        let people = try await openSharedSearch(window)
        try await replaceSharedQuery("координатор", sheet: people)
        try await expectSharedSelection(2, sheet: people, step: "shared_person_selected")
        try key("\r", code: 36, window: people)
        _ = try await wait("shared_opens_exact_person") {
            guard window.attachedSheet == nil, model.section == .people else { return nil as SmokeRenderedLabel? }
            return visibleLabel(person, window: window)
        }

        let projects = try await openSharedSearch(window)
        try await replaceSharedQuery("trace-193", sheet: projects)
        try await expectSharedSelection(3, sheet: projects, step: "shared_project_selected")
        try key("\r", code: 36, window: projects)
        _ = try await wait("shared_opens_exact_project") {
            guard window.attachedSheet == nil, model.section == .projects else { return nil as SmokeRenderedLabel? }
            return visibleLabel(project, window: window)
        }
        return ["commands": "local+escape", "keyboard": "shortcut+arrows+return", "scope": "shared-only",
                "handoff": "return-stays-local+down-return-preserves-query",
                "mouse": "offer+clear+refocus",
                "navigation": "entry+person+project+draft-guard", "query": "replacement+empty+more",
                "layout": "wide+compact+light+dark"]
    }

    func openLocalCommandPalette(_ window: NSWindow) async throws -> NSWindow {
        try shortcut("k", code: 40, window: window)
        return try await wait("local_command_palette") {
            guard let sheet = window.attachedSheet, sheet.firstResponder is NSTextView,
                  nativeLabel("palette-row:Обзор", window: sheet) != nil else { return nil as NSWindow? }
            return sheet
        }
    }

    func checkSharedSearchOffer(_ window: NSWindow) async throws {
        let phrase = "синтетическая экспедиция"
        let offer = try await openLocalCommandPalette(window)
        try key(phrase, code: 0, window: offer)
        try await checkRendered(offer, step: "shared_offer_no_commands", label: "palette-commands-empty")
        try await checkRendered(offer, step: "shared_offer_visible", label: "palette-search-phrase")
        try key("\r", code: 36, window: offer)
        // Allow SwiftUI to render a mode change and the normal search debounce to elapse.
        try await Task.sleep(for: .milliseconds(350))
        let labels = accessibilityStrings(offer)
        guard window.attachedSheet === offer, (offer.firstResponder as? NSTextView)?.string == phrase,
              labels.contains("command-palette"), labels.contains("palette-commands-empty"),
              labels.contains("palette-search-phrase"), !labels.contains("palette-search-phrase-selected"),
              !labels.contains(where: { $0.hasPrefix("shared-search") }) else {
            throw ReleaseSmokeModel.Failure.check("shared_offer_return_stays_local")
        }

        try key("\u{f701}", code: 125, window: offer)
        try await checkRendered(offer, step: "shared_offer_down_selects", label: "palette-search-phrase-selected")
        try key("\r", code: 36, window: offer)
        let shared = try await wait("shared_offer_preserves_query") {
            guard let sheet = window.attachedSheet, (sheet.firstResponder as? NSTextView)?.string == phrase,
                  nativeLabel("shared-search", window: sheet) != nil,
                  accessibilityStrings(sheet).contains("shared-search-query:" + phrase) else { return nil as NSWindow? }
            return sheet
        }
        try await checkRendered(shared, step: "shared_offer_query_finds_entry", label: "shared-search-row:" + sharedID(1))
        try key("\u{1b}", code: 53, window: shared)
        _ = try await wait("shared_offer_escape") { window.attachedSheet == nil ? true : nil }

        let mousePalette = try await openLocalCommandPalette(window)
        try key(phrase, code: 0, window: mousePalette)
        try await checkRendered(mousePalette, step: "shared_offer_before_clear", label: "palette-search-phrase")
        try await press("palette-clear", window: mousePalette)
        _ = try await wait("shared_offer_command_clear_refocus") {
            guard window.attachedSheet === mousePalette,
                  (mousePalette.firstResponder as? NSTextView)?.string.isEmpty == true,
                  nativeLabel("palette-row:Обзор", window: mousePalette) != nil,
                  nativeLabel("palette-search-phrase", window: mousePalette) == nil else { return nil as Bool? }
            return true
        }
        try key(phrase, code: 0, window: mousePalette)
        try await press("palette-search-phrase", window: mousePalette)
        let mouseShared = try await wait("shared_offer_mouse_preserves_query") {
            guard let sheet = window.attachedSheet, (sheet.firstResponder as? NSTextView)?.string == phrase,
                  nativeLabel("shared-search", window: sheet) != nil,
                  accessibilityStrings(sheet).contains("shared-search-query:" + phrase) else { return nil as NSWindow? }
            return sheet
        }
        try await checkRendered(mouseShared, step: "shared_offer_mouse_finds_entry", label: "shared-search-row:" + sharedID(1))
        try await press("shared-search-clear", window: mouseShared)
        _ = try await wait("shared_offer_search_clear_refocus") {
            let labels = accessibilityStrings(mouseShared)
            guard window.attachedSheet === mouseShared,
                  (mouseShared.firstResponder as? NSTextView)?.string.isEmpty == true,
                  labels.contains("shared-search-query:"),
                  !labels.contains(where: { $0.hasPrefix("shared-search-row:") }) else { return nil as Bool? }
            return true
        }
        try key("%_", code: 0, window: mouseShared)
        try await expectSharedSelection(1, sheet: mouseShared, step: "shared_offer_typing_after_clear")
        try key("\u{1b}", code: 53, window: mouseShared)
        _ = try await wait("shared_offer_mouse_escape") { window.attachedSheet == nil ? true : nil }
    }

    func sharedID(_ index: Int) -> String {
        "19000000-0000-0000-0000-" + String(format: "%012d", index)
    }

    func selectedSharedRow(_ sheet: NSWindow) -> String? {
        accessibilityStrings(sheet).first { $0.hasPrefix("shared-search-selected:") }
    }

    func openSharedSearch(_ window: NSWindow) async throws -> NSWindow {
        try key("f", code: 3, modifiers: [.command, .shift], window: window)
        return try await wait("shared_search_focus") {
            guard let sheet = window.attachedSheet, sheet.firstResponder is NSTextView,
                  nativeLabel("shared-search", window: sheet) != nil else { return nil as NSWindow? }
            return sheet
        }
    }

    func replaceSharedQuery(_ query: String, sheet: NSWindow) async throws {
        try await selectAllText(in: sheet)
        try key(query, code: 0, window: sheet)
        _ = try await wait("shared_query_input") {
            (sheet.firstResponder as? NSTextView)?.string == query ? true : nil
        }
    }

    func expectSharedSelection(_ index: Int, sheet: NSWindow, step: String) async throws {
        _ = try await wait(step) {
            selectedSharedRow(sheet) == "shared-search-selected:" + sharedID(index) ? true : nil
        }
    }
}
#endif
