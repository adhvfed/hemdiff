import Foundation
import XCTest

@testable import HemdiffAgentKit
@testable import HemdiffCore

final class InventoryPagesTests: XCTestCase {
  func testDiagnosticsArePaginatedAndReachable() async throws {
    let pages = InventoryPages()
    let errors = (0..<503).map { "Skipped path \($0)" }
    var page = try await pages.store(
      ArtifactInventory(
        hostID: "host", candidates: [], directoriesVisited: 503, errors: errors, cancelled: false),
      limit: 100)
    var collected = page.errors
    XCTAssertEqual(page.totalErrors, 503)
    XCTAssertEqual(page.errors.count, 100)
    while let cursor = page.nextCursor {
      page = try await pages.page(cursor: cursor, limit: 100)
      XCTAssertLessThanOrEqual(page.errors.count, 100)
      collected += page.errors
    }
    XCTAssertEqual(collected, errors)
  }
}

final class InventoryExpiryTests: XCTestCase {
  func testAnExpiredInventoryIsFreed() async throws {
    let pages = InventoryPages(lifetime: 0.05)
    _ = try await pages.store(
      ArtifactInventory(
        hostID: "host", candidates: [], directoriesVisited: 1, errors: ["Skipped path"],
        cancelled: false),
      limit: 10)
    try await Task.sleep(for: .milliseconds(300))
    let held = await pages.holdsInventory
    XCTAssertFalse(held)
  }
  func testAPageRequestAfterExpiryFreesTheInventory() async throws {
    let pages = InventoryPages(lifetime: 0.05)
    let first = try await pages.store(
      ArtifactInventory(
        hostID: "host", candidates: [], directoriesVisited: 1,
        errors: ["First", "Second"], cancelled: false),
      limit: 1)
    try await Task.sleep(for: .milliseconds(100))
    do {
      _ = try await pages.page(cursor: first.nextCursor!, limit: 1)
      XCTFail("Accepted an expired cursor")
    } catch {}
    let held = await pages.holdsInventory
    XCTAssertFalse(held)
  }
}
