import Foundation

public actor CoreClient {
    private struct Session {
        let generation: UUID
        let transport: ProcessTransport
        var framer = LineFramer()
    }

    private struct Pending {
        let id: String
        let continuation: CheckedContinuation<Data, Error>
        let deadline: Task<Void, Never>
        let progress: (@Sendable (TransferProgress) -> Void)?
        let maintenance: Bool
    }

    private let executable: URL
    private let arguments: [String]
    private let environment: [String: String]?
    private var session: Session?
    private var pending: Pending?
    private var retiring: Task<Void, Never>?
    private var closed = false
    private var requestInProgress = false
    private var backgroundReadInProgress = false
    private var waitingForBackgroundRead: CheckedContinuation<Void, Never>?
    private var interactiveScheduled = false
    private var awaitingWorkspaceRefresh = false
    private var importTask: Task<Data, Error>?

    public init(executable: URL, arguments: [String] = [], environment: [String: String]? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }

    public func hello() async throws -> CoreHello {
        try await request("hello", params: EmptyParams())
    }

    public func health() async throws -> CoreHealth {
        try await request("health", params: EmptyParams(), timeout: .seconds(45))
    }

    #if DEBUG || TRACE_RELEASE_SMOKE
    public func childIdentifier() -> Int32? {
        session?.transport.process.processIdentifier
    }
    #endif

    public func request<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String,
        params: Params,
        timeout: Duration = .seconds(5),
        progress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws -> Result {
        try await request(method, params: params, timeout: timeout, progress: progress, backgroundRead: false)
    }

    func reminderHealth() async throws -> CoreHealth {
        try await request("health", params: EmptyParams(), timeout: .seconds(45), progress: nil, backgroundRead: true)
    }

    func overviewRequest<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String, params: Params
    ) async throws -> Result {
        precondition(method == "focus.list" || method == "entries.list")
        return try await request(method, params: params, timeout: .seconds(5), progress: nil, backgroundRead: true)
    }

    func backgroundRequest<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String, params: Params
    ) async throws -> Result {
        try await request(method, params: params, timeout: .seconds(5), progress: nil, backgroundRead: true)
    }

    func sharedSearchRequest<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ params: Params
    ) async throws -> Result {
        try await request("search.shared", params: params, timeout: .seconds(5), progress: nil, backgroundRead: true)
    }

    #if DEBUG
    func developerDiagnostics() async throws -> DeveloperDiagnostics {
        try await request("dev.diagnostics", params: EmptyParams(), timeout: .seconds(5),
                          progress: nil, backgroundRead: true)
    }
    #endif

    // One foreground operation may follow a read. Never queue behind a write
    // or repeat an import whose transaction could already have committed.
    private func waitForBackgroundRead() async throws {
        guard waitingForBackgroundRead == nil else { throw CoreClientError.busy }
        await withCheckedContinuation { waitingForBackgroundRead = $0 }
        interactiveScheduled = false
        try Task.checkCancellation()
        guard !closed else { throw CoreClientError.closed }
    }

    private func request<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String, params: Params, timeout: Duration,
        progress: (@Sendable (TransferProgress) -> Void)?, backgroundRead: Bool
    ) async throws -> Result {
        try Task.checkCancellation()
        guard !closed else { throw CoreClientError.closed }
        if !backgroundRead && backgroundReadInProgress {
            try await waitForBackgroundRead()
        }
        guard !requestInProgress, !interactiveScheduled, importTask == nil else { throw CoreClientError.busy }
        if awaitingWorkspaceRefresh && method != "hello" && method != "health" {
            throw CoreClientError.busy
        }
        requestInProgress = true
        backgroundReadInProgress = backgroundRead
        defer {
            requestInProgress = false
            backgroundReadInProgress = false
            if let interactive = waitingForBackgroundRead {
                waitingForBackgroundRead = nil
                interactiveScheduled = true
                interactive.resume()
            }
        }
        while let retiring {
            await retiring.value
            try Task.checkCancellation()
            guard !closed else { throw CoreClientError.closed }
        }

        let id = UUID().uuidString
        var bytes = try JSONEncoder().encode(RPCRequest(id: id, method: method, params: params))
        guard bytes.count <= LineFramer.maxFrame else { throw CoreClientError.requestTooLarge }
        bytes.append(0x0A)
        let active = try openSession()

        let reply: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let deadline = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                        await self?.abort(id: id, reason: CoreClientError.timeout)
                    } catch {}
                }
                pending = Pending(id: id, continuation: continuation, deadline: deadline, progress: progress,
                                  maintenance: method.hasPrefix("backup."))
                // A lost reply can follow a committed database switch.
                if method == "backup.restore" || method == "backup.rollback" { awaitingWorkspaceRefresh = true }
                let frame = bytes
                Task.detached { [weak self] in
                    do {
                        try await active.transport.write(frame)
                    } catch {
                        await self?.abort(id: id, reason: CoreClientError.processEnded)
                    }
                }
            }
        } onCancel: {
            Task { await self.abort(id: id, reason: CancellationError()) }
        }

        do {
            let header = try JSONDecoder().decode(RPCHeader.self, from: reply)
            let response = try JSONDecoder().decode(RPCResponse<Result>.self, from: reply)
            if header.ok == true, let result = response.result, response.error == nil {
                return result
            }
            if header.ok == false, let problem = response.error, response.result == nil {
                throw problem
            }
            throw CoreClientError.protocolViolation
        } catch let problem as CoreProblem {
            throw problem
        } catch {
            if session?.generation == active.generation {
                retire(reason: CoreClientError.protocolViolation)
            }
            throw CoreClientError.protocolViolation
        }
    }

    var backgroundReadHasWaitingAction: Bool { waitingForBackgroundRead != nil }

    func finishWorkspaceRefresh() { awaitingWorkspaceRefresh = false }

    // The converter owns the profile until its process exits. In particular,
    // the Obsidian transaction needs an exclusive maintenance lock.
    func runImport(_ request: Data, profile: String) async throws -> Data {
        try Task.checkCancellation()
        guard !closed else { throw CoreClientError.closed }
        if backgroundReadInProgress {
            try await waitForBackgroundRead()
        }
        guard !requestInProgress, !interactiveScheduled, !awaitingWorkspaceRefresh,
              importTask == nil else { throw CoreClientError.busy }
        let contents = Bundle.main.bundleURL.appendingPathComponent("Contents")
        guard executable.standardizedFileURL == contents.appendingPathComponent("Helpers/trace-core").standardizedFileURL,
              arguments.isEmpty else { throw CoreClientError.helperUnavailable }
        let script = contents.appendingPathComponent("Resources/ImportKit/scripts/app_import.py")
        guard FileManager.default.isReadableFile(atPath: script.path) else {
            throw CoreClientError.helperUnavailable
        }
        let system = ProcessInfo.processInfo.environment
        var env: [String: String]
        var args = ["-I", "-B", script.path]
        #if DEBUG || TRACE_RELEASE_SMOKE
        guard profile == "test", let environment else { throw CoreClientError.helperUnavailable }
        env = environment
        args.append("--test")
        #else
        guard profile == "prod", environment == nil, Bundle.main.bundleIdentifier == "local.trace" else {
            throw CoreClientError.helperUnavailable
        }
        env = ["HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        #endif
        let paths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
                     "/Applications/Docker.app/Contents/Resources/bin"]
        env["PATH"] = paths.joined(separator: ":")
        for key in ["DOCKER_HOST", "DOCKER_CONTEXT"] where env[key] == nil {
            env[key] = system[key]
        }
        guard let python = paths.map({ $0 + "/python3" }).first(where: FileManager.default.isExecutableFile) else {
            throw CoreClientError.helperUnavailable
        }
        let childEnvironment = env
        let childArguments = args
        retire(reason: CoreClientError.busy, graceful: true)
        let task = Task.detached { [retiring] in
            await retiring?.value
            let child = try ProcessTransport(executable: URL(fileURLWithPath: python),
                                             arguments: childArguments, environment: childEnvironment)
            let diagnostics = Task.detached {
                while let data = try await child.read(diagnostic: true), !data.isEmpty {}
            }
            do {
                try await child.write(request)
                try child.input.fileHandleForWriting.close()
                var response = Data()
                while let data = try await child.read(), !data.isEmpty {
                    response.append(data)
                    guard response.count <= 8 * 1024 * 1024 else { throw CoreClientError.protocolViolation }
                }
                await child.stop(graceful: true, maintenance: true)
                _ = try await diagnostics.value
                guard child.process.terminationStatus == 0, !response.isEmpty else {
                    throw CoreClientError.processEnded
                }
                return response
            } catch {
                await child.stop(graceful: false, maintenance: true)
                throw error
            }
        }
        importTask = task
        defer { importTask = nil }
        return try await task.value
    }

    public func cancelMaintenance() async -> Bool {
        guard let pending, pending.maintenance, let session else { return false }
        do {
            var bytes = try JSONEncoder().encode(CancelRequest(id: pending.id))
            bytes.append(0x0A)
            try await session.transport.write(bytes)
        } catch {
            abort(id: pending.id, reason: CoreClientError.processEnded)
        }
        return true
    }

    // Stop accepting requests and release the child. EOF is graceful when the
    // connection is idle. An uncertain in-flight request is never replayed.
    public func close() async {
        closed = true
        _ = try? await importTask?.value
        let graceful = pending == nil
        retire(reason: CoreClientError.closed, graceful: graceful)
        await retiring?.value
    }

    private func openSession() throws -> Session {
        if let session { return session }
        let generation = UUID()
        let transport = try ProcessTransport(executable: executable, arguments: arguments, environment: environment)
        let active = Session(generation: generation, transport: transport)
        session = active

        Task.detached { [weak self] in
            do {
                while let data = try await transport.read(), !data.isEmpty {
                    await self?.consume(data, generation: generation)
                }
            } catch {}
            await self?.streamClosed(generation: generation)
        }

        Task.detached {
            // Drain independently. Diagnostics are deliberately neither retained nor printed.
            do {
                while let data = try await transport.read(diagnostic: true), !data.isEmpty {}
            } catch {}
        }
        return active
    }

    private func consume(_ data: Data, generation: UUID) {
        guard session?.generation == generation else { return }
        do {
            let frames = try session?.framer.consume(data) ?? []
            for frame in frames {
                let header = try JSONDecoder().decode(RPCHeader.self, from: frame)
                guard header.v == 1, let pending, header.id == pending.id else {
                    throw CoreClientError.protocolViolation
                }
                if header.event == "progress", header.ok == nil {
                    pending.progress?(try JSONDecoder().decode(TransferProgress.self, from: frame))
                } else {
                    guard header.event == nil, header.ok != nil else {
                        throw CoreClientError.protocolViolation
                    }
                    finish(.success(frame))
                }
            }
        } catch {
            retire(reason: CoreClientError.protocolViolation)
        }
    }

    private func streamClosed(generation: UUID) {
        guard session?.generation == generation else { return }
        retire(reason: CoreClientError.processEnded, graceful: pending == nil)
    }

    private func abort(id: String, reason: Error) {
        guard pending?.id == id else { return }
        retire(reason: reason)
    }

    private func finish(_ result: Result<Data, Error>) {
        guard let active = pending else { return }
        pending = nil
        active.deadline.cancel()
        active.continuation.resume(with: result)
    }

    private func retire(reason: Error, graceful: Bool = false) {
        guard let transport = session?.transport else { return }
        let maintenance = pending?.maintenance == true
        session = nil
        finish(.failure(reason))
        retiring = Task.detached { [weak self] in
            await transport.stop(graceful: graceful, maintenance: maintenance)
            await self?.clearRetirement()
        }
    }

    private func clearRetirement() {
        retiring = nil
    }
}
