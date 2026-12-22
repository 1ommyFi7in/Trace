#if DEBUG
import AppKit
import Darwin
import Foundation
import TraceKit

@MainActor
struct UIHarness {
    let root: URL
    let home: URL
    let autoCheck: Bool
    let quickCheck: Bool
    let focusFixture: FocusFixture?

    struct FocusFixture: Decodable {
        let home: String
        let port: UInt16
        let project: String
        let now: String
        let zone: String
        let entry: UUID
    }

    private struct CheckFailure: Error {
        let check: String
    }

    init(args: [String]) throws {
        guard let option = args.firstIndex(of: "--ui-test"), args.indices.contains(option + 1),
              args[option + 1].hasPrefix("/") else {
            throw CheckFailure(check: "arguments")
        }
        let supplied = URL(fileURLWithPath: args[option + 1], isDirectory: true)
        let root = supplied.resolvingSymlinksInPath().standardizedFileURL
        let files = FileManager.default
        let temporary = files.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        let mode = try files.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber
        let owner = try files.attributesOfItem(atPath: root.path)[.ownerAccountID] as? NSNumber
        let marker = root.appendingPathComponent(".trace-ui-test")
        let markerInfo = try marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard root.deletingLastPathComponent().path == temporary.path,
              root.lastPathComponent.hasPrefix("trace-ui-test-"),
              mode?.intValue == 0o700, owner?.uint32Value == getuid(),
              markerInfo.isRegularFile == true, markerInfo.isSymbolicLink != true,
              markerInfo.fileSize == 14,
              try Data(contentsOf: marker) == Data("Trace UI test\n".utf8) else {
            throw CheckFailure(check: "fixture")
        }
        self.root = root
        self.home = root.appendingPathComponent("home-" + UUID().uuidString, isDirectory: true)
        self.autoCheck = args.contains("--auto-check")
        self.quickCheck = args.contains("--quick-check")
        if args.contains("--focus-check") {
            let fixture = root.appendingPathComponent("focus-fixture.json")
            let info = try fixture.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
                  size <= 4096 else { throw CheckFailure(check: "focus_fixture") }
            focusFixture = try JSONDecoder().decode(FocusFixture.self, from: Data(contentsOf: fixture))
        } else {
            focusFixture = nil
        }
        try files.createDirectory(at: home, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
    }

    func run(model: WorkspaceModel) async {
        guard autoCheck else { return }
        let pidURL = root.appendingPathComponent("ui-pid")
        try? Data(String(ProcessInfo.processInfo.processIdentifier).utf8).write(to: pidURL, options: .atomic)
        let result: [String: Any]
        do {
            if let focusFixture {
                result = try await checkFocus(model: model, fixture: focusFixture)
            } else {
                result = try await checkWindow(model: model)
            }
        } catch let error as CheckFailure {
            result = ["ok": false, "check": error.check]
        } catch {
            result = ["ok": false, "check": "harness"]
        }
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
            try? data.write(to: root.appendingPathComponent("ui-result.json"), options: .atomic)
        }
        NSApplication.shared.terminate(nil)
    }

    private func checkFocus(model: WorkspaceModel, fixture: FocusFixture) async throws -> [String: Any] {
        let app = NSApplication.shared
        app.activate(ignoringOtherApps: true)
        let window = try await waitForWindow()
        window.makeKeyAndOrderFront(nil)
        window.setContentSize(NSSize(width: 980, height: 690))
        try await wait("focus_connection") {
            if case .connected = model.connection { return model.hello?.profile == "test" }
            return false
        }
        model.configureFocusTest(timeZone: fixture.zone)
        try await wait("focus_rows") { model.focusTestRows != nil }
        guard let groups = model.focusTestRows, let helperPID = await model.childIdentifier() else {
            throw CheckFailure(check: "focus_groups")
        }
        try await capture(window, name: "focus")
        let routes = await model.openFocusTestEntry(fixture.entry)
        guard routes.entry && routes.project && routes.owner else {
            throw CheckFailure(check: "focus_routes")
        }
        return ["ok": true, "profile": "test", "groups": groups, "helperPID": helperPID,
                "entry": routes.entry, "project": routes.project, "owner": routes.owner]
    }

    private func checkWindow(model: WorkspaceModel) async throws -> [String: Any] {
        let app = NSApplication.shared
        app.activate(ignoringOtherApps: true)
        let window = try await waitForWindow()
        window.makeKeyAndOrderFront(nil)
        try await wait("disconnected") {
            if case .unavailable = model.connection {
                return model.hello?.profile == "dev" && model.healthProblem?.code == "DB_UNAVAILABLE"
            }
            return false
        }

        window.setContentSize(NSSize(width: 930, height: 580))
        model.appearance = .light
        try await wait("light") { window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua }
        try await capture(window, name: "light")
        model.appearance = .dark
        try await wait("dark") { window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
        try await capture(window, name: "dark")

        let oldWidth = window.frame.width
        window.setContentSize(NSSize(width: oldWidth - 85, height: window.frame.height - 45))
        try await wait("resize") { window.frame.width < oldWidth - 25 }
        try shortcut("2", keyCode: 19)
        try await wait("settings_navigation") { model.section == .settings }
        try shortcut("1", keyCode: 18)
        try await wait("overview_navigation") { model.section == .overview }
        let previousAttempts = model.attempts
        try shortcut("r", keyCode: 15)
        do {
            try await wait("retry") {
                guard model.attempts == previousAttempts + 1 else { return false }
                if case .unavailable = model.connection { return model.healthProblem?.code == "DB_UNAVAILABLE" }
                return false
            }
        } catch {
            let retry = NSApp.mainMenu?.items.lazy.compactMap {
                $0.submenu?.item(withTitle: "Повторить подключение")
            }.first
            throw CheckFailure(check: "retry attempts \(previousAttempts) → \(model.attempts), " +
                               "canRefresh \(model.canRefresh), menuEnabled \(retry?.isEnabled.description ?? "absent"), " +
                               "health \(model.healthProblem?.code ?? "none")")
        }
        if quickCheck { try await checkQuickEntry(model: model) }
        guard let helperPID = await model.childIdentifier() else { throw CheckFailure(check: "helper_pid") }
        return ["ok": true, "window": true, "light": true, "dark": true, "resize": true,
                "keyboard": true, "retry": true, "profile": "dev", "connected": false,
                "helperPID": helperPID, "quick": quickCheck]
    }

    private func checkQuickEntry(model: WorkspaceModel) async throws {
        let app = NSApplication.shared
        let windows = { app.windows.filter { $0.isVisible && $0.title == "Быстрая запись" } }
        try shortcut("n", keyCode: 45)
        try await wait("quick_window") { windows().count == 1 }
        guard let entry = windows().first else { throw CheckFailure(check: "quick_window") }
        try shortcut("n", keyCode: 45)
        try await Task.sleep(for: .milliseconds(200))
        guard windows().count == 1, windows().first === entry else {
            throw CheckFailure(check: "duplicate_quick_window")
        }
        entry.makeKeyAndOrderFront(nil)
        model.stageQuickEntryTestDraft()
        try await Task.sleep(for: .milliseconds(100))
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: entry.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        )
        guard let event else { throw CheckFailure(check: "quick_return") }
        app.sendEvent(event)
        try await wait("quick_draft") { model.quickEntryTestDraftSurvived }
        try await capture(entry, name: "quick-entry")
        entry.performClose(nil)
        try await wait("quick_close") { windows().isEmpty && model.quickEntryTestDraftSurvived }
    }

    private func waitForWindow() async throws -> NSWindow {
        let until = ContinuousClock.now + .seconds(10)
        repeat {
            if let window = NSApplication.shared.windows.first(where: {
                $0.isVisible && ["Обзор", "Trace"].contains($0.title)
            }) {
                return window
            }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < until
        throw CheckFailure(check: "window")
    }

    private func wait(_ name: String, condition: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard ContinuousClock.now < until else { throw CheckFailure(check: name) }
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private func shortcut(_ key: String, keyCode: UInt16) throws {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: NSApplication.shared.keyWindow?.windowNumber ?? 0, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode
        ), NSApplication.shared.mainMenu?.performKeyEquivalent(with: event) == true else {
            throw CheckFailure(check: "keyboard_" + key)
        }
    }

    private func capture(_ window: NSWindow, name: String) async throws {
        try await Task.sleep(for: .milliseconds(180))
        guard let view = window.contentView, view.bounds.width > 0, view.bounds.height > 0,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw CheckFailure(check: "capture_" + name)
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw CheckFailure(check: "png_" + name)
        }
        try data.write(to: root.appendingPathComponent(name + ".png"), options: .atomic)
    }
}
#endif
