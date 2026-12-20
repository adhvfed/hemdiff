import Foundation
import XCTest

@testable import HemdiffCore

/// Reports a process in every folder whose path contains `busyPart`.
private struct PathActivity: ArtifactActivityChecking {
  var busyPart: String?
  func assess(project: URL, artifact: URL) throws -> ActivityAssessment {
    if let busyPart, artifact.path.contains(busyPart) {
      return .init(state: .busy, detail: "A process has build output open")
    }
    return .init(state: .noDetectedActivity, detail: "Fixture: no activity")
  }
}

private final class CountingActivity: ArtifactActivityChecking, @unchecked Sendable {
  private let lock = NSLock()
  private var calls = 0
  var count: Int { lock.withLock { calls } }
  func assess(project: URL, artifact: URL) throws -> ActivityAssessment {
    lock.withLock { calls += 1 }
    return .init(state: .noDetectedActivity, detail: "Fixture: no activity")
  }
}

final class AgentReclaimTests: XCTestCase {
  /// A workspace whose service clock runs two hours ahead. A file written during the test
  /// is two hours old to the service. A file dated into the future looks younger.
  private struct Workspace {
    static let shift: TimeInterval = 7_200
    let base: URL, root: URL, state: URL
    let service: AgentArtifactService
    let rootID: String

    init(activity: any ArtifactActivityChecking = PathActivity()) throws {
      base = FileManager.default.temporaryDirectory.appendingPathComponent(
        "hemdiff-reclaim-\(UUID().uuidString)")
      root = base.appendingPathComponent("workspace")
      state = base.appendingPathComponent("state")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      service = try AgentArtifactService(
        stateDirectory: state, activityChecker: activity, quietInterval: 30)
      service.clock = { Date().addingTimeInterval(Self.shift) }
      service.measureVolume = { _ in (total: 1_000_000_000_000, free: 100_000_000_000) }
      rootID = try service.configureRoot(root).id
    }
    func cleanup() { try? FileManager.default.removeItem(at: base) }

    /// A Next.js project with a `.next` folder and one file three levels down.
    @discardableResult func nextProject(_ relative: String) throws -> URL {
      let project = root.appendingPathComponent(relative)
      let output = project.appendingPathComponent(".next")
      try FileManager.default.createDirectory(
        at: output.appendingPathComponent("cache/deep"), withIntermediateDirectories: true)
      try Data("{\"private\":true}".utf8).write(to: project.appendingPathComponent("package.json"))
      try Data(repeating: 7, count: 8192).write(to: output.appendingPathComponent("cache/deep/chunk"))
      return output
    }
    @discardableResult func rustProject(_ relative: String) throws -> URL {
      let project = root.appendingPathComponent(relative)
      let output = project.appendingPathComponent("target")
      try FileManager.default.createDirectory(
        at: output.appendingPathComponent("debug"), withIntermediateDirectories: true)
      try Data("[package]\nname = \"x\"\n".utf8).write(to: project.appendingPathComponent("Cargo.toml"))
      try Data(repeating: 9, count: 8192).write(to: output.appendingPathComponent("debug/x"))
      return output
    }
    /// Dates the deep file of an output folder `ago` seconds before the service clock.
    func written(_ output: URL, ago: TimeInterval) throws {
      let file =
        output.lastPathComponent == "target"
        ? output.appendingPathComponent("debug/x")
        : output.appendingPathComponent("cache/deep/chunk")
      try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(Self.shift - ago)], ofItemAtPath: file.path)
    }
    func planFiles() throws -> [String] {
      try FileManager.default.contentsOfDirectory(atPath: state.path)
        .filter { $0.hasSuffix(".plan.plist") }
    }
  }

  func testInventoryDateIsTheNewestWriteInTheTree() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let output = try w.nextProject("app")
    try w.written(output, ago: 3_600)
    let newest = Date().addingTimeInterval(Workspace.shift - 3_600)

    let candidate = try XCTUnwrap(w.service.inventory().candidates.first)
    let inventoryDate = try XCTUnwrap(candidate.artifact.modifiedAt)
    XCTAssertEqual(inventoryDate.timeIntervalSince1970, newest.timeIntervalSince1970, accuracy: 5)

    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    let plan = try w.service.prepare(candidateIDs: [candidate.id])
    let planDate = try XCTUnwrap(plan.candidates.first?.artifact.modifiedAt)
    XCTAssertEqual(planDate.timeIntervalSince1970, newest.timeIntervalSince1970, accuracy: 5)
  }

  func testOwnerMinimumAgeRefusesNewerBuildOutputInPrepare() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    try w.nextProject("app")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    try w.service.setMinimumAge(3 * 3_600)
    XCTAssertEqual(try w.service.status().minimumAge, 3 * 3_600)
    let id = try XCTUnwrap(w.service.inventory().candidates.first?.id)

    XCTAssertThrowsError(try w.service.prepare(candidateIDs: [id])) { error in
      let message = error.localizedDescription
      XCTAssertTrue(message.contains("2 hours ago"), message)
      XCTAssertTrue(message.contains("set the minimum age to 3 hours"), message)
    }
    XCTAssertTrue(try w.planFiles().isEmpty)

    try w.service.setMinimumAge(nil)
    XCTAssertNil(try w.service.status().minimumAge)
    XCTAssertNoThrow(try w.service.prepare(candidateIDs: [id]))
  }

  func testMinimumAgeOutsideZeroToThirtyDaysIsRefused() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    XCTAssertThrowsError(try w.service.setMinimumAge(-1))
    XCTAssertThrowsError(try w.service.setMinimumAge(31 * 86_400))
    XCTAssertThrowsError(try w.service.setMinimumAge(.infinity))
    XCTAssertNoThrow(try w.service.setMinimumAge(0))
    XCTAssertNoThrow(try w.service.setMinimumAge(30 * 86_400))
  }

  func testConfigurationWithoutMinimumAgeLoads() throws {
    struct OldConfiguration: Codable {
      let version: Int
      let hostID: String
      let machineBinding: String
      let roots: [AgentRoot]
    }
    let w = try Workspace()
    defer { w.cleanup() }
    try w.service.setMinimumAge(600)
    let state = try AgentState(url: w.state)
    let current: AgentConfiguration = try state.read("configuration.json")
    try state.write(
      OldConfiguration(
        version: current.version, hostID: current.hostID, machineBinding: current.machineBinding,
        roots: current.roots), to: "configuration.json")

    let reopened = try AgentArtifactService(
      stateDirectory: w.state, activityChecker: PathActivity(), quietInterval: 30)
    let status = try reopened.status()
    XCTAssertNil(status.minimumAge)
    XCTAssertEqual(status.roots.map(\.id), [w.rootID])
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any]
    XCTAssertTrue(json?["minimumAge"] is NSNull, "status shows an unset minimum age as null")
  }

  func testDiskPressureMatchesTheAppRule() {
    XCTAssertEqual(DiskSpace(path: "/", totalBytes: 500_000_000_000, freeBytes: 4_999_999_999).pressure, .critical)
    XCTAssertEqual(DiskSpace(path: "/", totalBytes: 4_000_000_000_000, freeBytes: 100_000_000_000).pressure, .critical)
    XCTAssertEqual(DiskSpace(path: "/", totalBytes: 100_000_000_000, freeBytes: 19_000_000_000).pressure, .low)
    XCTAssertEqual(DiskSpace(path: "/", totalBytes: 1_000_000_000_000, freeBytes: 90_000_000_000).pressure, .low)
    XCTAssertEqual(DiskSpace(path: "/", totalBytes: 1_000_000_000_000, freeBytes: 100_000_000_000).pressure, .fine)
    let space = DiskSpace(path: "/", totalBytes: 200, freeBytes: 50)
    XCTAssertEqual(space.freeFraction, 0.25)
  }

  func testDiskSpaceMeasuresARealDisk() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    w.service.measureVolume = DiskSpace.measureVolume
    let space = try w.service.diskSpace(at: w.root)
    XCTAssertEqual(space.path, w.root.path)
    XCTAssertGreaterThan(space.totalBytes, 0)
    XCTAssertGreaterThan(space.freeBytes, 0)
    XCTAssertLessThanOrEqual(space.freeBytes, space.totalBytes)
    XCTAssertThrowsError(try w.service.diskSpace(at: w.base.appendingPathComponent("missing")))
  }

  func testReclaimableCountsPermittedBuildOutputByAge() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    try w.nextProject("old")
    try w.written(try w.nextProject("hour"), ago: 50 * 60)
    try w.written(try w.nextProject("fresh"), ago: 5 * 60)
    try w.rustProject("rusty")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    try w.service.setMinimumAge(3_600)

    let space = try w.service.reclaimable(olderThan: 45 * 60)
    XCTAssertEqual(space.deletableFolders, 3)
    XCTAssertEqual(space.unauthorizedFolders, 1)
    XCTAssertGreaterThan(space.unauthorizedBytes, 0)
    XCTAssertEqual(space.minimumAge, 3_600)
    XCTAssertEqual(space.disk.totalBytes, 1_000_000_000_000)
    let rows = Dictionary(uniqueKeysWithValues: space.ages.map { ($0.olderThan, $0) })
    XCTAssertEqual(space.ages.map(\.olderThan), space.ages.map(\.olderThan).sorted())
    XCTAssertEqual(space.ages.count, ReclaimableSpace.standardAges.count + 1)
    XCTAssertEqual(rows[600]?.folders, 2)
    XCTAssertEqual(rows[45 * 60]?.folders, 2)
    XCTAssertEqual(rows[3_600]?.folders, 1)
    XCTAssertEqual(rows[10_800]?.folders, 0)
    XCTAssertEqual(rows[600]?.belowMinimumAge, true)
    XCTAssertEqual(rows[3_600]?.belowMinimumAge, false)
    let hour = try XCTUnwrap(rows[3_600])
    XCTAssertEqual(hour.fractionOfDeletable, Double(hour.bytes) / Double(space.deletableBytes), accuracy: 1e-9)
    XCTAssertEqual(hour.fractionOfDisk, Double(hour.bytes) / 1e12, accuracy: 1e-12)

    let again = try w.service.reclaimable(olderThan: 1_800)
    XCTAssertEqual(again.ages.count, ReclaimableSpace.standardAges.count)
  }

  func testReclaimRemovesOldOutputOldestFirstAndKeepsRecentlyWrittenOutput() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let oldest = try w.nextProject("a")
    let youngest = try w.nextProject("b")
    try w.written(youngest, ago: 60 * 60)
    let middle = try w.nextProject("c")
    try w.written(middle, ago: 90 * 60)
    let recent = try w.nextProject("d")
    try w.written(recent, ago: 5 * 60)
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])

    let report = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60))
    let physical = { (url: URL) in PathSafety.physicalSystemPath(url).path }
    XCTAssertEqual(report.removed.map(\.path), [oldest, middle, youngest].map(physical))
    XCTAssertEqual(report.skipped, [])
    XCTAssertEqual(report.stopReason, .finished)
    XCTAssertEqual(report.olderThan, 30 * 60)
    XCTAssertFalse(report.dryRun)
    XCTAssertEqual(report.estimatedRemovedBytes, report.removed.reduce(0) { $0 + $1.bytes })
    XCTAssertGreaterThan(report.estimatedRemovedBytes, 0)
    for output in [oldest, middle, youngest] {
      XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), output.path)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: recent.appendingPathComponent("cache/deep/chunk").path))
    XCTAssertTrue(try w.planFiles().isEmpty)
  }

  func testReclaimUsesTheOwnersMinimumAgeWhenItIsLonger() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let output = try w.nextProject("app")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    try w.service.setMinimumAge(3 * 3_600)

    let report = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60))
    XCTAssertEqual(report.olderThan, 3 * 3_600)
    XCTAssertEqual(report.removed, [])
    XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
  }

  func testReclaimDeletesOnlyTheKindsAndFolderAskedFor() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let inside = try w.nextProject("group/web")
    let rustInside = try w.rustProject("group/engine")
    let outside = try w.nextProject("other/web")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild, .rustTarget])

    let report = try w.service.reclaim(
      ReclaimRequest(
        olderThan: 30 * 60, kinds: [.nextBuild], under: w.root.appendingPathComponent("group")))
    XCTAssertEqual(report.removed.map(\.path), [PathSafety.physicalSystemPath(inside).path])
    XCTAssertEqual(report.removed.map(\.kind), [.nextBuild])
    XCTAssertTrue(FileManager.default.fileExists(atPath: rustInside.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))

    // A folder whose name only starts with the same letters is not inside it.
    let similar = try w.nextProject("group-two/web")
    let none = try w.service.reclaim(
      ReclaimRequest(olderThan: 30 * 60, under: w.root.appendingPathComponent("group")))
    XCTAssertEqual(none.removed.map(\.path), [PathSafety.physicalSystemPath(rustInside).path])
    XCTAssertTrue(FileManager.default.fileExists(atPath: similar.path))
  }

  func testReclaimScanMeasuresOnlyPermittedKindsAskedForInsideTheFolder() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let inside = try w.nextProject("group/web")
    try w.rustProject("group/engine")
    try w.nextProject("other/web")
    try w.nextProject("other/deep/a/b/c/web")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    let config = try w.service.state.configuration()
    let group = PathSafety.physicalSystemPath(w.root.appendingPathComponent("group")).pathComponents
    let physical = PathSafety.physicalSystemPath(inside).path

    let full = try w.service.inventory(config: config, cancelled: { false })
    XCTAssertEqual(full.candidates.count, 4)
    // The Rust folder is of a kind the owner did not permit.
    let permitted = try w.service.inventory(
      config: config, filter: ScanFilter(kinds: nil, under: group), cancelled: { false })
    XCTAssertEqual(permitted.candidates.map(\.artifact.path), [physical])
    // `other` can hold nothing inside `group`, so the scan does not walk it.
    XCTAssertLessThan(permitted.directoriesVisited, full.directoriesVisited - 5)

    try w.service.grant(rootID: w.rootID, kinds: [.rustTarget])
    let config2 = try w.service.state.configuration()
    let asked = try w.service.inventory(
      config: config2, filter: ScanFilter(kinds: [.nextBuild], under: group), cancelled: { false })
    XCTAssertEqual(asked.candidates.map(\.artifact.path), [physical])
  }

  func testReclaimStopsWhenTheDiskHasEnoughFreeSpace() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let first = try w.nextProject("a")
    let second = try w.nextProject("b")
    try w.written(second, ago: 60 * 60)
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    w.service.measureVolume = { _ in
      let gone = !FileManager.default.fileExists(atPath: first.path)
      return (total: 1_000_000_000_000, free: gone ? 50_000_000_000 : 1_000_000)
    }

    let report = try w.service.reclaim(
      ReclaimRequest(olderThan: 30 * 60, untilFreeBytes: 40_000_000_000))
    XCTAssertEqual(report.stopReason, .targetReached)
    XCTAssertEqual(report.removed.map(\.path), [PathSafety.physicalSystemPath(first).path])
    XCTAssertEqual(report.freeBytesBefore, 1_000_000)
    XCTAssertEqual(report.freeBytesAfter, 50_000_000_000)
    XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
  }

  func testReclaimCountsRemovedBytesTowardTheTargetWhenTheDiskReportsLate() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let first = try w.nextProject("a")
    let second = try w.nextProject("b")
    try w.written(second, ago: 60 * 60)
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    w.service.measureVolume = { _ in (total: 1_000_000_000_000, free: 1_000_000) }

    let report = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60, untilFreeBytes: 1_000_001))
    XCTAssertEqual(report.stopReason, .targetReached)
    XCTAssertEqual(report.removed.map(\.path), [PathSafety.physicalSystemPath(first).path])
    XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))

    let enough = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60, untilFreeBytes: 1_000))
    XCTAssertEqual(enough.stopReason, .targetReached)
    XCTAssertEqual(enough.removed, [])
    XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
  }

  func testDryRunReportsWithoutDeletingOrStoringPlans() throws {
    let w = try Workspace(activity: PathActivity(busyPart: "/busy/"))
    defer { w.cleanup() }
    let old = try w.nextProject("old")
    let busy = try w.nextProject("busy")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])

    let report = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60, dryRun: true))
    XCTAssertTrue(report.dryRun)
    XCTAssertEqual(report.removed.map(\.path), [PathSafety.physicalSystemPath(old).path])
    XCTAssertEqual(report.skipped.map(\.path), [PathSafety.physicalSystemPath(busy).path])
    XCTAssertGreaterThan(report.estimatedRemovedBytes, 0)
    XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: busy.path))
    XCTAssertTrue(try w.planFiles().isEmpty)
  }

  func testReclaimContinuesAfterARefusedFolder() throws {
    let w = try Workspace(activity: PathActivity(busyPart: "/busy/"))
    defer { w.cleanup() }
    let busy = try w.nextProject("busy")
    let idle = try w.nextProject("idle")
    try w.written(idle, ago: 60 * 60)
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])

    let report = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60))
    XCTAssertEqual(report.skipped.map(\.path), [PathSafety.physicalSystemPath(busy).path])
    XCTAssertEqual(report.skipped.first?.reason, "A process has build output open")
    XCTAssertEqual(report.removed.map(\.path), [PathSafety.physicalSystemPath(idle).path])
    XCTAssertTrue(FileManager.default.fileExists(atPath: busy.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: idle.path))
    XCTAssertTrue(try w.planFiles().isEmpty)
  }

  func testReclaimChecksOpenFilesOncePerFolder() throws {
    let activity = CountingActivity()
    let w = try Workspace(activity: activity)
    defer { w.cleanup() }
    try w.nextProject("a")
    try w.nextProject("b")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])

    let report = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60))
    XCTAssertEqual(report.removed.count, 2)
    XCTAssertEqual(activity.count, 2)
  }

  func testReclaimRefusesAtOnceWhileAnotherCleanupDeletes() throws {
    let activity = CountingActivity()
    let w = try Workspace(activity: activity)
    defer { w.cleanup() }
    w.service.cleanupLockDirectory = w.base.appendingPathComponent("coordination")
    let output = try w.nextProject("a")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])

    try CleanupExecutionLock.withLock(at: w.service.cleanupLockDirectory) {
      XCTAssertThrowsError(try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60))) { error in
        XCTAssertTrue(error.localizedDescription.contains("Another Hemdiff cleanup is running"))
      }
      XCTAssertEqual(activity.count, 0, "No folder was checked")
      // A dry run deletes nothing, so it runs.
      let dryRun = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60, dryRun: true))
      XCTAssertEqual(dryRun.removed.count, 1)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    XCTAssertEqual(try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60)).removed.count, 1)
  }

  func testReclaimRefusesAnAgeBelowOneMinute() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    XCTAssertThrowsError(try w.service.reclaim(ReclaimRequest(olderThan: 59)))
  }

  func testReclaimStopsWhenCancelled() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let output = try w.nextProject("a")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    let report = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60), cancelled: { true })
    XCTAssertEqual(report.stopReason, .cancelled)
    XCTAssertEqual(report.removed, [])
    XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
  }
  func testReclaimDeletesWhenTheDiskIsTooFullForAnyStateFile() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let output = try w.nextProject("app")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    var attempted: [String] = []
    w.service.state.storeRecord = { name, _ in
      attempted.append(name)
      return ENOSPC
    }

    let report = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60))
    XCTAssertEqual(report.skipped, [])
    XCTAssertEqual(report.removed.map(\.path), [PathSafety.physicalSystemPath(output).path])
    XCTAssertGreaterThan(report.estimatedRemovedBytes, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    // No start journal: without a stored plan nothing could recover from one.
    XCTAssertEqual(
      attempted.map { String($0.drop { $0 != "." }) }, [".plan.plist", ".receipt.json"])
    XCTAssertTrue(try w.planFiles().isEmpty)
  }

  func testReclaimStoresThePlanOfTheNextFolderOnceTheDiskHasSpace() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let first = try w.nextProject("a")
    let second = try w.nextProject("b")
    try w.written(second, ago: 60 * 60)
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    let store = w.service.state.storeRecord
    var plans: [(name: String, result: Int32)] = []
    w.service.state.storeRecord = { name, data in
      guard name.hasSuffix(".plan.plist") else { return store(name, data) }
      let result = plans.isEmpty ? ENOSPC : store(name, data)
      plans.append((name, result))
      return result
    }

    let report = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60))
    XCTAssertEqual(report.skipped, [])
    XCTAssertEqual(report.removed.map(\.path), [first, second].map { PathSafety.physicalSystemPath($0).path })
    XCTAssertEqual(plans.map(\.result), [ENOSPC, 0])
    let journals = try FileManager.default.contentsOfDirectory(atPath: w.state.path)
      .filter { $0.hasSuffix(".started.json") }
    XCTAssertEqual(journals, [], "A delete leaves no start journal behind")
    let storedID = try XCTUnwrap(plans.last?.name.replacingOccurrences(of: ".plan.plist", with: ""))
    XCTAssertTrue(FileManager.default.fileExists(atPath: w.state.appendingPathComponent(storedID + ".receipt.json").path))
    XCTAssertTrue(try w.planFiles().isEmpty)
  }

  func testReclaimSkipsAFolderWhenStoringThePlanFailsForAnotherReason() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    let output = try w.nextProject("app")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    w.service.state.storeRecord = { _, _ in EIO }

    let report = try w.service.reclaim(ReclaimRequest(olderThan: 30 * 60))
    XCTAssertEqual(report.removed, [])
    XCTAssertEqual(report.skipped.map(\.reason), ["Cannot durably persist state record"])
    XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
  }

  func testPrepareOnAFullDiskPointsToReclaim() throws {
    let w = try Workspace()
    defer { w.cleanup() }
    try w.nextProject("app")
    try w.service.grant(rootID: w.rootID, kinds: [.nextBuild])
    let id = try XCTUnwrap(w.service.inventory().candidates.first?.id)
    w.service.state.storeRecord = { _, _ in ENOSPC }

    XCTAssertThrowsError(try w.service.prepare(candidateIDs: [id])) { error in
      let message = error.localizedDescription
      XCTAssertTrue(message.contains("disk is full"), message)
      XCTAssertTrue(message.contains("hemdiff reclaim"), message)
      XCTAssertTrue(message.contains("reclaim_space"), message)
    }
  }
}
