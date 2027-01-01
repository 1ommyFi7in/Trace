import AppKit
import LocalAuthentication
import Observation

@Observable
final class GrowthDraft: Identifiable {
    private(set) var original: GrowthRequest
    var draft: GrowthRequest
    private var submitted: GrowthRequest?
    var id: UUID { original.id }

    init(_ request: GrowthRequest) {
        original = request
        draft = request
    }

    convenience init(people: [TracePerson]) {
        let active = people.filter { $0.archivedAt == nil }
        let person = active.count == 1 ? active.first : nil
        self.init(GrowthRequest(personId: person?.id, professionFrom: person?.role ?? ""))
    }

    func selectPerson(_ person: TracePerson?) {
        guard draft.personId != person?.id else { return }
        draft.personId = person?.id
        draft.professionFrom = person?.role ?? ""
    }

    func recordSubmission(_ request: GrowthRequest) {
        submitted = request
    }

    func reconcile(with saved: GrowthRequest) {
        // A lock may have invalidated the reply after the helper committed the write.
        guard var sent = submitted, sent == draft, saved.id == id, sent.id == id,
              sent.revision == original.revision, saved.revision > 0,
              saved.revision - 1 == sent.revision else { return }
        sent = sent.normalized
        sent.revision = saved.revision
        sent.updatedAt = saved.updatedAt
        guard sent == saved else { return }
        original = saved
        draft.revision = saved.revision
        draft.updatedAt = saved.updatedAt
        submitted = nil
    }
}

@MainActor @Observable
final class GrowthModel {
    private let client: CoreClient
    private var sessionDeadline: ContinuousClock.Instant?
    private var expiryTask: Task<Void, Never>?
    private var sectionOpen = false
    private var generation = 0
    private var scope: SharedSearchScope?
    private var checkingScope = false
    private var pendingID: UUID?
    private(set) var accessRequest: Int?
    private var context: LAContext?
    var authenticated: Bool { sectionOpen && sessionIsValid }
    private(set) var checking = false
    private(set) var busy = false
    private(set) var error: String?
    private(set) var items: [GrowthRequest] = []
    private(set) var people: [TracePerson] = []
    var query = ""
    var status: GrowthStatus?
    var editor: GrowthDraft?
    var saveError: String?
    var canUnlock: Bool { scope != nil && !checkingScope && !checking && !authenticated }

    #if TRACE_RELEASE_SMOKE || DEBUG
    private var testTime: ContinuousClock.Instant?

    func advanceTime(seconds: Int) {
        precondition(seconds >= 0)
        testTime = now + .seconds(seconds)
        expireIfNeeded()
    }
    #endif

    private var now: ContinuousClock.Instant {
        #if TRACE_RELEASE_SMOKE || DEBUG
        if let testTime { return testTime }
        #endif
        return .now
    }

    private var sessionIsValid: Bool {
        guard let sessionDeadline else { return false }
        return now < sessionDeadline
    }

    #if TRACE_RELEASE_SMOKE
    var smokeApproved = false
    var smokeHoldLoading = false
    #elseif DEBUG
    var testAuthentication: (() async throws -> Bool)?
    #endif

    init(client: CoreClient) { self.client = client }

    func setScope(_ scope: SharedSearchScope?, checking: Bool = false, resumeSection: Bool = false) {
        let resume = checkingScope && !checking && resumeSection && self.scope == scope && sessionIsValid
        checkingScope = checking
        if checking {
            // A health probe temporarily removes the search scope. Keep only the
            // deadline until the helper confirms whether the database changed.
            let requested = pendingID
            leaveSection()
            pendingID = requested
            return
        }
        if resume { requestAccess(to: pendingID) }
        guard self.scope != scope else { return }
        lock(leave: true)
        self.scope = scope
    }

    func requestAccess(to id: UUID? = nil) {
        leaveSection()
        guard scope != nil, !checkingScope else { return }
        pendingID = id
        accessRequest = generation
    }

    func unlock() async {
        guard canUnlock, !Task.isCancelled else { return }
        if sessionIsValid {
            sectionOpen = true
            await load()
            return
        }
        let token = generation
        checking = true
        error = nil
        let attempt = LAContext()
        context = attempt
        defer {
            attempt.invalidate()
            if token == generation {
                if !authenticated { accessRequest = nil }
                checking = false
                context = nil
            }
        }
        do {
            let success = try await authenticate(attempt)
            try Task.checkCancellation()
            guard token == generation else { return }
            guard success else {
                error = "Не удалось подтвердить доступ. Повторите попытку с Touch ID или паролем Mac."
                return
            }
            startSession()
            sectionOpen = true
            checking = false
            await load()
        } catch {
            guard token == generation, !Task.isCancelled else { return }
            self.error = "Не удалось подтвердить доступ. Повторите попытку с Touch ID или паролем Mac."
        }
    }

    private func authenticate(_ attempt: LAContext) async throws -> Bool {
        #if TRACE_RELEASE_SMOKE
        return smokeApproved
        #else
        #if DEBUG
        if let testAuthentication { return try await testAuthentication() }
        #endif
        let token = generation
        let success = try await attempt.evaluatePolicy(
            .deviceOwnerAuthentication, localizedReason: "Чтобы просматривать заявки на Т-Рост"
        )
        // The system can deliver the reply before returning focus to the app.
        let deadline = ContinuousClock.now + .seconds(1)
        while success && token == generation && !NSApp.isActive && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        return success && NSApp.isActive
        #endif
    }

    private func startSession() {
        let duration = Duration.seconds(600)
        sessionDeadline = now + duration
        expiryTask?.cancel()
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.expireIfNeeded()
        }
    }

    private func expireIfNeeded() {
        guard sessionDeadline != nil, !sessionIsValid else { return }
        let requested = pendingID
        lock()
        pendingID = requested
    }

    func lock(leave: Bool = false) {
        sessionDeadline = nil
        expiryTask?.cancel()
        expiryTask = nil
        clearSection(leave: leave)
    }

    func leaveSection() {
        clearSection(leave: true)
    }

    private func clearSection(leave: Bool) {
        generation += 1
        accessRequest = nil
        pendingID = nil
        context?.invalidate()
        context = nil
        sectionOpen = false
        checking = false
        busy = false
        error = nil
        saveError = nil
        items = []
        people = []
        // Keep unsaved work behind the locked sheet until the next successful check.
        if leave { editor = nil }
        resetFilters()
    }

    func resetFilters() {
        query = ""
        status = nil
    }

    private func all<T>(token: Int, page: (UUID?) async throws -> DirectoryPage<T>) async throws -> [T] {
        var cursor: UUID?
        var items: [T] = []
        repeat {
            try Task.checkCancellation()
            guard generation == token, authenticated else { throw CancellationError() }
            let result = try await page(cursor)
            items += result.items
            cursor = result.nextCursor
        } while cursor != nil
        return items
    }

    func load() async {
        guard authenticated, !busy else { return }
        let token = generation
        busy = true
        error = nil
        defer { if token == generation { busy = false } }
        do {
            #if TRACE_RELEASE_SMOKE
            while smokeHoldLoading && token == generation && authenticated {
                try await Task.sleep(for: .milliseconds(20))
            }
            #endif
            let requests = try await all(token: token) { try await client.growthPage(cursor: $0) }
            let people = try await all(token: token) { try await client.people(.init(includeArchived: true, cursor: $0)) }
            guard token == generation, authenticated else { return }
            self.people = people.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            items = requests.sorted { $0.updatedAt > $1.updatedAt }
            if let pendingID {
                self.pendingID = nil
                editor = items.first { $0.id == pendingID }.map(GrowthDraft.init)
                if editor == nil { error = "Заявка больше недоступна. Обновите список." }
            } else if let editor, let saved = items.first(where: { $0.id == editor.id }) {
                editor.reconcile(with: saved)
            }
        } catch {
            if token == generation, authenticated { self.error = directoryMessage(error) }
        }
    }

    func person(_ item: GrowthRequest) -> TracePerson? { people.first { $0.id == item.personId } }

    var visible: [GrowthRequest] {
        items.filter { item in
            guard status == nil || status == item.status else { return false }
            let member = person(item)
            return LocalListFilter.includes(query, values: [
                member?.name ?? "", member?.subtitle ?? "",
                item.status.title, item.gradeFrom, item.gradeTo, item.professionFrom, item.professionTo,
                item.link, item.notes, item.materials
            ])
        }
    }

    func save(_ item: GrowthRequest) async {
        guard authenticated, !busy, item.validation == nil, item.personId != nil else { return }
        let token = generation
        busy = true
        saveError = nil
        editor?.recordSubmission(item)
        defer { if generation == token { busy = false } }
        do {
            let result = try await client.saveGrowth(item)
            guard token == generation, authenticated else { return }
            guard item.id == result.id else { throw CoreClientError.protocolViolation }
            items.removeAll { $0.id == item.id }
            items.insert(result, at: 0)
            if !visible.contains(where: { $0.id == item.id }) { resetFilters() }
            editor = nil
        } catch {
            guard token == generation, authenticated else { return }
            saveError = (error as? CoreProblem)?.code == "CONFLICT"
                ? "Заявка изменилась. Скопируйте правки, закройте форму и обновите список."
                : directoryMessage(error)
        }
    }
}
