import AppKit
import CoreGraphics
import Darwin
import Foundation

enum Failure: Error { case launch, window, isolatedLock, shutdown }

@main
struct ReleaseLaunch {
    @MainActor
    static func main() async {
        do {
            try await probe()
        } catch {
            FileHandle.standardError.write(Data("LaunchServices probe failed: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func probe() async throws {
        guard CommandLine.arguments.count == 3 else { throw Failure.launch }
        let bundle = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let home = URL(fileURLWithPath: CommandLine.arguments[2])
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        configuration.environment = [
            "HOME": home.path, "CFFIXED_USER_HOME": home.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "DOCKER_HOST": "unix://" + home.appendingPathComponent("no-docker.sock").path,
            "DOCKER_CONFIG": home.appendingPathComponent("Docker").path,
        ]
        let app = try await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
        guard app.bundleIdentifier == "local.trace", app.bundleURL?.resolvingSymlinksInPath().path == bundle.path else {
            throw Failure.launch
        }
        defer {
            if !app.isTerminated {
                app.forceTerminate()
            }
        }
        try await wait(.window) {
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
            return windows?.contains {
                guard ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier,
                      ($0[kCGWindowLayer as String] as? Int) == 0,
                      let bounds = $0[kCGWindowBounds as String] as? [String: CGFloat] else {
                    return false
                }
                return (bounds["Width"] ?? 0) >= 680 && (bounds["Height"] ?? 0) >= 400
            } ?? false
        }
        let lock = home.appendingPathComponent("Library/Application Support/Trace/Native/maintenance.lock")
        try await wait(.isolatedLock) {
            let fd = open(lock.path, O_RDWR | O_NOFOLLOW)
            if fd == -1 { return false }
            defer { close(fd) }
            return flock(fd, LOCK_EX | LOCK_NB) == -1 && errno == EWOULDBLOCK
        }
        guard app.terminate() else { throw Failure.shutdown }
        try await wait(.shutdown) { app.isTerminated }
        let fd = open(lock.path, O_RDWR | O_NOFOLLOW)
        guard fd != -1 else { throw Failure.shutdown }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.shutdown }
        print("PASS: release window, isolated helper lock and graceful quit")
    }

    @MainActor
    private static func wait(_ failure: Failure, condition: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(12)
        while !condition() {
            if ContinuousClock.now >= until { throw failure }
            try await Task.sleep(for: .milliseconds(40))
        }
    }
}
