import Foundation
import XCTest

@testable import HemdiffAgentKit

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

final class BoundedStdioTests: XCTestCase {
  private var descriptors: [Int32] = []

  override func tearDown() {
    for descriptor in descriptors { close(descriptor) }
    descriptors = []
  }

  private func makePipe() throws -> (read: Int32, write: Int32) {
    var ends: [Int32] = [-1, -1]
    guard pipe(&ends) == 0 else { throw POSIXError(.EMFILE) }
    descriptors += ends
    return (ends[0], ends[1])
  }

  private func waitFor(_ flag: CancellationFlag) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !flag.cancelled && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func testFramesArriveAndEndOfInputEndsTheSession() async throws {
    let input = try makePipe()
    let output = try makePipe()
    let ended = CancellationFlag()
    let transport = BoundedStdio(input: input.read, output: output.write) { ended.cancel() }
    try await transport.connect()
    let message = #"{"jsonrpc":"2.0","method":"ping","id":1}"#
    let bytes = Array((message + "\n").utf8)
    XCTAssertEqual(write(input.write, bytes, bytes.count), bytes.count)
    var frames = await transport.receive().makeAsyncIterator()
    let frame = try await frames.next()
    XCTAssertEqual(frame.map { String(decoding: $0, as: UTF8.self) }, message)
    close(input.write)
    descriptors.removeAll { $0 == input.write }
    let next = try await frames.next()
    XCTAssertNil(next)
    try await waitFor(ended)
    XCTAssertTrue(ended.cancelled)
    let fault = await transport.fault
    XCTAssertNil(fault, "A client that closes stdin ends the session normally")
  }

  /// Reads `count` lines from `descriptor`, or fewer when nothing arrives for 5 seconds.
  private func lines(_ descriptor: Int32, count: Int) -> [String] {
    var text = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while text.filter({ $0 == 10 }).count < count {
      var ready = [pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)]
      guard poll(&ready, 1, 5_000) > 0 else { break }
      let read = read(descriptor, &buffer, buffer.count)
      guard read > 0 else { break }
      text.append(contentsOf: buffer.prefix(read))
    }
    return String(decoding: text, as: UTF8.self).split(separator: "\n").map(String.init)
  }

  func testAFrameThatIsNotAnObjectGetsAnErrorReplyAndTheSessionStaysOpen() async throws {
    let input = try makePipe()
    let output = try makePipe()
    let ended = CancellationFlag()
    let transport = BoundedStdio(input: input.read, output: output.write) { ended.cancel() }
    try await transport.connect()
    let ping = #"{"jsonrpc":"2.0","method":"ping","id":1}"#
    let bytes = Array(("[1,2]\nnull\n" + ping + "\n").utf8)
    XCTAssertEqual(write(input.write, bytes, bytes.count), bytes.count)

    var frames = await transport.receive().makeAsyncIterator()
    let frame = try await frames.next()
    XCTAssertEqual(frame.map { String(decoding: $0, as: UTF8.self) }, ping)
    XCTAssertFalse(ended.cancelled)
    let replies = lines(output.read, count: 2)
    XCTAssertEqual(replies.count, 2)
    for reply in replies {
      let object = try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any]
      XCTAssertEqual(object?["jsonrpc"] as? String, "2.0", reply)
      XCTAssertTrue(object?["id"] is NSNull, reply)
      let error = object?["error"] as? [String: Any]
      XCTAssertEqual(error?["code"] as? Int, -32600, reply)
      XCTAssertEqual(error?["message"] as? String, "Invalid Request", reply)
    }
    await transport.disconnect()
  }

  func testAFrameOverTheLimitEndsTheSessionWithAReason() async throws {
    let input = try makePipe()
    let output = try makePipe()
    let ended = CancellationFlag()
    let transport = BoundedStdio(input: input.read, output: output.write) { ended.cancel() }
    try await transport.connect()
    let writer = input.write
    let large = [UInt8](repeating: 120, count: BoundedStdio.maximumFrame + 1)
    Thread.detachNewThread {
      var offset = 0
      while offset < large.count {
        let written = large[offset...].withUnsafeBytes { write(writer, $0.baseAddress, $0.count) }
        guard written > 0 else { return }
        offset += written
      }
    }
    try await waitFor(ended)
    XCTAssertTrue(ended.cancelled)
    let fault = await transport.fault
    XCTAssertEqual(fault, "a message from the client was larger than 1 MiB")
  }

  func testDisconnectEndsAnIdleSession() async throws {
    let input = try makePipe()
    let output = try makePipe()
    let ended = CancellationFlag()
    let transport = BoundedStdio(input: input.read, output: output.write) { ended.cancel() }
    try await transport.connect()
    try await Task.sleep(for: .milliseconds(50))
    await transport.disconnect()
    XCTAssertTrue(ended.cancelled)
    var frames = await transport.receive().makeAsyncIterator()
    let next = try await frames.next()
    XCTAssertNil(next)
  }
}
