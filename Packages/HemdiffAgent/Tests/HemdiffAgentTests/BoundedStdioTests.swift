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
