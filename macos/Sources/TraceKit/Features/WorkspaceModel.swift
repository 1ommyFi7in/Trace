import AppKit
import Observation

public enum WorkspaceDataAction: Equatable, Sendable {
    case exportDatabase, importDatabase, obsidian, summary
}

public enum WorkspaceSection: String, CaseIterable, Identifiable {
    case overview, inbox, focus, planner, calendar, people, projects, meetings, growth, quarter, personal, transfer, settings

    public var id: Self { self }

    public static let commonGroups: [[Self]] = [
        [.overview, .inbox, .focus, .planner, .calendar],
        [.people, .projects, .meetings, .growth, .quarter],
        [.transfer, .settings],
    ]

    static let groupTitles = ["Рабочий день", "Контекст", "Пространство"]

    var sidebarTitle: String {
        switch self {
        case .calendar: "Календарь"
        case .meetings: "Встречи"
        case .quarter: "Итоги"
        default: title
        }
    }

    var groupTitle: String {
        let index = Self.commonGroups.firstIndex { $0.contains(self) } ?? Self.commonGroups.count - 1
        return Self.groupTitles[index]
    }

    public var navigationKey: String? {
        switch self {
        case .overview: "1"
        case .settings: "2"
        case .transfer: "3"
        default: nil
        }
    }

    public var title: String {
        switch self {
        case .overview: "Обзор"
        case .inbox: "Входящие"
        case .focus: "Фокус"
        case .planner: "Планировщик"
        case .calendar: "Календарь встреч"
        case .people: "Люди"
        case .projects: "Проекты"
        case .meetings: "Повестки встреч"
        case .quarter: "Итоги и отчёты"
        case .growth: "Заявки на Т-Рост"
        case .personal: "Личное"
        case .transfer: "Импорт и экспорт"
        case .settings: "Настройки"
        }
    }

    var hint: String {
        switch self {
        case .overview: "Сроки на сегодня и последние записи"
        case .inbox: "Найти, отредактировать или завершить запись"
        case .focus: "Просроченные дела, ожидания и напоминания"
        case .planner: "Сроки на неделю и нагрузка по ответственным"
        case .calendar: "Найти встречу по дате или записать новую"
        case .meetings: "Договорённости с собеседником и встречи по проектам"
        case .people: "Карточки людей и связанные записи"
        case .projects: "Участники, решения и открытые вопросы"
        case .quarter: "Собрать отчёт по выбранным записям"
        case .growth: "Подготовить повышение и проверить статус заявки"
        case .personal: "Личные заметки, встречи и итоги"
        case .transfer: "Копии базы, импорт саммари и заметок Obsidian"
        case .settings: "Оформление, сочетания клавиш и напоминания"
        }
    }

    public var symbol: String {
        switch self {
        case .overview: "house"
        case .inbox: "tray"
        case .focus: "checkmark.circle"
        case .planner: "rectangle.split.3x1"
        case .calendar: "calendar"
        case .people: "person.2"
        case .projects: "folder"
        case .meetings: "text.bubble"
        case .quarter: "doc.text"
        case .growth: "chart.line.uptrend.xyaxis"
        case .personal: "lock"
        case .transfer: "cylinder"
        case .settings: "slider.horizontal.3"
        }
    }
}

public enum TraceAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    public var id: Self { self }

    public var title: String {
        switch self {
        case .system: "Системное"
        case .light: "Светлое"
        case .dark: "Тёмное"
        }
    }

    @MainActor
    func apply() {
        switch self {
        case .system: NSApplication.shared.appearance = nil
        case .light: NSApplication.shared.appearance = NSAppearance(named: .aqua)
        case .dark: NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

@MainActor @Observable
public final class WorkspaceModel {
    public enum Connection {
        case waiting, checking, connected(CoreHealth), unavailable(String)
    }

    public var dataAction: WorkspaceDataAction?
    var importBusy = false
    var meetingCalendarDate = Date()

    struct EntryOrigin: Equatable {
        let section: WorkspaceSection
        let entryID: UUID
    }

    private var linkedEntryOrigin: EntryOrigin?
    private(set) var detailReveal = 0
    var entryOrigin: EntryOrigin? {
        guard section == .inbox, let origin = linkedEntryOrigin,
              origin.entryID == inbox.selection, origin.entryID == inbox.selected?.id else { return nil }
        return origin
    }

    func entrySelectionChanged() {
        if linkedEntryOrigin?.entryID != inbox.selection { linkedEntryOrigin = nil }
    }

    func returnFromEntry(_ origin: EntryOrigin) {
        guard canNavigateWorkspace, origin == entryOrigin else { return }
        if origin.section == .people || origin.section == .projects { detailReveal += 1 }
        section = origin.section
    }

    public func presentDataAction(_ action: WorkspaceDataAction) {
        guard canNavigateWorkspace else { return }
        if isDevelopment && (action == .obsidian || action == .summary) { return }
        section = .transfer
        dataAction = action
    }

    private var navigationHistory = WorkspaceHistory() {
        didSet {
            let oldSection = oldValue.current
            guard oldSection != section else { return }
            if section != .inbox { linkedEntryOrigin = nil }
            if section != .transfer { dataAction = nil }
            navigationEpoch += 1
            if oldSection == .overview || oldSection == nil { overview.hide() }
            if oldSection == .growth { growth.leaveSection() }
            if section == .growth { growth.requestAccess() }
            if oldSection == .personal { resetPersonal() }
        }
    }

    public var section: WorkspaceSection? {
        get { navigationHistory.current }
        set {
            guard !importBusy, !planner.saving, !inbox.batchBusy, section != newValue else { return }
            guard newValue != .personal || personalOpen else { return }
            navigationHistory.visit(newValue)
        }
    }

    public var backSection: WorkspaceSection? { navigationHistory.back }
    public var forwardSection: WorkspaceSection? { navigationHistory.forward }

    public func goBack() {
        guard canNavigateWorkspace, backSection != nil else { return }
        navigationHistory.goBack()
    }

    public func goForward() {
        guard canNavigateWorkspace, forwardSection != nil else { return }
        navigationHistory.goForward()
    }

    public var commandPalettePresented = false {
        didSet {
            if !commandPalettePresented { sharedSearch.reset() }
        }
    }
    var paletteMode: TracePaletteMode = .commands
    let sharedSearch: SharedSearchModel

    public func presentCommandPalette(shared: Bool = false) {
        guard canNavigateWorkspace else { return }
        paletteMode = shared ? .shared : .commands
        commandPalettePresented = true
    }
    private(set) var personalOpen = false
    #if TRACE_RELEASE_SMOKE
    public var smokeAccessibility = false
    public var smokeApproveGrowth: Bool {
        get { growth.smokeApproved }
        set { growth.smokeApproved = newValue }
    }
    public var smokeGrowthEditorID: UUID? { growth.editor?.id }
    public var smokeGrowthAuthenticated: Bool { growth.authenticated }
    public func smokeAdvanceGrowthTime(seconds: Int) { growth.advanceTime(seconds: seconds) }
    public var smokeHoldGrowthLoading: Bool {
        get { growth.smokeHoldLoading }
        set { growth.smokeHoldLoading = newValue }
    }
    public var smokeGrowthDenied: Bool { !growth.authenticated && !growth.checking && growth.error != nil }
    #endif
    public private(set) var connection: Connection = .waiting {
        didSet { updateSearchScope() }
    }
    public private(set) var hello: CoreHello?
    public private(set) var healthProblem: CoreProblem?
    public private(set) var attempts = 0

    public var appearance: TraceAppearance {
        didSet {
            appearance.apply()
            preferences?.set(appearance.rawValue, forKey: "trace.appearance")
        }
    }

    var controlAccent: TraceControlAccent {
        didSet { preferences?.set(controlAccent.rawValue, forKey: "trace.controlAccent") }
    }

    public let isDevelopment: Bool
    let transfer: TransferModel
    let overview: OverviewModel
    public let reminders: ReminderCoordinator
    let offline: OfflineWorkspace
    private(set) var replica: ReplicaStatus?
    var nativeStorage: Bool { expectedProfile == "prod" || replica != nil }

    // Only unfinished edits from older installations still need the old journal.
    var hasLegacyEdits: Bool {
        offline.pendingCount > 0 || offline.otherPendingCount > 0 || offline.storageError != nil
    }
    var showsLegacyJournal: Bool { nativeStorage ? hasLegacyEdits : offline.enabled }
    private var offlineRefresh: Task<Void, Never>?
    private(set) var entryChange = 0 {
        didSet { scheduleOfflineRefresh() }
    }
    #if DEBUG
    let developer: DeveloperModel
    #endif
    let inbox: InboxModel
    let focus: FocusModel
    let planner: PlannerModel
    let people: DirectoryModel
    let projects: DirectoryModel
    let meetings: MeetingModel
    let quarter: QuarterModel
    let growth: GrowthModel
    let personal: PersonalModel
    let personalMeetings: MeetingModel
    let personalQuarter: QuarterModel
    let capture: QuickEntryModel
    let hotKey: QuickEntryHotKey
    private var presentReminderWindow: (@MainActor () -> Void)?
    private var handlingReminder = false
    private var presentQuickEntry: (@MainActor () -> Void)?
    private(set) var lastKnownScope: SharedSearchScope? {
        didSet {
            if lastKnownScope != oldValue { navigationHistory.clear() }
        }
    }
    let client: CoreClient
    private let expectedProfile: String
    private let preferences: UserDefaults?
    private var closing = false
    private var navigationEpoch = 0
    private(set) var switchingDatabase = false {
        didSet {
            navigationHistory.clear()
            updateSearchScope()
            updateOfflineConnection()
        }
    }

    var sharedSearchScope: SharedSearchScope? {
        guard !switchingDatabase, case .connected(let health) = connection, let workspace = health.workspace else {
            return nil
        }
        return SharedSearchScope(workspace: workspace, database: health.database)
    }

    private func updateSearchScope() {
        sharedSearch.setScope(sharedSearchScope)
        growth.setScope(sharedSearchScope, checking: isChecking && !switchingDatabase,
                        resumeSection: section == .growth)
        capture.setContext(scope: sharedSearchScope, timeZone: focus.calendarZone.identifier)
    }
    private var lastAutomaticCheck: Date?

    public init(client: CoreClient, isDevelopment: Bool, preferences: UserDefaults?,
                expectedProfile: String? = nil, reminderCenter: (any ReminderCenter)? = nil,
                offlineDirectory: URL? = nil, reminderNow: @escaping @MainActor () -> Date = { Date() }) {
        self.client = client
        self.expectedProfile = expectedProfile ?? (isDevelopment ? "dev" : "prod")
        self.offline = OfflineWorkspace(profile: self.expectedProfile, directory: offlineDirectory)
        self.focus = FocusModel(client: client, preferences: preferences)
        self.planner = PlannerModel(client: client)
        self.isDevelopment = isDevelopment
        self.preferences = preferences
        self.inbox = InboxModel(client: client)
        self.people = DirectoryModel(kind: .people, client: client)
        self.projects = DirectoryModel(kind: .projects, client: client)
        self.meetings = MeetingModel(client: client, isPrivate: false)
        self.quarter = QuarterModel(client: client, isPrivate: false)
        self.growth = GrowthModel(client: client)
        self.personal = PersonalModel(client: client)
        self.personalMeetings = MeetingModel(client: client, isPrivate: true)
        self.personalQuarter = QuarterModel(client: client, isPrivate: true)
        self.capture = QuickEntryModel(api: client, parser: EntryParser { try await client.parseEntry($0) })
        self.hotKey = QuickEntryHotKey(preferences: preferences, registrar: CarbonHotKeyRegistration())
        self.transfer = TransferModel(client: client, preferences: preferences)
        self.overview = OverviewModel(client: client)
        self.sharedSearch = SharedSearchModel(client: client)
        self.reminders = ReminderCoordinator(client: client, center: reminderCenter, preferences: preferences,
                                             profile: self.expectedProfile, now: reminderNow)
        #if DEBUG
        self.developer = DeveloperModel(client: client)
        #endif
        self.appearance = preferences?.string(forKey: "trace.appearance")
            .flatMap(TraceAppearance.init(rawValue:)) ?? .system
        self.controlAccent = preferences?.string(forKey: "trace.controlAccent")
            .flatMap(TraceControlAccent.init(rawValue:)) ?? .blue
        offline.onChange = { [weak self] in self?.scheduleOfflineRefresh() }
        inbox.onMutation = { [weak self] in
            self?.reminders.requestSync()
            self?.scheduleOfflineRefresh()
        }
        focus.onMutation = inbox.onMutation
        focus.onTimeZoneChange = { [weak self] zone in
            self?.reminders.updateTimeZone(zone)
            self?.capture.setContext(scope: self?.sharedSearchScope, timeZone: zone.identifier)
        }
        reminders.updateTimeZone(focus.calendarZone)
    }

    public var canRefresh: Bool {
        !closing && !offline.isSyncing && !isChecking && !transfer.busy && !importBusy && !planner.saving && !inbox.batchBusy
            && growth.editor == nil
    }

    public var isChecking: Bool {
        if case .checking = connection { return true }
        return false
    }

    public func activateAppearance() {
        appearance.apply()
    }

    public func startIfNeeded() async {
        if case .waiting = connection {
            await refresh()
        }
    }

    public func refresh() async {
        guard canRefresh else { return }
        attempts += 1
        healthProblem = nil
        connection = .checking
        do {
            let hello = try await client.hello()
            guard hello.protocolVersion == 1, hello.profile == expectedProfile else {
                throw CoreClientError.protocolViolation
            }
            self.hello = hello
            let health = try await client.health()
            guard health.profile == hello.profile else {
                throw CoreClientError.protocolViolation
            }
            guard !closing else { return }
            if health.connected {
                guard health.schema == 3, let workspace = health.workspace else {
                    throw CoreClientError.protocolViolation
                }
                let scope = SharedSearchScope(workspace: workspace, database: health.database)
                if let lastKnownScope, lastKnownScope != scope {
                    section = .overview
                    resetWorkspaceCaches(preserveDraft: false)
                    meetingCalendarDate = Date()
                    capture.databaseChanged()
                }
                lastKnownScope = scope
                replica = health.sync
                connection = .connected(health)
                await client.finishWorkspaceRefresh()
                reminders.setScope(Self.reminderScope(health))
                reminders.setOffline(false)
                if reminders.scope != nil && !switchingDatabase { reminders.requestSync() }
            } else {
                guard health.schema == nil, health.workspace == nil, let problem = health.error else {
                    throw CoreClientError.protocolViolation
                }
                healthProblem = problem
                connection = .unavailable(problem.message)
                // A rollback can select a valid v1 database. Its identity is no longer
                // ambiguous and the only available maintenance action is its upgrade.
                if problem.code == "DB_UPGRADE_REQUIRED" {
                    await client.finishWorkspaceRefresh()
                }
            }
        } catch is CancellationError {
            if !closing { connection = .waiting }
        } catch let error as CoreClientError {
            if !closing { connection = .unavailable(error.errorDescription ?? "Компонент Orbit недоступен.") }
        } catch {
            if !closing { connection = .unavailable("Не удалось проверить подключение к хранилищу.") }
        }
        if case .unavailable = connection { reminders.setOffline(true) }
        updateOfflineConnection()
    }

    private func updateOfflineConnection() {
        guard !closing, showsLegacyJournal else { return }
        guard !switchingDatabase, case .connected(let health) = connection else {
            offline.connect(nil)
            return
        }
        let scope = Self.reminderScope(health)
        if let scope, let replica {
            guard replica.state == "synced", let remote = replica.peerWorkspace, let db = replica.peerDatabase else {
                offline.connect(nil)
                return
            }
            offline.recover(from: ReminderScope(profile: health.profile, workspace: remote, database: db), into: scope)
        }
        offline.connect(scope)
        scheduleOfflineRefresh()
    }

    func scheduleOfflineRefresh() {
        guard showsLegacyJournal, !closing, !offline.isPaused, !offline.isSyncing else { return }
        offlineRefresh?.cancel()
        offlineRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            await self?.exchangeOffline(explicit: false)
        }
    }

    // Monitor PostgreSQL independently of Notification Center and of internet reachability.
    func monitorOffline() async {
        // A direct connection without a journal has no replica to poll. Its
        // empty journal scope is not a database change and must not dismiss sheets.
        guard nativeStorage || offline.enabled else { return }
        var ticks = 0
        while !Task.isCancelled && !closing {
            do {
                try await Task.sleep(for: .seconds(nativeStorage ? 4 : 15))
                guard workspaceIdle, !offline.isSyncing else { continue }
                let health = try await client.reminderHealth()
                guard workspaceIdle, !offline.isSyncing else { continue }
                let scope = Self.reminderScope(health)
                if let sync = health.sync, case .connected(let previous) = connection,
                   Self.reminderScope(previous) == scope {
                    if replica?.generation != sync.generation {
                        // Defer invalidation while editing. Never replace a draft with an incoming change.
                        guard !inbox.busy, !inbox.hasChanges, !people.busy, !projects.busy else { continue }
                        switch section {
                        case .people: await people.refresh()
                        case .projects: await projects.refresh()
                        case .inbox: await inbox.refresh()
                        case .focus: await focus.refresh()
                        case .planner: await planner.refresh(scope: sharedSearchScope, preservingResult: true)
                        case .meetings:
                            await meetings.loadPeople()
                            if meetings.person != nil { await meetings.load() }
                        case .personal where personalOpen:
                            await personal.loadPeople()
                            await personal.load()
                        case .growth where growth.editor == nil: await growth.load()
                        case .quarter: await quarter.refresh()
                        default: break
                        }
                        entryChange += 1
                        sharedSearch.reset()
                        reminders.requestSync()
                    }
                    if replica != sync {
                        replica = sync
                        updateOfflineConnection()
                    }
                    if !hasLegacyEdits || sync.state != "synced" { continue }
                }
                let activeScope: ReminderScope?
                if case .connected(let current) = connection {
                    activeScope = Self.reminderScope(current)
                } else {
                    activeScope = nil
                }
                if scope != activeScope || health.connected != canExport {
                    await refresh()
                    continue
                }
                ticks += 1
                if scope != nil && !offline.isPaused &&
                    (offline.pendingCount > offline.conflictCount || offline.lastSync == nil ||
                     offline.presented || ticks.isMultiple(of: 8)) {
                    await exchangeOffline(explicit: false)
                }
            } catch CoreClientError.busy { continue }
            catch is CancellationError { return }
            catch { if canRefresh { await refresh() } }
        }
    }

    func syncOffline() async {
        guard workspaceIdle, !offline.isSyncing else { return }
        if !offline.isConnected || !canExport { await refresh() }
        await exchangeOffline(explicit: true)
    }

    func bindOffline(to scope: ReminderScope) async {
        guard workspaceIdle, case .connected(let health) = connection,
              scope == Self.reminderScope(health) else { return }
        do { try offline.bind(to: scope) } catch { return }
        await exchangeOffline(explicit: true)
    }

    private func exchangeOffline(explicit: Bool) async {
        guard workspaceIdle, !offline.isSyncing, !inbox.busy,
              case .connected(let health) = connection,
              let scope = Self.reminderScope(health), scope == offline.connectedScope else { return }
        if await offline.sync(client: client, explicit: explicit, journalOnly: nativeStorage), !closing,
           offline.connectedScope == scope {
            entryChange += 1
            sharedSearch.reset()
            overview.reset()
            reminders.requestSync()
        }
        if !offline.isConnected && canExport && canRefresh { await refresh() }
    }

    private func resetWorkspaceCaches(preserveDraft: Bool) {
        navigationEpoch += 1
        linkedEntryOrigin = nil
        overview.reset()
        transfer.clearPreview()
        if !preserveDraft || !inbox.hasChanges { inbox.reset() }
        inbox.resources.reset()
        focus.reset()
        planner.reset()
        people.reset()
        projects.reset()
        meetings.reset()
        quarter.reset()
        growth.lock(leave: true)
        resetPersonal()
    }

    func preparedMeetingDidChange() {
        entryChange += 1
        sharedSearch.reset()
        overview.reset()
    }

    func importDidFinish() {
        resetWorkspaceCaches(preserveDraft: true)
        sharedSearch.reset()
        entryChange += 1
        reminders.requestSync()
    }

    private static func reminderScope(_ health: CoreHealth) -> ReminderScope? {
        guard health.connected, let workspace = health.workspace, let database = health.database else { return nil }
        return ReminderScope(profile: health.profile, workspace: workspace, database: database)
    }

    public func connectReminderWindow(_ present: @escaping @MainActor () -> Void) {
        presentReminderWindow = present
    }

    public func pollReminders() async {
        guard !closing, !switchingDatabase, !importBusy, reminders.needsLiveUpdates else { return }
        do {
            let health = try await client.reminderHealth()
            guard !closing, !switchingDatabase, !isChecking else { return }
            let actual = Self.reminderScope(health)
            if let actual, actual != reminders.scope || !canExport {
                await refresh()
            } else if actual != nil {
                reminders.setOffline(false)
                reminders.updateTimeZone(focus.calendarZone)
                reminders.requestSync()
            } else {
                reminders.setOffline(true)
            }
        } catch CoreClientError.busy {
            // A user operation already owns the channel.
        } catch is CancellationError {
        } catch {
            if !closing && !switchingDatabase && !isChecking { reminders.setOffline(true) }
        }
    }

    public func watchReminders() async {
        do {
            while !Task.isCancelled && !closing {
                try await Task.sleep(for: .seconds(45))
                await pollReminders()
            }
        } catch {}
    }

    public func canPresentReminder(_ payload: ReminderPayload) async -> Bool {
        guard reminders.settings.enabled else { return false }
        return await verifiedReminderEntry(payload) != nil
    }

    private func verifiedReminderEntry(_ payload: ReminderPayload) async -> TraceEntry? {
        guard reminders.scope == payload.scope, !closing, !switchingDatabase else { return nil }
        do {
            let health = try await client.health()
            guard Self.reminderScope(health) == payload.scope,
                  reminders.scope == payload.scope, !switchingDatabase, !closing else { return nil }
            let entry = try await client.readEntry(id: payload.entryId, isPrivate: false)
            guard !switchingDatabase, !closing, reminders.isCurrent(payload, for: entry) else { return nil }
            return entry
        } catch { return nil }
    }

    public func handleReminder(_ action: ReminderAction, payload: ReminderPayload) async -> Bool {
        guard !handlingReminder, !closing, !switchingDatabase, !importBusy, !planner.saving,
              reminders.settings.enabled else { return false }
        handlingReminder = true
        defer { handlingReminder = false }
        if case .waiting = connection { await startIfNeeded() }
        let deadline = ContinuousClock.now + .seconds(6)
        while isChecking && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(35)) } catch { return false }
        }
        guard let entry = await verifiedReminderEntry(payload) else {
            reminders.requestSync()
            return false
        }
        switch action {
        case .open:
            guard !inbox.hasChanges, !inbox.busy, canNavigateWorkspace else { return false }
            presentReminderWindow?()
            await openLinkedEntry(EntryDestination(entry))
            return section == .inbox && inbox.selected?.id == payload.entryId
        case .snooze:
            return await reminders.snooze(payload)
        case .complete:
            guard !inbox.hasChanges, !importBusy, !inbox.batchBusy else { return false }
            do {
                _ = try await client.markEntry(entry, completed: true)
                entryChange += 1
                if section == .inbox { await inbox.refresh() }
                if section == .focus { await focus.refresh() }
                if section == .planner { await planner.refresh(scope: sharedSearchScope) }
                reminders.dismissNotification(payload.identifier)
                await reminders.reconcile()
                return true
            } catch {
                reminders.requestSync()
                return false
            }
        }
    }

    var history: [String] {
        if case .connected(let health) = connection { return health.history ?? [] }
        return []
    }

    var overviewDatabase: String? {
        if case .connected(let health) = connection { return health.database ?? health.workspace?.uuidString }
        return nil
    }

    var canExport: Bool {
        if case .connected = connection { return true }
        return false
    }

    public var automaticBackupsEnabled: Bool { preferences != nil }

    public func scheduleAutomaticBackups() async {
        guard preferences != nil else { return }
        do {
            try await Task.sleep(for: .seconds(15))
            while !Task.isCancelled && !closing {
                let alreadyChecked = lastAutomaticCheck.map(Calendar.current.isDateInToday) ?? false
                if !alreadyChecked && NSApplication.shared.isActive {
                    await retryAutomaticBackup()
                }
                try await Task.sleep(for: .seconds(60))
            }
        } catch {}
    }

    func retryAutomaticBackup() async {
        guard !closing, canExport, !transfer.busy, !importBusy, !planner.saving, !inbox.batchBusy else { return }
        lastAutomaticCheck = Date()
        _ = await transfer.runAutomaticBackup()
    }

    private var workspaceIdle: Bool {
        !closing && !isChecking && !transfer.busy && !importBusy && !switchingDatabase
            && !handlingReminder && !capture.saving && !planner.saving && !inbox.batchBusy
    }

    var canSwitchDatabase: Bool { workspaceIdle && !offline.isSyncing && !inbox.hasChanges }

    func canPrepareMeeting(_ id: UUID) -> Bool {
        workspaceIdle && !inbox.busy && (!inbox.hasChanges || inbox.selection != id)
    }

    func applyPlannerChange(_ change: PlannerChange) async {
        guard section == .planner, !closing, !importBusy, !switchingDatabase,
              let scope = sharedSearchScope, scope == change.scope else { return }
        guard !transfer.busy, !capture.saving, !handlingReminder else {
            planner.reportBusy()
            return
        }
        let draftID = inbox.hasChanges ? inbox.selection : nil
        guard let result = await planner.apply(change, protecting: draftID), scope == sharedSearchScope else { return }
        if result.changed > 0 || result.uncertain {
            entryChange += 1
            overview.reset()
            focus.reset()
            sharedSearch.reset()
            reminders.requestSync()
        }
        await planner.refresh(scope: scope, preservingResult: true)
    }

    func restoreBackup() async {
        guard canSwitchDatabase else { return }
        switchingDatabase = true
        defer { switchingDatabase = false }
        reminders.setScope(nil)
        await reminders.reconcile()
        _ = await transfer.restore()
        await refresh()
    }

    func rollbackBackup(to database: String) async {
        guard canSwitchDatabase else { return }
        switchingDatabase = true
        defer { switchingDatabase = false }
        reminders.setScope(nil)
        await reminders.reconcile()
        _ = await transfer.rollback(to: database)
        await refresh()
    }

    public func connectQuickEntry(_ present: @escaping @MainActor () -> Void) {
        presentQuickEntry = present
        hotKey.start { [weak self] in self?.openQuickEntry() }
    }

    public func openQuickEntry() {
        presentQuickEntry?()
    }

    func revealPersonal() {
        guard canNavigateWorkspace else { return }
        personalOpen = true
        personal.open()
        personalMeetings.open()
        personalQuarter.open()
        section = .personal
    }

    public func closePersonal() {
        if section == .growth {
            growth.lock(leave: true)
            section = .overview
        }
        if section == .personal {
            section = .overview
        } else {
            resetPersonal()
        }
    }

    private func resetPersonal() {
        personalOpen = false
        personal.reset()
        personalMeetings.reset()
        personalQuarter.reset()
    }

    func openLinkedEntry(_ destination: EntryDestination, scope: SharedSearchScope? = nil,
                         discardDraft: Bool = false) async {
        guard !destination.isPrivate, !switchingDatabase, !importBusy, !inbox.batchBusy, !planner.saving,
              matchesSearchScope(scope) else { return }
        let source = section ?? .overview
        navigationEpoch += 1
        let request = navigationEpoch
        guard await canContinueNavigation(request, busy: { self.inbox.busy }), matchesSearchScope(scope) else { return }
        if inbox.selected?.id == destination.id && (inbox.hasChanges || scope != nil) {
            guard inbox.selected?.isPrivate == false else { return }
        } else {
            guard !inbox.hasChanges || discardDraft else { return }
            await inbox.reveal(id: destination.id, isPrivate: destination.isPrivate, completed: destination.completed)
        }
        guard request == navigationEpoch, !closing, !Task.isCancelled, !switchingDatabase, !importBusy,
              !inbox.batchBusy, !planner.saving, matchesSearchScope(scope) else { return }
        linkedEntryOrigin = scope == nil && source != .inbox && inbox.selected?.id == destination.id
            ? EntryOrigin(section: source, entryID: destination.id) : nil
        detailReveal += 1
        section = .inbox
    }

    func openLinkedGrowth(_ id: UUID, scope: SharedSearchScope) {
        guard !closing, !switchingDatabase, !importBusy, !inbox.batchBusy, !planner.saving,
              scope == sharedSearchScope else { return }
        navigationEpoch += 1
        section = .growth
        guard section == .growth else { return }
        growth.requestAccess(to: id)
    }

    func openLinkedPerson(_ id: UUID, scope: SharedSearchScope? = nil) async {
        await openLinkedDirectory(id, directory: people, section: .people, scope: scope)
    }

    func openLinkedProject(_ id: UUID, scope: SharedSearchScope? = nil) async {
        await openLinkedDirectory(id, directory: projects, section: .projects, scope: scope)
    }

    private func openLinkedDirectory(_ id: UUID, directory: DirectoryModel, section: WorkspaceSection,
                                     scope: SharedSearchScope?) async {
        guard !switchingDatabase, !importBusy, !inbox.batchBusy, matchesSearchScope(scope) else { return }
        navigationEpoch += 1
        let request = navigationEpoch
        guard await canContinueNavigation(request, busy: { directory.busy }), matchesSearchScope(scope) else { return }
        if scope == nil || directory.selected?.id != id {
            await directory.open(id, clearSelectionOnFailure: scope != nil)
        }
        guard request == navigationEpoch, !closing, !Task.isCancelled, matchesSearchScope(scope) else { return }
        detailReveal += 1
        self.section = section
    }

    private func matchesSearchScope(_ scope: SharedSearchScope?) -> Bool {
        scope == nil || scope == sharedSearchScope
    }

    private func canContinueNavigation(_ request: Int, busy: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while request == navigationEpoch && busy() && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(35))
        }
        return request == navigationEpoch && !closing && !switchingDatabase && !importBusy && !Task.isCancelled && !busy()
    }

    func saveQuickEntry() async -> Bool {
        guard !closing, !transfer.busy, !isChecking, !switchingDatabase, !importBusy,
              !planner.saving, !inbox.batchBusy else { return false }
        let previous = capture.appliedSuggestion
        capture.setContext(scope: sharedSearchScope, timeZone: focus.calendarZone.identifier)
        guard previous == capture.appliedSuggestion else { return false }
        let request = navigationEpoch
        guard let result = await capture.save() else { return false }
        if !result.isPrivate {
            entryChange += 1
            reminders.requestSync()
        }
        if !result.isPrivate && !inbox.hasChanges && request == navigationEpoch && canNavigateWorkspace {
            section = .inbox
            await inbox.reveal(id: result.id, isPrivate: result.isPrivate)
        }
        return true
    }

    public var canSaveInboxEntry: Bool {
        section == .inbox && !switchingDatabase && !importBusy && !inbox.busy && !inbox.resources.busy && inbox.conflictingVersion == nil
            && inbox.hasChanges && inbox.editor.isValid
    }

    public private(set) var workspaceIsKey = false
    public private(set) var workspaceEditingText = false
    private weak var workspaceWindow: NSWindow?

    public private(set) var workspaceSheetPresented = false

    public var canNavigateWorkspace: Bool {
        !importBusy && !switchingDatabase && !planner.saving && !workspaceSheetPresented && !inbox.batchBusy
            && workspaceWindow?.attachedSheet == nil && !commandPalettePresented
    }

    public func trackWorkspaceSheet(_ isPresented: Bool) {
        workspaceSheetPresented = isPresented
    }

    public func attachWorkspaceWindow(_ window: NSWindow) {
        workspaceWindow = window
    }

    func workspaceWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === workspaceWindow else { return }
        growth.lock(leave: true)
    }

    public func trackWorkspaceResponder(_ window: NSWindow) {
        guard window === workspaceWindow else { return }
        workspaceEditingText = (window.firstResponder as? NSTextView)?.isEditable == true
    }

    public func trackWorkspaceWindow(_ window: NSWindow?, isKey: Bool) {
        if isKey { workspaceWindow = window }
        if isKey || window === workspaceWindow { workspaceIsKey = isKey }
    }

    public var canSaveFocusedInboxEntry: Bool {
        guard workspaceIsKey, canSaveInboxEntry, canNavigateWorkspace, let window = workspaceWindow else {
            return false
        }
        return NSApp.keyWindow === window && window.sheetParent == nil
    }

    public func saveFocusedInboxEntry() async {
        guard canSaveFocusedInboxEntry else { return }
        await inbox.saveEdit()
    }

    public func close() async {
        closing = true
        offlineRefresh?.cancel()
        offline.connect(nil)
        linkedEntryOrigin = nil
        navigationHistory.clear()
        planner.reset()
        growth.lock(leave: true)
        resetPersonal()
        overview.reset()
        hotKey.close()
        await client.close()
    }

    #if DEBUG
    public func configureFocusTest(timeZone: String) {
        focus.zone = timeZone
        section = .focus
    }

    public var focusTestRows: [String: [String]]? {
        guard focus.didLoad, !focus.busy, focus.error == nil else { return nil }
        return Dictionary(uniqueKeysWithValues: FocusGroup.allCases.map { group in
            (group.rawValue, focus.groups[group, default: []].map { $0.id.uuidString.lowercased() })
        })
    }

    public func openFocusTestEntry(_ id: UUID) async -> (entry: Bool, project: Bool, owner: Bool) {
        guard let entry = focus.groups.values.lazy.flatMap({ $0 }).first(where: { $0.id == id }),
              let project = entry.projectId, let owner = entry.ownerId else {
            return (false, false, false)
        }
        await openLinkedEntry(EntryDestination(entry))
        let entryOpened = inbox.selected?.id == id && section == .inbox
        await finishTestNavigation()
        await openLinkedProject(project)
        let projectOpened = projects.selected?.id == project && section == .projects
        await finishTestNavigation()
        await openLinkedPerson(owner)
        let ownerOpened = people.selected?.id == owner && section == .people
        return (entryOpened, projectOpened, ownerOpened)
    }

    private func finishTestNavigation() async {
        try? await Task.sleep(for: .milliseconds(80))
        let deadline = ContinuousClock.now + .seconds(3)
        while inbox.busy || inbox.resources.busy || people.busy || projects.busy {
            if ContinuousClock.now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    public func stageQuickEntryTestDraft() {
        capture.draft.body = "Синтетический черновик для проверки быстрого ввода"
    }

    public var quickEntryTestDraftSurvived: Bool {
        capture.awaitingConfirmation && capture.error != nil &&
            capture.draft.body == "Синтетический черновик для проверки быстрого ввода"
    }

    #endif

    #if DEBUG || TRACE_RELEASE_SMOKE
    public func childIdentifier() async -> Int32? {
        await client.childIdentifier()
    }
    #endif
}
