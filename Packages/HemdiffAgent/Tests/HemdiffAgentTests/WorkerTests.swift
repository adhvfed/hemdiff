import Foundation
import XCTest

@testable import HemdiffAgentKit

@MainActor final class WorkerTests: XCTestCase {
  func testParallelReadsQueueInsteadOfReturningBusy() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "hemdiff-worker-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let worker = ServiceWorker(directory: directory)
    async let first = worker.run { service, _ in
      Thread.sleep(forTimeInterval: 0.04)
      return try service.status().hostID
    }
    async let second = worker.run { service, _ in try service.inventory().hostID }
    let hosts = try await [first, second]
    XCTAssertEqual(hosts[0], hosts[1])
    await worker.shutdown()
  }
  func testRequestCancellationReachesSynchronousWork() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "hemdiff-worker-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let worker = ServiceWorker(directory: directory)
    let started = CancellationFlag()
    let work = Task {
      try await worker.run { _, cancelled in
        started.cancel()
        while !cancelled() { Thread.sleep(forTimeInterval: 0.005) }
        return "cancelled and drained"
      }
    }
    while !started.cancelled { try await Task.sleep(for: .milliseconds(5)) }
    work.cancel()
    let result = try await work.value
    XCTAssertEqual(result, "cancelled and drained")
    // Per-request cancellation must not cancel the entire session.
    let host = try await worker.run { service, _ in try service.status().hostID }
    XCTAssertFalse(host.isEmpty)
    await worker.shutdown()
  }
  func testDisconnectDrainsAndPreventsNewWork() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "hemdiff-worker-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let worker = ServiceWorker(directory: directory)
    let started = CancellationFlag()
    let finished = CancellationFlag()
    let work = Task {
      try await worker.run { _, cancelled in
        started.cancel()
        while !cancelled() { Thread.sleep(forTimeInterval: 0.005) }
        Thread.sleep(forTimeInterval: 0.03)
        finished.cancel()
        return true
      }
    }
    while !started.cancelled { try await Task.sleep(for: .milliseconds(5)) }
    await worker.shutdown()
    XCTAssertTrue(finished.cancelled)
    _ = try await work.value
    do {
      _ = try await worker.run { _, _ in true }
      XCTFail("Accepted work after disconnect")
    } catch is CancellationError {}
  }
  func testShutdownFromACancelledTaskWaitsWithoutSpinning() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "hemdiff-worker-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let worker = ServiceWorker(directory: directory)
    let started = CancellationFlag()
    let finished = CancellationFlag()
    // Work that does not check for a cancel, like a delete inside one folder.
    let work = Task {
      try await worker.run { _, _ in
        started.cancel()
        Thread.sleep(forTimeInterval: 1)
        finished.cancel()
        return true
      }
    }
    while !started.cancelled { try await Task.sleep(for: .milliseconds(5)) }
    let processorBefore = Double(clock()) / Double(CLOCKS_PER_SEC)
    let stopped = CancellationFlag()
    let shutdown = Task {
      await worker.shutdown()
      stopped.cancel()
    }
    shutdown.cancel()
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while !stopped.cancelled && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    let processor = Double(clock()) / Double(CLOCKS_PER_SEC) - processorBefore
    XCTAssertTrue(stopped.cancelled, "Shutdown did not return")
    XCTAssertTrue(finished.cancelled, "Shutdown returned before the work ended")
    XCTAssertLessThan(processor, 0.4, "Shutdown used \(processor) s of processor time")
    _ = try? await work.value
  }
  func testDiskSpaceAndStatusAnswerWhileALongCallRuns() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "hemdiff-worker-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let worker = ServiceWorker(directory: directory)
    let started = CancellationFlag()
    let release = CancellationFlag()
    let long = Task {
      try await worker.run { _, _ in
        started.cancel()
        while !release.cancelled { Thread.sleep(forTimeInterval: 0.005) }
        return true
      }
    }
    while !started.cancelled { try await Task.sleep(for: .milliseconds(5)) }
    let answered = CancellationFlag()
    let reads = Task {
      let space = try await worker.runReadOnly { try $0.diskSpace() }
      let status = try await worker.runReadOnly { try $0.status() }
      answered.cancel()
      return (space.totalBytes, status.hostID)
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !answered.cancelled && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(answered.cancelled, "disk_space and status waited for the long call")
    release.cancel()
    _ = try await long.value
    let (total, host) = try await reads.value
    XCTAssertGreaterThan(total, 0)
    XCTAssertFalse(host.isEmpty)
    await worker.shutdown()
    do {
      _ = try await worker.runReadOnly { try $0.diskSpace() }
      XCTFail("Accepted a read after shutdown")
    } catch is CancellationError {}
  }
}
