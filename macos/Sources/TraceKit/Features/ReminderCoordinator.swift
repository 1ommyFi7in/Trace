import Foundation
import Observation
import UserNotifications

public struct ReminderScope: Codable, Hashable, Sendable {
    public let profile: String
    public let workspace: UUID
    public let database: String

    public init(profile: String, workspace: UUID, database: String) {
        self.profile = profile
        self.workspace = workspace
        self.database = database
    }

    fileprivate var key: String { "\(profile)|\(workspace.uuidString)|\(database)" }
}

public enum ReminderRepeat: String, Codable, CaseIterable, Identifiable, Sendable {
    case once, daily, weekdays, weekly, monthly
    public var id: Self { self }

    var title: String {
        switch self {
        case .once: "Однократно"
        case .daily: "Каждый день"
        case .weekdays: "По будням"
        case .weekly: "Каждую неделю"
        case .monthly: "Каждый месяц"
        }
    }

    func dates(from anchor: Date, after now: Date, calendar: Calendar) -> [Date] {
        if self == .once { return anchor > now ? [anchor] : [] }
        let anchorParts = calendar.dateComponents([.hour, .minute, .second, .weekday, .day], from: anchor)
        var matching = DateComponents(hour: anchorParts.hour, minute: anchorParts.minute, second: anchorParts.second)
        if self == .weekly { matching.weekday = anchorParts.weekday }
        if self == .monthly { matching.day = anchorParts.day }
        let weekdaysOnly = self == .weekdays
        let includeAnchor = anchor > now && (!weekdaysOnly || !calendar.isDateInWeekend(anchor))
        var result = includeAnchor ? [anchor] : []
        var search = max(now, anchor)
        let limit = calendar.date(byAdding: .year, value: 1, to: search) ?? .distantFuture
        while result.count < 8,
              let next = calendar.nextDate(after: search, matching: matching,
                                           matchingPolicy: .nextTimePreservingSmallerComponents,
                                           repeatedTimePolicy: .first),
              next > search, next < limit {
            search = next
            if self == .monthly && calendar.component(.day, from: next) != anchorParts.day { continue }
            if !weekdaysOnly || !calendar.isDateInWeekend(next) { result.append(next) }
        }
        return result
    }
}

public struct ReminderRule: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let entryId: UUID
    public var date: Date
    public var repeatRule: ReminderRepeat
    fileprivate var sourceNotification: String?

    public init(id: UUID = UUID(), entryId: UUID, date: Date, repeatRule: ReminderRepeat = .once) {
        self.id = id
        self.entryId = entryId
        self.date = date
        self.repeatRule = repeatRule
    }
}

public struct ReminderSettings: Codable, Equatable, Sendable {
    public var enabled = false
    public var sound = true
    public var showTitle = false
    public var leadMinutes: Int? = 0
    fileprivate var requested = false

    public init() {}
}

public enum ReminderAuthorization: Equatable, Sendable {
    case notDetermined, denied, allowed
}

public enum ReminderAction: String, Sendable {
    case open, snooze, complete
}

public struct ReminderPayload: Codable, Equatable, Sendable {
    public let scope: ReminderScope
    public let entryId: UUID
    public let revision: Int64
    public let identifier: String

    public static func decode(userInfo: [AnyHashable: Any]) -> ReminderPayload? {
        guard let data = userInfo["trace.reminder"] as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

public struct ReminderOccurrence: Equatable, Identifiable, Sendable {
    public let payload: ReminderPayload
    public let date: Date
    public let title: String
    public let label: String
    let sourceTitle: String
    let schedulesNotification: Bool
    public var id: String { payload.identifier }

    func notification(settings: ReminderSettings) throws -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Напоминание Trace"
        content.body = settings.showTitle ? title : label
        if settings.sound { content.sound = .default }
        content.categoryIdentifier = SystemReminderCenter.category
        content.userInfo = ["trace.reminder": try JSONEncoder().encode(payload)]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var values = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        values.calendar = calendar
        values.timeZone = calendar.timeZone
        return UNNotificationRequest(identifier: id, content: content,
                                     trigger: UNCalendarNotificationTrigger(dateMatching: values, repeats: false))
    }
}

@MainActor
public protocol ReminderCenter: AnyObject {
    func authorization() async -> ReminderAuthorization
    func requestAuthorization() async throws -> Bool
    func pendingIdentifiers() async -> [String]
    func deliveredIdentifiers() async -> [String]
    func add(_ request: UNNotificationRequest) async throws
    func remove(_ identifiers: [String])
}

public extension ReminderCenter {
    func deliveredIdentifiers() async -> [String] { [] }
}

@MainActor
public final class SystemReminderCenter: ReminderCenter {
    public nonisolated static let category = "trace.reminder.v1"

    public weak var delegate: (any UNUserNotificationCenterDelegate)?
    private var center: UNUserNotificationCenter { .current() }

    public init() {}

    public func installDelegate(_ delegate: any UNUserNotificationCenterDelegate) {
        center.delegate = delegate
    }

    private func installCategory() {
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.category, actions: [
            UNNotificationAction(identifier: ReminderAction.open.rawValue, title: "Открыть в Trace", options: [.foreground]),
            UNNotificationAction(identifier: ReminderAction.snooze.rawValue, title: "Через 10 минут", options: []),
            UNNotificationAction(identifier: ReminderAction.complete.rawValue, title: "Завершить", options: [.authenticationRequired]),
        ], intentIdentifiers: [], options: [])])
    }

    public func authorization() async -> ReminderAuthorization {
        if let delegate { installDelegate(delegate) }
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional: return .allowed
        case .denied: return .denied
        default: return .notDetermined
        }
    }

    public func requestAuthorization() async throws -> Bool {
        installCategory()
        return try await center.requestAuthorization(options: [.alert, .sound])
    }

    public func pendingIdentifiers() async -> [String] {
        await center.pendingNotificationRequests().map(\.identifier)
    }

    public func deliveredIdentifiers() async -> [String] {
        await center.deliveredNotifications().map(\.request.identifier)
    }

    public func add(_ request: UNNotificationRequest) async throws {
        installCategory()
        try await center.add(request)
    }

    public func remove(_ identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}

@MainActor @Observable
public final class ReminderCoordinator {
    public var settings: ReminderSettings {
        didSet {
            guard oldValue != settings else { return }
            preferences?.set(try? JSONEncoder().encode(settings), forKey: settingsKey)
            if oldValue.showTitle != settings.showTitle || oldValue.sound != settings.sound { replaceRequests = true }
            changed()
        }
    }
    public private(set) var scope: ReminderScope?
    public private(set) var upcoming: [ReminderOccurrence] = []
    public private(set) var authorization: ReminderAuthorization = .notDetermined
    public private(set) var error: String?
    public private(set) var requestingPermission = false

    private let client: CoreClient
    private let center: (any ReminderCenter)?
    private let preferences: UserDefaults?
    private let settingsKey: String
    private let now: @MainActor () -> Date
    private var calendar = Calendar(identifier: .gregorian)
    private var epoch = 0
    private var rulesByScope: [ReminderScope: [ReminderRule]] = [:]
    private var task: Task<Void, Never>?
    private var needsSync = false
    private var didUseCenter = false
    private var replaceRequests = false
    private var needsScopeCleanup = false
    private var paused = false
    private var viewingUpcoming = false

    var needsLiveUpdates: Bool { settings.enabled || viewingUpcoming || (scope.map { !rulesByScope[$0, default: []].isEmpty } ?? false) }

    func showUpcoming() {
        viewingUpcoming = true
        requestSync()
    }

    func hideUpcoming() { viewingUpcoming = false }

    init(client: CoreClient, center: (any ReminderCenter)?, preferences: UserDefaults?,
         profile: String, now: @escaping @MainActor () -> Date) {
        self.client = client
        self.center = center
        self.preferences = preferences
        self.now = now
        settingsKey = Self.settingsKey(profile)
        settings = Self.savedSettings(preferences, profile: profile)
    }

    private static func settingsKey(_ profile: String) -> String { "trace.reminders.settings.\(profile)" }

    private static func savedSettings(_ preferences: UserDefaults?, profile: String) -> ReminderSettings {
        guard let data = preferences?.data(forKey: settingsKey(profile)),
              let settings = try? JSONDecoder().decode(ReminderSettings.self, from: data) else { return .init() }
        return settings
    }

    public static func wasEnabled(preferences: UserDefaults, profile: String) -> Bool {
        let saved = savedSettings(preferences, profile: profile)
        return saved.enabled && saved.requested
    }

    public func enableNotifications() async {
        guard let center, scope != nil, !requestingPermission else { return }
        requestingPermission = true
        defer { requestingPermission = false }
        do {
            if await center.authorization() == .notDetermined {
                _ = try await center.requestAuthorization()
            }
            settings.requested = true
            settings.enabled = true
            await reconcile()
        } catch {
            self.error = "Не удалось получить разрешение на уведомления."
        }
    }

    var hasRequestedPermission: Bool { settings.requested }

    public func rules(for entryId: UUID) -> [ReminderRule] {
        guard let scope else { return [] }
        return rulesByScope[scope, default: []].filter { $0.entryId == entryId }.sorted { $0.date < $1.date }
    }

    public func saveRule(_ rule: ReminderRule) {
        guard let scope, rule.date.timeIntervalSince1970.isFinite else { return }
        var rules = rulesByScope[scope, default: []]
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[index] = rule
        } else {
            rules.append(rule)
        }
        setRules(rules, in: scope)
    }

    public func removeRule(_ id: UUID) {
        guard let scope else { return }
        setRules(rulesByScope[scope, default: []].filter { $0.id != id }, in: scope)
    }

    private func setRules(_ rules: [ReminderRule], in scope: ReminderScope) {
        rulesByScope[scope] = rules
        preferences?.set(try? JSONEncoder().encode(rules), forKey: "trace.reminders.rules.\(scope.key)")
        changed()
    }

    func setScope(_ value: ReminderScope?) {
        guard value != scope else { return }
        if scope != nil { needsScopeCleanup = true }
        scope = value
        upcoming = []
        if let value, rulesByScope[value] == nil, let data = preferences?.data(forKey: "trace.reminders.rules.\(value.key)") {
            rulesByScope[value] = try? JSONDecoder().decode([ReminderRule].self, from: data)
        }
        changed()
    }

    func updateTimeZone(_ zone: TimeZone) {
        guard calendar.timeZone != zone else { return }
        calendar.timeZone = zone
        changed()
    }

    func setOffline(_ offline: Bool) {
        guard paused != offline else { return }
        paused = offline
        changed()
    }

    func snooze(_ payload: ReminderPayload) async -> Bool {
        guard scope == payload.scope, settings.enabled,
              !rulesByScope[payload.scope, default: []].contains(where: { $0.sourceNotification == payload.identifier }) else {
            return false
        }
        var rule = ReminderRule(entryId: payload.entryId, date: now().addingTimeInterval(600))
        rule.sourceNotification = payload.identifier
        saveRule(rule)
        await reconcile()
        center?.remove([payload.identifier])
        return true
    }

    func isCurrent(_ payload: ReminderPayload, for entry: TraceEntry) -> Bool {
        guard let scope, scope == payload.scope, settings.enabled, Self.isEligible(entry),
              payload.entryId == entry.id, payload.revision == entry.revision else { return false }
        let rules = rulesByScope[scope, default: []]
        guard !rules.contains(where: { $0.sourceNotification == payload.identifier }),
              let seconds = payload.identifier.split(separator: "|").last.flatMap({ Double($0) }),
              seconds.isFinite, (0...253_402_300_799).contains(seconds) else { return false }
        let beforeOccurrence = Date(timeIntervalSince1970: seconds - 1)
        return Self.plan(entries: [entry], scope: scope, settings: settings,
                         rules: rules, now: beforeOccurrence, calendar: calendar)
            .contains { $0.payload == payload && $0.schedulesNotification }
    }

    func dismissNotification(_ identifier: String) {
        center?.remove([identifier])
    }

    public func reconcile() async {
        requestSync()
        await task?.value
    }

    func requestSync() {
        needsSync = true
        guard task == nil else { return }
        task = Task { await synchronize() }
    }

    private func changed() {
        epoch += 1
        requestSync()
    }

    private func synchronize() async {
        defer { task = nil }
        while needsSync && !Task.isCancelled {
            needsSync = false
            let token = epoch
            let currentScope = scope
            do {
                if replaceRequests || needsScopeCleanup || !settings.enabled || paused || currentScope == nil {
                    try await apply(plan: [], entries: [], scope: currentScope, epoch: token)
                }
                if let currentScope, !paused, needsLiveUpdates {
                    let entries = try await loadEntries(epoch: token)
                    guard epoch == token else { continue }
                    let plan = Self.plan(entries: entries, scope: currentScope, settings: settings,
                                         rules: rulesByScope[currentScope, default: []], now: now(), calendar: calendar)
                    upcoming = plan
                    try await apply(plan: plan, entries: entries, scope: currentScope, epoch: token)
                }
                if epoch == token { error = nil }
            } catch is CancellationError {
            } catch {
                if epoch == token { self.error = "Не удалось обновить напоминания. Trace повторит попытку." }
            }
        }
    }

    private func loadEntries(epoch token: Int) async throws -> [TraceEntry] {
        var cursor: String?
        var seen = Set<String>()
        var entries: [UUID: TraceEntry] = [:]
        repeat {
            let deadline = ContinuousClock.now + .seconds(5)
            while true {
                guard token == epoch else { throw CancellationError() }
                do {
                    let page = try await client.reminderEntries(cursor: cursor)
                    guard token == epoch else { throw CancellationError() }
                    for entry in page.items where Self.isEligible(entry) { entries[entry.id] = entry }
                    cursor = page.nextCursor
                    if let cursor, !seen.insert(cursor).inserted { throw CoreClientError.protocolViolation }
                    break
                } catch CoreClientError.busy where ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(80))
                }
            }
        } while cursor != nil
        return Array(entries.values)
    }

    private func apply(plan: [ReminderOccurrence], entries: [TraceEntry], scope: ReminderScope?, epoch token: Int) async throws {
        guard let center else { return }
        let hasActiveSubscription = scope != nil && (settings.requested || settings.enabled)
        let needsDisabledCleanup = settings.requested && (!settings.enabled || paused || needsScopeCleanup)
        guard didUseCenter || hasActiveSubscription || needsDisabledCleanup else { return }
        let authorization = await center.authorization()
        guard token == epoch else { return }
        self.authorization = authorization
        didUseCenter = true

        let pending = await center.pendingIdentifiers().filter { $0.hasPrefix(Self.prefix) }
        guard token == epoch else { return }
        let delivered = await center.deliveredIdentifiers().filter { $0.hasPrefix(Self.prefix) }
        guard token == epoch else { return }

        let enabled = settings.enabled && authorization == .allowed && scope != nil
        let desired = enabled ? Array(plan.filter(\.schedulesNotification).prefix(48)) : []
        let ids = Set(desired.map(\.id))
        let activePrefixes = Set(entries.compactMap { entry in
            scope.map { Self.entryPrefix(scope: $0, entry: entry) }
        })
        let activeRuleKinds = Set(scope.map { value in rulesByScope[value, default: []].map {
            "rule-" + $0.id.uuidString
        } } ?? [])
        let discardedDelivered = delivered.filter { id in
            let parts = id.split(separator: "|", omittingEmptySubsequences: false)
            guard enabled, !replaceRequests, activePrefixes.contains(Self.prefixOfDelivered(id)), parts.count == 8 else {
                return true
            }
            let kind = String(parts[6])
            if kind.hasPrefix("rule-") { return !activeRuleKinds.contains(kind) }
            return kind == "due" && settings.leadMinutes == nil
        }
        let obsolete = Set(pending.filter { replaceRequests || !ids.contains($0) } + discardedDelivered)
        if !obsolete.isEmpty { center.remove(Array(obsolete)) }
        replaceRequests = false
        needsScopeCleanup = false

        let retained = Set(pending).subtracting(obsolete)
        for occurrence in desired where !retained.contains(occurrence.id) && occurrence.date > now() {
            guard token == epoch else { return }
            try await center.add(occurrence.notification(settings: settings))
            if token != epoch {
                center.remove([occurrence.id])
                return
            }
        }
    }

    static func isEligible(_ entry: TraceEntry) -> Bool {
        !entry.isPrivate && entry.doneAt == nil && (entry.kind == "action" || entry.kind == "waiting")
    }

    private static let prefix = "trace.reminder.v1|"

    private static func entryPrefix(scope: ReminderScope, entry: TraceEntry) -> String {
        prefix + "\(scope.key)|\(entry.id.uuidString)|\(entry.revision)|"
    }

    private static func prefixOfDelivered(_ id: String) -> String {
        id.split(separator: "|", omittingEmptySubsequences: false).prefix(6).joined(separator: "|") + "|"
    }

    static func plan(entries: [TraceEntry], scope: ReminderScope, settings: ReminderSettings,
                     rules: [ReminderRule], now: Date, calendar: Calendar) -> [ReminderOccurrence] {
        let custom = Dictionary(grouping: rules, by: \.entryId)
        let snoozed = Set(rules.compactMap(\.sourceNotification))
        var result: [ReminderOccurrence] = []
        for entry in entries where isEligible(entry) {
            let title = TraceMarkdown.plainTitle(entry.body, limit: 140)
            let sourceTitle = entry.body.split(whereSeparator: \.isNewline).first.map { String($0.prefix(140)) }
            func add(_ date: Date, kind: String, label: String, schedulesNotification: Bool = true) {
                let seconds = date.timeIntervalSince1970.rounded(.up)
                guard seconds.isFinite, seconds > now.timeIntervalSince1970 else { return }
                let payload = ReminderPayload(scope: scope, entryId: entry.id, revision: entry.revision,
                                              identifier: entryPrefix(scope: scope, entry: entry) + "\(kind)|\(seconds)")
                result.append(ReminderOccurrence(payload: payload, date: Date(timeIntervalSince1970: seconds),
                                                 title: title ?? label, label: label, sourceTitle: sourceTitle ?? label,
                                                 schedulesNotification: schedulesNotification && !snoozed.contains(payload.identifier)))
            }

            if let due = focusDate(entry.dueAt) {
                let lead = Double(max(0, min(525_600, settings.leadMinutes ?? 0))) * 60
                let reminder = due.addingTimeInterval(-lead)
                add(reminder, kind: "due", label: "Приближается срок дела", schedulesNotification: settings.leadMinutes != nil)
                if reminder <= now && due > now {
                    add(due, kind: "deadline", label: "Срок дела", schedulesNotification: false)
                }
            }
            if let followUp = focusDate(entry.followUpAt) {
                add(followUp, kind: "followUp", label: "Наступила контрольная дата")
            }
            for rule in custom[entry.id, default: []] {
                for date in rule.repeatRule.dates(from: rule.date, after: now, calendar: calendar) {
                    add(date, kind: "rule-\(rule.id.uuidString)", label: "Запланированное напоминание")
                }
            }
        }
        var seen: [UUID: Set<Date>] = [:]
        return result.sorted {
            if $0.date == $1.date && $0.schedulesNotification != $1.schedulesNotification {
                return $0.schedulesNotification
            }
            return ($0.date, $0.id) < ($1.date, $1.id)
        }.filter { seen[$0.payload.entryId, default: []].insert($0.date).inserted }
    }
}
