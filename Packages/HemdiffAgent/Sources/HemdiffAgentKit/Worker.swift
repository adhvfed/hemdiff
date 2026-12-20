import Foundation
import HemdiffCore

/// A lock-backed flag can be checked from synchronous directory/process adapters.
final class CancellationFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  var cancelled: Bool { lock.withLock { value } }
  func cancel() { lock.withLock { value = true } }
}

/// The service is created and used on one detached worker per admitted operation.
/// No non-Sendable service instance crosses actor boundaries. Disconnect prevents
/// new work, cancels the current operation, and drains it before process exit.
public actor ServiceWorker {
  private let directory: URL
  private let session = CancellationFlag()
  private var active = false
  /// Calls of `runReadOnly` that have not returned.
  private var readers = 0
  private var waiting: [UUID] = []
  private var current: CancellationFlag?
  private var idleWaiters: [CheckedContinuation<Void, Never>] = []
  public init(directory: URL) { self.directory = directory }

  public func run<T: Sendable>(
    _ body: @escaping @Sendable (AgentArtifactService, @Sendable () -> Bool) throws -> T
  ) async throws -> T {
    guard !session.cancelled else { throw CancellationError() }
    guard waiting.count < 8 else {
      throw CommandError.invalid(
        "Hemdiff's operation queue is full; retry after current work finishes")
    }
    let ticket = UUID()
    waiting.append(ticket)
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    do {
      while active || waiting.first != ticket {
        try Task.checkCancellation()
        guard !session.cancelled else { throw CancellationError() }
        guard ContinuousClock.now < deadline else {
          throw CommandError.invalid(
            "Timed out waiting for the current Hemdiff operation; retry later")
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      try Task.checkCancellation()
      guard !session.cancelled else { throw CancellationError() }
    } catch {
      waiting.removeAll { $0 == ticket }
      resumeIdleWaiters()
      throw error
    }
    waiting.removeFirst()
    active = true
    let request = CancellationFlag()
    current = request
    let session = self.session
    let directory = self.directory
    defer {
      active = false
      current = nil
      resumeIdleWaiters()
    }
    let task = Task.detached {
      let cancelled: @Sendable () -> Bool = {
        request.cancelled || session.cancelled || Task.isCancelled
      }
      if cancelled() { throw CancellationError() }
      let service = try AgentArtifactService(stateDirectory: directory)
      return try body(service, cancelled)
    }
    return try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      request.cancel()
      task.cancel()
    }
  }
  /// Runs a call that only reads and needs no state lock, such as `status` and `disk_space`,
  /// at once and beside the queue. An agent on a full disk makes these calls while a long scan
  /// or delete runs.
  public func runReadOnly<T: Sendable>(
    _ body: @escaping @Sendable (AgentArtifactService) throws -> T
  ) async throws -> T {
    guard !session.cancelled else { throw CancellationError() }
    readers += 1
    defer {
      readers -= 1
      resumeIdleWaiters()
    }
    let directory = self.directory
    let task = Task.detached {
      try body(AgentArtifactService(stateDirectory: directory))
    }
    return try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
  }
  /// Returns when the current operation, every queued one and every read have ended. It waits the same
  /// way when the calling task is cancelled, as it is when stdin closes during a delete.
  public func shutdown() async {
    session.cancel()
    current?.cancel()
    guard active || !waiting.isEmpty || readers > 0 else { return }
    await withCheckedContinuation { idleWaiters.append($0) }
  }
  private func resumeIdleWaiters() {
    guard !active, waiting.isEmpty, readers == 0 else { return }
    let waiters = idleWaiters
    idleWaiters = []
    for waiter in waiters { waiter.resume() }
  }
}
