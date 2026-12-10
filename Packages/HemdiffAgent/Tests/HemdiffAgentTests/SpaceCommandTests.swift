import MCP
import XCTest

import HemdiffCore
@testable import HemdiffAgentKit

final class SpaceCommandTests: XCTestCase {
  func testDurationsAndSizes() {
    XCTAssertEqual(Command.seconds("90s"), 90)
    XCTAssertEqual(Command.seconds("30m"), 1_800)
    XCTAssertEqual(Command.seconds("2h"), 7_200)
    XCTAssertEqual(Command.seconds("7d"), 604_800)
    for text in ["", "m", "30", "30x", "-5m", "1.5h", "30 m", "1234567890m", "٣m"] {
      XCTAssertNil(Command.seconds(text), text)
    }
    XCTAssertEqual(Command.bytes("1048576"), 1_048_576)
    XCTAssertEqual(Command.bytes("500MB"), 500_000_000)
    XCTAssertEqual(Command.bytes("20GB"), 20_000_000_000)
    XCTAssertEqual(Command.bytes("20gb"), 20_000_000_000)
    XCTAssertEqual(Command.bytes("2TB"), 2_000_000_000_000)
    for text in ["", "GB", "1.5GB", "-1", "20 GB", "20GiB", "999999999999999TB"] {
      XCTAssertNil(Command.bytes(text), text)
    }
  }

  func testSpaceAndReclaimableCommands() throws {
    XCTAssertEqual(try Command(arguments: ["space"]).operation, .space(nil))
    XCTAssertEqual(try Command(arguments: ["space", "/Users/me"]).operation, .space("/Users/me"))
    XCTAssertEqual(try Command(arguments: ["reclaimable"]).operation, .reclaimable(nil))
    XCTAssertEqual(
      try Command(arguments: ["reclaimable", "--older-than", "2h"]).operation, .reclaimable(7_200))
  }

  func testReclaimCommand() throws {
    XCTAssertEqual(
      try Command(arguments: ["reclaim", "--older-than", "30m"]).operation,
      .reclaim(ReclaimRequest(olderThan: 1_800)))
    XCTAssertEqual(
      try Command(arguments: [
        "reclaim", "--dry-run", "--kind", "nextBuild", "--older-than", "1d", "--until-free", "20GB",
        "--kind", "rustTarget", "--under", "/work",
      ]).operation,
      .reclaim(
        ReclaimRequest(
          olderThan: 86_400, untilFreeBytes: 20_000_000_000, kinds: [.nextBuild, .rustTarget],
          under: URL(fileURLWithPath: "/work"), dryRun: true)))
  }

  func testMinimumAgeCommand() throws {
    XCTAssertEqual(
      try Command(arguments: ["policy", "minimum-age", "45m"]).operation, .minimumAge(2_700))
    XCTAssertEqual(try Command(arguments: ["policy", "minimum-age", "none"]).operation, .minimumAge(nil))
    XCTAssertEqual(try Command(arguments: ["policy", "minimum-age", "0s"]).operation, .minimumAge(0))
  }

  func testRejectedSpaceCommands() {
    for args in [
      ["space", "relative"], ["space", "/a", "/b"], ["reclaimable", "--older-than"],
      ["reclaimable", "30m"], ["reclaimable", "--older-than", "soon"],
      ["reclaim"], ["reclaim", "--dry-run"], ["reclaim", "--older-than", "59s"],
      ["reclaim", "--older-than", "30m", "--older-than", "1h"],
      ["reclaim", "--older-than", "30m", "--dry-run", "--dry-run"],
      ["reclaim", "--older-than", "30m", "--kind", "nextBuild", "--kind", "nextBuild"],
      ["reclaim", "--older-than", "30m", "--kind", "xcodeDerivedData"],
      ["reclaim", "--older-than", "30m", "--kind"],
      ["reclaim", "--older-than", "30m", "--under", "relative"],
      ["reclaim", "--older-than", "30m", "--until-free", "lots"],
      ["reclaim", "--older-than", "30m", "--force"],
      ["policy", "minimum-age"], ["policy", "minimum-age", "31d"], ["policy", "minimum-age", "-1m"],
      ["policy", "quiet", "30m"],
    ] {
      XCTAssertThrowsError(try Command(arguments: args), "Accepted \(args)")
    }
  }

  func testToolList() {
    let names = MCPAdapter.tools.map(\.name)
    XCTAssertEqual(
      names,
      [
        "status", "inventory", "prepare_cleanup", "execute_cleanup", "cleanup_receipt",
        "disk_space", "reclaimable_space", "reclaim_space",
      ])
    let byName = Dictionary(uniqueKeysWithValues: MCPAdapter.tools.map { ($0.name, $0) })
    XCTAssertEqual(byName["disk_space"]?.annotations.readOnlyHint, true)
    XCTAssertEqual(byName["reclaimable_space"]?.annotations.readOnlyHint, true)
    XCTAssertEqual(byName["reclaim_space"]?.annotations.readOnlyHint, false)
    XCTAssertEqual(byName["reclaim_space"]?.annotations.destructiveHint, true)
    for tool in MCPAdapter.tools {
      XCTAssertEqual(tool.inputSchema.objectValue?["additionalProperties"], false, tool.name)
    }
    XCTAssertEqual(
      byName["reclaim_space"]?.inputSchema.objectValue?["required"], .array(["older_than_minutes"]))
    XCTAssertTrue(MCPAdapter.instructions.contains("rm -rf"))
  }

  func testSpaceToolArguments() throws {
    XCTAssertEqual(try Arguments(["path": "/Users"], tool: "disk_space").absolutePath("path"), "/Users")
    XCTAssertNil(try Arguments([:], tool: "disk_space").absolutePath("path"))
    XCTAssertThrowsError(try Arguments(["path": "Users"], tool: "disk_space").absolutePath("path"))
    XCTAssertThrowsError(try Arguments(["root": "/"], tool: "disk_space"))
    XCTAssertThrowsError(try Arguments(["dry_run": true], tool: "reclaimable_space"))

    let minutes = try Arguments(["older_than_minutes": 30], tool: "reclaimable_space")
    XCTAssertEqual(try minutes.minutes("older_than_minutes"), 1_800)
    for bad: Value in [0, -1, 1.5, "30", .int(MCPAdapter.longestAgeMinutes + 1)] {
      XCTAssertThrowsError(
        try Arguments(["older_than_minutes": bad], tool: "reclaim_space")
          .minutes("older_than_minutes"), "\(bad)")
    }

    let full = try Arguments(
      [
        "older_than_minutes": 60, "until_free_bytes": 20_000_000_000,
        "kinds": ["nextBuild", "rustTarget"], "under": "/work", "dry_run": true,
      ], tool: "reclaim_space")
    XCTAssertEqual(try full.bytes("until_free_bytes"), 20_000_000_000)
    XCTAssertEqual(try full.kinds(), [.nextBuild, .rustTarget])
    XCTAssertEqual(try full.absolutePath("under"), "/work")
    XCTAssertEqual(try full.bool("dry_run"), true)
    XCTAssertEqual(try Arguments([:], tool: "reclaim_space").bool("dry_run"), false)
    XCTAssertNil(try Arguments([:], tool: "reclaim_space").kinds())

    XCTAssertThrowsError(try Arguments(["host_id": "x"], tool: "reclaim_space"))
    XCTAssertThrowsError(try Arguments(["until_free_bytes": -1], tool: "reclaim_space").bytes("until_free_bytes"))
    XCTAssertThrowsError(try Arguments(["until_free_bytes": 1.5], tool: "reclaim_space").bytes("until_free_bytes"))
    XCTAssertThrowsError(try Arguments(["dry_run": "yes"], tool: "reclaim_space").bool("dry_run"))
    XCTAssertThrowsError(try Arguments(["kinds": []], tool: "reclaim_space").kinds())
    XCTAssertThrowsError(try Arguments(["kinds": ["nextBuild", "nextBuild"]], tool: "reclaim_space").kinds())
    XCTAssertThrowsError(try Arguments(["kinds": ["xcodeDerivedData"]], tool: "reclaim_space").kinds())
    XCTAssertThrowsError(try Arguments(["kinds": "nextBuild"], tool: "reclaim_space").kinds())
  }
}
