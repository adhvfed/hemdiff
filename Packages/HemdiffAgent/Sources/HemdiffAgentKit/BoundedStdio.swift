import Foundation
import Logging
import MCP

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Wakes the stdin reader thread out of `poll` when the session ends.
private final class ReaderWake: @unchecked Sendable {
  let readEnd: Int32
  let writeEnd: Int32
  init() throws {
    var ends: [Int32] = [-1, -1]
    guard pipe(&ends) == 0 else { throw CommandError.invalid("Cannot create the stdin wake pipe") }
    for end in ends {
      _ = fcntl(end, F_SETFD, FD_CLOEXEC)
      _ = fcntl(end, F_SETFL, O_NONBLOCK)
    }
    (readEnd, writeEnd) = (ends[0], ends[1])
  }
  func signal() {
    var byte: UInt8 = 1
    _ = write(writeEnd, &byte, 1)
  }
  deinit {
    close(readEnd)
    close(writeEnd)
  }
}

/// The answer of async work, for a thread that blocks until it is there.
private final class BlockingAnswer: @unchecked Sendable {
  private let ready = DispatchSemaphore(value: 0)
  private var value = false
  /// Runs `body` and blocks the calling thread until it returns. Only for the reader
  /// thread, which is not a thread of Swift's cooperative pool.
  static func wait(_ body: @escaping @Sendable () async -> Bool) -> Bool {
    let answer = BlockingAnswer()
    Task {
      answer.value = await body()
      answer.ready.signal()
    }
    answer.ready.wait()
    return answer.value
  }
}

/// MCP framing only; all JSON-RPC and MCP semantics belong to the official SDK.
/// At most sixteen 1-MiB frames are buffered. Overflow fails closed rather than
/// silently dropping requests. Stdin is read on its own thread, which sleeps in `poll`
/// until input arrives or the session ends, so an idle session costs no wakeups.
actor BoundedStdio: Transport {
  nonisolated let logger = Logger(label: "hemdiff.mcp", factory: { _ in SwiftLogNoOpLogHandler() })
  private let stream: AsyncThrowingStream<Data, Swift.Error>
  private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
  private let input: Int32
  private let output: Int32
  private var wake: ReaderWake?
  private var ended = false
  private let stopped = CancellationFlag()
  private let onEnd: @Sendable () async -> Void
  private var outputFlags: Int32?
  private var sending = false
  private var pendingSends = 0
  private var outstandingRequests: Set<ID> = []
  static let maximumFrame = 1_048_576

  init(
    input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO,
    onEnd: @escaping @Sendable () async -> Void
  ) {
    (stream, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(16))
    self.input = input
    self.output = output
    self.onEnd = onEnd
  }
  func connect() async throws {
    guard wake == nil, !ended else { throw CommandError.invalid("Transport already connected") }
    signal(SIGPIPE, SIG_IGN)
    let flags = fcntl(output, F_GETFL)
    guard flags >= 0, fcntl(output, F_SETFL, flags | O_NONBLOCK) == 0 else {
      throw CommandError.invalid("Cannot configure stdout")
    }
    outputFlags = flags
    let wake = try ReaderWake()
    self.wake = wake
    let stopped = self.stopped
    let input = self.input
    let thread = Thread { [weak self] in
      func run(_ body: @escaping @Sendable (BoundedStdio) async -> Bool) -> Bool {
        guard let self else { return false }
        return BlockingAnswer.wait { await body(self) }
      }
      func end(_ error: Swift.Error?) {
        _ = run {
          await $0.finish(error)
          return false
        }
      }
      var frame = Data()
      var bytes = [UInt8](repeating: 0, count: 8192)
      while !stopped.cancelled {
        var descriptors = [
          pollfd(fd: input, events: Int16(POLLIN), revents: 0),
          pollfd(fd: wake.readEnd, events: Int16(POLLIN), revents: 0),
        ]
        if poll(&descriptors, 2, -1) < 0 {
          if errno == EINTR { continue }
          return end(CommandError.invalid("stdin read failed"))
        }
        if descriptors[1].revents != 0 || stopped.cancelled { return }
        let count = read(input, &bytes, bytes.count)
        if count == 0 {
          return end(frame.isEmpty ? nil : CommandError.invalid("Incomplete MCP frame at EOF"))
        }
        if count < 0 {
          if errno == EINTR || errno == EAGAIN { continue }
          return end(CommandError.invalid("stdin read failed"))
        }
        for byte in bytes.prefix(count) {
          if byte == 10 {
            if !frame.isEmpty {
              let complete = frame
              guard run({ await $0.offer(complete) }) else { return }
              frame.removeAll(keepingCapacity: true)
            }
          } else {
            guard frame.count < Self.maximumFrame else {
              return end(CommandError.invalid("MCP frame exceeds 1 MiB"))
            }
            frame.append(byte)
          }
        }
      }
    }
    thread.name = "hemdiff stdin"
    thread.start()
  }
  private func offer(_ frame: Data) async -> Bool {
    guard !ended else { return false }
    // The SDK dispatches handler Tasks independently of its stream consumer.
    // Bound requests awaiting replies too, so a client cannot move an unbounded
    // backlog from the transport into handler Tasks while stdout is stalled.
    if let json = try? JSONDecoder().decode(Value.self, from: frame) {
      guard case let .object(object) = json else {
        await finish(CommandError.invalid("MCP requires one message object per frame"))
        return false
      }
      if object["method"] != nil, let requestID = Self.id(object["id"]) {
        guard outstandingRequests.count < 16, !outstandingRequests.contains(requestID) else {
          await finish(
            CommandError.invalid("Too many outstanding requests or duplicate request ID"))
          return false
        }
        outstandingRequests.insert(requestID)
      } else if object["method"]?.stringValue == "notifications/cancelled",
        let parameters = object["params"]?.objectValue,
        let requestID = Self.id(parameters["requestId"])
      {
        // Cancellation releases the client's slot; the SDK cancels the handler,
        // while ServiceWorker still admits at most one undrained filesystem job.
        outstandingRequests.remove(requestID)
      }
    }
    switch continuation.yield(frame) {
    case .enqueued: return true
    case .dropped:
      await finish(CommandError.invalid("MCP input queue overflow"))
      return false
    case .terminated:
      await finish(nil)
      return false
    @unknown default:
      await finish(CommandError.invalid("MCP transport closed"))
      return false
    }
  }
  private func finish(_ error: Swift.Error?) async {
    guard !ended else { return }
    ended = true
    stopped.cancel()
    wake?.signal()
    continuation.finish(throwing: error)
    await onEnd()
  }
  func disconnect() async {
    await finish(nil)
    if let outputFlags {
      _ = fcntl(output, F_SETFL, outputFlags)
      self.outputFlags = nil
    }
  }
  func receive() -> AsyncThrowingStream<Data, Swift.Error> { stream }
  func send(_ data: Data) async throws {
    // Cancellation may finish an SDK handler before its outer reply task drains.
    // Bound replies independently of incoming request IDs.
    guard pendingSends < 16 else {
      await finish(CommandError.invalid("MCP output queue overflow"))
      throw CommandError.invalid("MCP output queue overflow")
    }
    pendingSends += 1
    defer { pendingSends -= 1 }
    // SDK handlers can send concurrently. Serialize complete frames, never bytes.
    while sending && !ended { try await Task.sleep(for: .milliseconds(5)) }
    guard !ended else { throw CancellationError() }
    guard data.count <= 16 * Self.maximumFrame else {
      throw CommandError.invalid("MCP response exceeds 16 MiB; select fewer candidates")
    }
    sending = true
    defer { sending = false }
    let bytes = Array(data) + [10]
    var offset = 0
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    do {
      while offset < bytes.count {
        guard !ended, !Task.isCancelled else { throw CancellationError() }
        let written = bytes.withUnsafeBytes { buffer in
          write(output, buffer.baseAddress!.advanced(by: offset), bytes.count - offset)
        }
        if written > 0 {
          offset += written
          continue
        }
        if written < 0 && errno == EINTR { continue }
        if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
          && ContinuousClock.now < deadline
        {
          try await Task.sleep(for: .milliseconds(10))
          continue
        }
        await finish(CommandError.invalid("stdout closed or stalled"))
        throw CommandError.invalid("stdout closed or stalled")
      }
    } catch {
      // A cancelled send must not leave half a JSON frame for the next response.
      if offset > 0 { await finish(error) }
      throw error
    }
    if let object = try? JSONDecoder().decode([String: Value].self, from: data),
      let requestID = Self.id(object["id"]), object["result"] != nil || object["error"] != nil
    {
      outstandingRequests.remove(requestID)
    }
  }
  private static func id(_ value: Value?) -> ID? {
    if case let .string(text) = value { return .string(text) }
    if case let .int(number) = value { return .number(number) }
    return nil
  }
}
