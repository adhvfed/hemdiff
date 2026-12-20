import Foundation
import HemdiffCore
import MCP
import XCTest

@testable import HemdiffAgentKit

final class MCPResultTests: XCTestCase {
  /// A reclaim report whose JSON is larger than the 4 MiB limit of an MCP result.
  private func largeReport(removed count: Int) throws -> ReclaimReport {
    let removed = (0..<count).map { index -> [String: Any] in
      [
        "path": "/work/" + String(repeating: "p", count: 150) + "/\(index)/.next",
        "kind": "nextBuild", "bytes": 1_000,
      ]
    }
    let json: [String: Any] = [
      "hostID": UUID().uuidString, "olderThan": 1_800, "dryRun": false,
      "freeBytesBefore": 1_000, "freeBytesAfter": 30_001_000, "removed": removed,
      "skipped": [["path": "/work/busy/.next", "reason": "A process has build output open"]],
      "estimatedRemovedBytes": 1_000 * count, "stopReason": "finished",
    ]
    return try JSONDecoder().decode(
      ReclaimReport.self, from: JSONSerialization.data(withJSONObject: json))
  }

  func testALargeReclaimReportIsShortenedInsteadOfRefused() throws {
    let count = 30_000
    let report = try largeReport(removed: count)
    XCTAssertGreaterThan(try JSONOutput.data(report).count, 4 * 1024 * 1024)

    let result = try MCPAdapter.response(report, shortening: ["removed", "skipped"])
    XCTAssertNotEqual(result.isError, true)
    let structured = try XCTUnwrap(result.structuredContent?.objectValue)
    XCTAssertEqual(structured["estimatedRemovedBytes"], .int(1_000 * count))
    XCTAssertEqual(structured["freeBytesAfter"], .int(30_001_000))
    let kept = try XCTUnwrap(structured["removed"]?.arrayValue).count
    XCTAssertGreaterThan(kept, 0)
    XCTAssertLessThan(kept, count)
    let omitted = try XCTUnwrap(structured["omittedEntries"]?.objectValue)
    XCTAssertEqual(omitted["removed"], .int(count - kept))
    let skippedKept = try XCTUnwrap(structured["skipped"]?.arrayValue).count
    XCTAssertEqual(omitted["skipped"], .int(1 - skippedKept))
    guard case let .text(text) = result.content.first else { return XCTFail("No text content") }
    XCTAssertLessThanOrEqual(text.utf8.count, 4 * 1024 * 1024)
  }

  func testOtherResultsOverTheLimitStayAnError() throws {
    let report = try largeReport(removed: 30_000)
    XCTAssertThrowsError(try MCPAdapter.response(report)) { error in
      XCTAssertTrue(error.localizedDescription.contains("smaller inventory page"))
    }
  }
}
