import Foundation
import UserNotifications
import XCTest
@testable import TraceKit

@MainActor
private final class TestReminderCenter: ReminderCenter {
    var permission = ReminderAuthorization.notDetermined
    var requestResult = false
    var permissionRequests = 0
    var statusRequests = 0
    var pending: [String: UNNotificationRequest] = [:]
    var delivered: Set<String> = []

    func authorization() async -> ReminderAuthorization {
        statusRequests += 1
        return permission
    }

    func requestAuthorization() async throws -> Bool {
        permissionRequests += 1
        permission = requestResult ? .allowed : .denied
        return requestResult
    }

    func pendingIdentifiers() async -> [String] { Array(pending.keys) }
    func deliveredIdentifiers() async -> [String] { Array(delivered) }
    func add(_ request: UNNotificationRequest) async throws { pending[request.identifier] = request }
    func remove(_ identifiers: [String]) {
        for id in identifiers {
            pending[id] = nil
            delivered.remove(id)
        }
    }
}

final class ReminderTests: XCTestCase {
    private let workspace = UUID(uuidString: "00000000-0000-4000-8000-000000000100")!
    private let first = UUID(uuidString: "00000000-0000-4000-8000-000000000101")!
    private let privateID = UUID(uuidString: "00000000-0000-4000-8000-000000000102")!
    private let completedID = UUID(uuidString: "00000000-0000-4000-8000-000000000103")!

    func testLocalRecurrenceAcrossDaylightSavingAndMonthLength() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let before = date("2035-03-01T00:00:00Z")
        let weekly = ReminderRepeat.weekly.dates(from: date("2035-03-04T14:30:00Z"), after: before, calendar: calendar)
        XCTAssertEqual(Array(weekly.prefix(2)), [date("2035-03-04T14:30:00Z"), date("2035-03-11T13:30:00Z")])

        let daily = ReminderRepeat.daily.dates(from: date("2035-03-10T07:30:00Z"), after: before, calendar: calendar)
        XCTAssertEqual(Array(daily.prefix(3)), [date("2035-03-10T07:30:00Z"), date("2035-03-11T07:30:00Z"),
                                                date("2035-03-12T06:30:00Z")])

        let weekdays = ReminderRepeat.weekdays.dates(from: date("2035-03-09T14:00:00Z"), after: before, calendar: calendar)
        XCTAssertTrue(weekdays.allSatisfy { !calendar.isDateInWeekend($0) })
        XCTAssertEqual(Array(weekdays.prefix(2)), [date("2035-03-09T14:00:00Z"), date("2035-03-12T13:00:00Z")])

        let monthly = ReminderRepeat.monthly.dates(from: date("2035-01-31T14:00:00Z"),
                                                   after: date("2035-01-01T00:00:00Z"), calendar: calendar)
        XCTAssertEqual(Array(monthly.prefix(2)), [date("2035-01-31T14:00:00Z"), date("2035-03-31T13:00:00Z")])
    }

    @MainActor
    func testPlanDeduplicatesAndExcludesPrivateAndCompletedRecords() throws {
        let config = ReminderScope(profile: "test", workspace: workspace, database: "a")
        let deadline = date("2035-03-01T12:00:00Z")
        let now = date("2035-03-01T00:00:00Z")
        var settings = ReminderSettings()
        settings.leadMinutes = 15
        let inputs = try [entry(first), entry(privateID, isPrivate: true), entry(completedID, completed: true)]
        let early = deadline.addingTimeInterval(-900)
        let rules = inputs.map { ReminderRule(entryId: $0.id, date: early) }
        let result = ReminderCoordinator.plan(entries: inputs, scope: config, settings: settings, rules: rules,
                                              now: now, calendar: Calendar(identifier: .gregorian))
        XCTAssertEqual(result.map(\.date), [early])
        XCTAssertEqual(result.first?.payload.entryId, first)

        settings.leadMinutes = nil
        let future = ReminderCoordinator.plan(entries: inputs, scope: config, settings: settings, rules: [],
                                              now: now, calendar: Calendar(identifier: .gregorian))
        XCTAssertEqual(future.map(\.date), [deadline])
        XCTAssertFalse(try XCTUnwrap(future.first).schedulesNotification)
    }

    @MainActor
    func testNotificationUsesPlainMarkdownTitleAndKeepsHiddenTitlePrivate() throws {
        let input = entryJSON(first).replacingOccurrences(of: "Synthetic entry",
            with: "## **Подготовить** [материалы](https://example.invalid) 👋")
        let entry = try JSONDecoder().decode(TraceEntry.self, from: Data(input.utf8))
        let scope = ReminderScope(profile: "test", workspace: workspace, database: "a")
        var settings = ReminderSettings()
        settings.showTitle = true
        let occurrences = ReminderCoordinator.plan(entries: [entry], scope: scope, settings: settings, rules: [],
            now: date("2035-03-01T00:00:00Z"), calendar: Calendar(identifier: .gregorian))
        let occurrence = try XCTUnwrap(occurrences.first)
        XCTAssertEqual(occurrence.sourceTitle, entry.body)
        XCTAssertEqual(try occurrence.notification(settings: settings).content.body, "Подготовить материалы 👋")
        settings.showTitle = false
        XCTAssertEqual(try occurrence.notification(settings: settings).content.body, occurrence.label)
    }

    @MainActor
    func testPermissionPrivacyStaleActionAndDatabaseIsolation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trace-reminder-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeFixture(directory, database: "a")
        let script = #"""
        while IFS= read -r line; do
            id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
            method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 17
            case "$method" in
                hello) data='{"protocol":1,"profile":"test","build":"test"}' ;;
                health) data=$(/bin/cat "$1/health.json") ;;
                entries.list)
                    if printf '%s' "$line" | /usr/bin/plutil -extract params.cursor raw -o - - >/dev/null 2>&1; then
                        data=$(/bin/cat "$1/page2.json")
                    else
                        data=$(/bin/cat "$1/page1.json")
                    fi
                    ;;
                entries.get)
                    [ "$(printf '%s' "$line" | /usr/bin/plutil -extract params.private raw -o - -)" = false ] || exit 19
                    data=$(/bin/cat "$1/entry.json")
                    ;;
                entries.complete)
                    /usr/bin/touch "$1/complete-attempted"
                    data=$(/bin/cat "$1/entry.json")
                    ;;
                *) exit 18 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"),
                                arguments: ["-c", script, "test", directory.path])
        let center = TestReminderCenter()
        let now = date("2035-03-01T00:00:00Z")
        let model = WorkspaceModel(client: client, isDevelopment: false, preferences: nil,
                                   expectedProfile: "test", reminderCenter: center, reminderNow: { now })
        do {
            let reminders = model.reminders
            await model.refresh()
            await reminders.reconcile()
            XCTAssertEqual(center.statusRequests, 0)
            XCTAssertEqual(center.permissionRequests, 0)
            reminders.showUpcoming()
            await reminders.reconcile()
            XCTAssertEqual(reminders.upcoming.map(\.payload.entryId), [first])

            await reminders.enableNotifications()
            XCTAssertEqual(center.permissionRequests, 1)
            XCTAssertEqual(reminders.authorization, .denied)
            XCTAssertTrue(center.pending.isEmpty)
            XCTAssertEqual(reminders.upcoming.map(\.payload.entryId), [first])

            center.permission = .allowed
            await reminders.reconcile()
            let original = try XCTUnwrap(center.pending.values.first)
            XCTAssertFalse(original.content.body.contains("Synthetic entry"))
            XCTAssertFalse(String(describing: original.content.userInfo).contains("Synthetic entry"))
            let payload = try XCTUnwrap(ReminderPayload.decode(userInfo: original.content.userInfo))
            XCTAssertEqual(payload.scope.database, "a")

            reminders.settings.showTitle = true
            await reminders.reconcile()
            XCTAssertEqual(center.pending.values.first?.content.body, "Synthetic entry")
            reminders.settings.showTitle = false
            reminders.settings.sound = false
            await reminders.reconcile()
            XCTAssertFalse(try XCTUnwrap(center.pending.values.first).content.body.contains("Synthetic entry"))
            XCTAssertNil(center.pending.values.first?.content.sound)

            reminders.settings.enabled = false
            let disabled = await model.handleReminder(.complete, payload: payload)
            XCTAssertFalse(disabled)
            await reminders.reconcile()
            XCTAssertTrue(center.pending.isEmpty)
            reminders.settings.enabled = true

            try writeFixture(directory, database: "a", revision: 2)
            let stale = await model.handleReminder(.complete, payload: payload)
            XCTAssertFalse(stale)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("complete-attempted").path))

            await reminders.reconcile()
            let newRequest = try XCTUnwrap(center.pending.values.first)
            let current = try XCTUnwrap(ReminderPayload.decode(userInfo: newRequest.content.userInfo))
            XCTAssertEqual(current.revision, 2)
            let snoozed = await model.handleReminder(.snooze, payload: current)
            XCTAssertTrue(snoozed)
            XCTAssertEqual(reminders.rules(for: first).map(\.date), [now.addingTimeInterval(600)])
            let replayed = await model.handleReminder(.snooze, payload: current)
            XCTAssertFalse(replayed)

            let snooze = try XCTUnwrap(center.pending.values.compactMap { ReminderPayload.decode(userInfo: $0.content.userInfo) }
                .first(where: { $0.identifier.contains("|rule-") }))
            reminders.removeRule(try XCTUnwrap(reminders.rules(for: first).first).id)
            let removed = await model.handleReminder(.complete, payload: snooze)
            XCTAssertFalse(removed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("complete-attempted").path))
            reminders.saveRule(.init(entryId: first, date: now.addingTimeInterval(600)))

            try writeFixture(directory, database: "b", revision: 2)
            await model.refresh()
            await reminders.reconcile()
            XCTAssertEqual(reminders.scope?.database, "b")
            XCTAssertTrue(reminders.rules(for: first).isEmpty)
            XCTAssertTrue(center.pending.keys.allSatisfy { !$0.contains("|a|") })

            center.delivered = Set(center.pending.keys)
            try writeFixture(directory, database: "b", revision: 3, publicIsPrivate: true)
            await reminders.reconcile()
            XCTAssertTrue(center.pending.isEmpty)
            XCTAssertTrue(center.delivered.isEmpty)

            let active = (0..<60).map { _ in entryJSON(UUID()).replacingOccurrences(of: "\n", with: "") }
            let page = "{\"items\":[\(active.joined(separator: ","))]}"
            try page.write(to: directory.appendingPathComponent("page2.json"), atomically: true, encoding: .utf8)
            await reminders.reconcile()
            XCTAssertEqual(reminders.upcoming.count, 60)
            XCTAssertEqual(center.pending.count, 48)
            await model.close()
        } catch {
            await model.close()
            throw error
        }
    }

    private func date(_ raw: String) -> Date { ISO8601DateFormatter().date(from: raw)! }

    private func entryJSON(_ id: UUID, isPrivate: Bool = false, completed: Bool = false, revision: Int = 1) -> String {
        """
        {"id":"\(id)","kind":"action","body":"Synthetic entry","participants":[],"private":\(isPrivate),
         "createdAt":"2035-01-01T00:00:00Z","updatedAt":"2035-01-01T00:00:00Z","revision":\(revision),
         "dueAt":"2035-03-01T12:00:00Z","doneAt":\(completed ? "\"2035-02-01T01:00:00Z\"" : "null")}
        """
    }

    private func entry(_ id: UUID, isPrivate: Bool = false, completed: Bool = false) throws -> TraceEntry {
        try JSONDecoder().decode(TraceEntry.self, from: Data(entryJSON(id, isPrivate: isPrivate, completed: completed).utf8))
    }

    private func writeFixture(_ directory: URL, database: String, revision: Int = 1, publicIsPrivate: Bool = false) throws {
        let entry = entryJSON(first, isPrivate: publicIsPrivate, revision: revision)
        let files = [
            "entry.json": entry,
            "page1.json": #"{"items":[\#(entryJSON(privateID, isPrivate: true))],"nextCursor":"next"}"#,
            "page2.json": #"{"items":[\#(entry),\#(entryJSON(completedID, completed: true))]}"#,
            "health.json": #"{"connected":true,"profile":"test","database":"\#(database)","schema":1,"workspace":"\#(workspace)"}"#,
        ]
        for (name, data) in files {
            try data.replacingOccurrences(of: "\n", with: "").write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }
}
