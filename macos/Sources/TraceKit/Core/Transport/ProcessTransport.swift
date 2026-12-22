import Darwin
import Foundation

// Owns one child and its three pipes. The client serializes child replacement.
final class ProcessTransport: @unchecked Sendable {
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    let diagnostics = Pipe()
    private let reader = DispatchQueue(label: "trace.core.stdout")
    private let diagnosticReader = DispatchQueue(label: "trace.core.stderr")
    private let writer = DispatchQueue(label: "trace.core.stdin")
    private let exited: AsyncStream<Void>

    init(executable: URL, arguments: [String], environment: [String: String]?) throws {
        let (stream, exitSignal) = AsyncStream.makeStream(of: Void.self)
        exited = stream
        process.terminationHandler = { _ in exitSignal.finish() }
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        // A child can exit between scheduling a write and entering the kernel.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw CoreClientError.helperUnavailable
        }
        do {
            try process.run()
        } catch {
            throw CoreClientError.helperUnavailable
        }
    }

    func read(diagnostic: Bool = false) async throws -> Data? {
        let queue = diagnostic ? diagnosticReader : reader
        let handle = (diagnostic ? diagnostics : output).fileHandleForReading
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                var bytes = [UInt8](repeating: 0, count: 8192)
                let size = bytes.withUnsafeMutableBytes { buffer in
                    var count: Int
                    repeat {
                        count = Darwin.read(handle.fileDescriptor, buffer.baseAddress, buffer.count)
                    } while count == -1 && errno == EINTR
                    return count
                }
                if size < 0 {
                    continuation.resume(throwing: CoreClientError.processEnded)
                } else {
                    continuation.resume(returning: size == 0 ? nil : Data(bytes.prefix(size)))
                }
            }
        }
    }

    func write(_ frame: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.async {
                continuation.resume(with: Result { try self.input.fileHandleForWriting.write(contentsOf: frame) })
            }
        }
    }

    func stop(graceful: Bool, maintenance: Bool) async {
        if graceful {
            await closeInput()
            await waitForExit(grace: .seconds(1))
        }
        if process.isRunning {
            process.terminate()
            await waitForExit(grace: maintenance ? .seconds(12) : .milliseconds(400))
        }
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
        }
        for await _ in exited {}
        if !graceful {
            await closeInput()
        }
    }

    private func closeInput() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.async {
                try? self.input.fileHandleForWriting.close()
                continuation.resume()
            }
        }
    }

    private func waitForExit(grace: Duration) async {
        let deadline = ContinuousClock.now + grace
        while process.isRunning && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
