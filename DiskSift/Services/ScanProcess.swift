import Darwin
import Foundation

enum ScanProcess {
    /// How long a command may run. Spotlight answers within seconds. When its index is
    /// being rebuilt it may not answer at all, and a scan that waits for it never ends.
    static let defaultTimeout: TimeInterval = 120

    /// Drain stdout while waiting, discard stderr, and reap children on cancellation.
    /// A noisy command must never fill a pipe and stall the inventory indefinitely.
    /// A command that runs longer than `timeout` seconds is killed and counts as failed.
    static func output(executable: String, arguments: [String], timeout: TimeInterval = defaultTimeout) throws -> Data {
        try Task.checkCancellation()
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let terminated = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in terminated.signal() }
        try process.run()
        let buffer = OutputBuffer()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { reader.leave() }
            while true {
                let chunk = pipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
            }
        }
        // Wake immediately on exit; the short wait only bounds cancellation latency.
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while terminated.wait(timeout: .now() + .milliseconds(20)) == .timedOut {
            let timedOut = ProcessInfo.processInfo.systemUptime >= deadline
            if Task.isCancelled || timedOut {
                // These are read-only system commands with no state to flush.
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
                reader.wait()
                if Task.isCancelled { throw CancellationError() }
                throw CocoaError(.fileReadUnknown)
            }
        }
        process.waitUntilExit()
        reader.wait()
        try Task.checkCancellation()
        guard process.terminationStatus == 0, !buffer.overflow else { throw CocoaError(.fileReadUnknown) }
        return buffer.data
    }
}

private final class OutputBuffer: @unchecked Sendable {
    // Only the reader writes; the caller reads after joining the reader group.
    var data = Data()
    var overflow = false

    func append(_ chunk: Data) {
        guard data.count + chunk.count <= 32 * 1_024 * 1_024 else {
            overflow = true
            return
        }
        data.append(chunk)
    }
}
