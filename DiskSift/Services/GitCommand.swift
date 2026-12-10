import Darwin
import Foundation

/// What one Git call printed, and how it exited.
struct GitOutput: Sendable {
    let status: Int32
    let standardOutput: Data
    let standardError: Data

    var text: String { String(decoding: standardOutput, as: UTF8.self) }

    /// The first non-empty line of stderr, short enough to show in a list row.
    var errorMessage: String {
        let line = String(decoding: standardError, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let line else { return "Git exited with status \(status)" }
        return line.count > 200 ? String(line.prefix(200)) + "…" : line
    }
}

enum GitCommandError: Error, Equatable, Sendable {
    case timedOut
    case couldNotStart(String)
    case outputTooLarge
}

/// Runs `/usr/bin/git` without touching the network, hooks or locks.
///
/// `GIT_OPTIONAL_LOCKS=0` keeps `git status` from rewriting the index, so a read
/// never races with an editor or agent working in the same checkout.
enum GitCommand {
    static let executable = "/usr/bin/git"
    static let defaultTimeout: Duration = .seconds(20)

    static func run(_ arguments: [String], in directory: String, timeout: Duration = defaultTimeout) async throws -> GitOutput {
        let options = ["-C", directory, "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"]
        return try await launch(executable: executable, arguments: options + arguments, environment: environment, timeout: timeout)
    }

    static var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        // Variables such as GIT_DIR or GIT_INDEX_FILE would point Git at another repository.
        for key in environment.keys where key.hasPrefix("GIT_") { environment.removeValue(forKey: key) }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        return environment
    }

    /// Runs a program, collects both output streams, and kills it on timeout or task cancellation.
    ///
    /// Someone waits for the answer, so the output is read at user-initiated priority. At a
    /// lower one, a machine that is busy building leaves the answer unread for many seconds.
    static func launch(executable: String, arguments: [String], environment: [String: String], timeout: Duration) async throws -> GitOutput {
        try Task.checkCancellation()
        let running = RunningProcess(executable: executable, arguments: arguments, environment: environment)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                running.start(continuation, timeout: timeout)
            }
        } onCancel: {
            running.stop(CancellationError())
        }
    }
}

private final class RunningProcess: @unchecked Sendable {
    // Every mutable field below is guarded by `lock`.
    private let lock = NSLock()
    private let process = Process()
    private var continuation: CheckedContinuation<GitOutput, Error>?
    private var stopError: Error?
    private var launched = false
    private var exited = false
    private var timer: DispatchWorkItem?
    private let standardOutput = CappedBuffer()
    private let standardError = CappedBuffer()

    init(executable: String, arguments: [String], environment: [String: String]) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
    }

    func start(_ continuation: CheckedContinuation<GitOutput, Error>, timeout: Duration) {
        lock.lock()
        if let stopError {
            lock.unlock()
            continuation.resume(throwing: stopError)
            return
        }
        self.continuation = continuation
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        let readers = DispatchGroup()
        readers.enter()
        readers.enter()
        process.terminationHandler = { [self] process in
            lock.lock()
            exited = true
            lock.unlock()
            readers.notify(queue: .global(qos: .userInitiated)) { self.finish(status: process.terminationStatus) }
        }
        do {
            try process.run()
        } catch {
            self.continuation = nil
            process.terminationHandler = nil
            lock.unlock()
            continuation.resume(throwing: GitCommandError.couldNotStart(error.localizedDescription))
            return
        }
        launched = true
        let timer = DispatchWorkItem { [weak self] in self?.stop(GitCommandError.timedOut) }
        self.timer = timer
        lock.unlock()
        Self.drain(outputPipe, into: standardOutput, group: readers)
        Self.drain(errorPipe, into: standardError, group: readers)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout.seconds, execute: timer)
    }

    /// Kills the process and answers the caller right away. Output still in flight is dropped.
    func stop(_ error: Error) {
        lock.lock()
        guard stopError == nil else { lock.unlock(); return }
        stopError = error
        if launched, !exited { kill(process.processIdentifier, SIGKILL) }
        let continuation = continuation
        self.continuation = nil
        timer?.cancel()
        timer = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    private func finish(status: Int32) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        timer?.cancel()
        timer = nil
        // The process holds its handler, and the handler holds this object. Without this
        // line the two keep each other, and the pipes of every command stay open.
        process.terminationHandler = nil
        lock.unlock()
        guard let continuation else { return }
        if standardOutput.overflow || standardError.overflow {
            continuation.resume(throwing: GitCommandError.outputTooLarge)
        } else {
            continuation.resume(returning: GitOutput(status: status, standardOutput: standardOutput.data, standardError: standardError.data))
        }
    }

    private static func drain(_ pipe: Pipe, into buffer: CappedBuffer, group: DispatchGroup) {
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            // Closed here, so the file does not stay open until the pipe object is let go.
            defer { try? pipe.fileHandleForReading.close() }
            while true {
                let chunk = pipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
            }
        }
    }
}

private final class CappedBuffer: @unchecked Sendable {
    // Only one reader writes; the result is read after that reader has left its group.
    private(set) var data = Data()
    private(set) var overflow = false

    func append(_ chunk: Data) {
        guard data.count + chunk.count <= 32 * 1_024 * 1_024 else {
            overflow = true
            return
        }
        data.append(chunk)
    }
}

private extension Duration {
    var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
