import Foundation
import HemdiffPOSIX
import XCTest

@testable import HemdiffCore

private struct TestActivity: ArtifactActivityChecking {
  let state: ActivityAssessment.State
  func assess(project: URL, artifact: URL) throws -> ActivityAssessment {
    .init(state: state, detail: "Fixture activity: \(state)")
  }
}
private struct SlowActivity: ArtifactActivityChecking {
  func assess(project: URL, artifact: URL) throws -> ActivityAssessment {
    Thread.sleep(forTimeInterval: 0.65)
    return .init(state: .noDetectedActivity, detail: "Delayed fixture observation")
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
final class AgentServiceTests: XCTestCase {
  private struct Fixture {
    let base: URL, root: URL, project: URL, output: URL, state: URL
    let service: AgentArtifactService
    let rootID: String
    init(
      activity: ActivityAssessment.State = .noDetectedActivity, quiet: TimeInterval = 0,
      lifetime: TimeInterval = 300
    ) throws {
      base = FileManager.default.temporaryDirectory.appendingPathComponent(
        "hemdiff-service-\(UUID().uuidString)")
      root = base.appendingPathComponent("workspace")
      project = root.appendingPathComponent("project")
      output = project.appendingPathComponent(".next")
      state = base.appendingPathComponent("state")
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
      try Data("{\"private\":true}".utf8).write(to: project.appendingPathComponent("package.json"))
      try Data(repeating: 42, count: 4096).write(to: output.appendingPathComponent("chunk"))
      try Data("source".utf8).write(to: project.appendingPathComponent("source.ts"))
      service = try AgentArtifactService(
        stateDirectory: state, activityChecker: TestActivity(state: activity), quietInterval: quiet,
        planLifetime: lifetime)
      rootID = try service.configureRoot(root).id
    }
    func cleanup() { try? FileManager.default.removeItem(at: base) }
    func plan() throws -> CleanupPlan {
      try service.grant(rootID: rootID, kinds: [.nextBuild])
      return try service.prepare(candidateIDs: service.inventory().candidates.map(\.id))
    }
    func execute(_ plan: CleanupPlan) throws -> CleanupReceipt {
      try service.execute(planID: plan.id, expectedHostID: plan.hostID)
    }
  }
  func testDirectPlanningRefusesUnrecognizedAndNestedPaths() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try f.service.grant(rootID: f.rootID, kinds: [.nextBuild])
    let nested = f.output.appendingPathComponent("nested")
    try FileManager.default.createDirectory(
      at: nested.appendingPathComponent(".next"), withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: nested.appendingPathComponent("package.json"))
    let nestedID = "nextBuild:" + nested.appendingPathComponent(".next").standardizedFileURL.path
    XCTAssertThrowsError(try f.service.prepare(candidateIDs: [nestedID]))
    let sourceID =
      "nextBuild:" + f.project.appendingPathComponent("source.ts").standardizedFileURL.path
    XCTAssertThrowsError(try f.service.prepare(candidateIDs: [sourceID]))
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: f.project.appendingPathComponent("source.ts").path))
  }
  func testLinuxBindMountBoundary() throws {
    guard let path = ProcessInfo.processInfo.environment["HEMDIFF_TEST_MOUNT_ROOT"] else {
      throw XCTSkip("Requires disposable Linux mount fixture")
    }
    let root = URL(fileURLWithPath: path)
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(
      "hemdiff-mount-state-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let service = try AgentArtifactService(
      stateDirectory: base, activityChecker: TestActivity(state: .noDetectedActivity),
      quietInterval: 0)
    let configured = try service.configureRoot(root)
    try service.grant(rootID: configured.id, kinds: [.nextBuild])
    let inventory = try service.inventory()
    XCTAssertTrue(inventory.candidates.isEmpty)
    XCTAssertFalse(inventory.errors.isEmpty)
    let output = root.appendingPathComponent("project/.next")
    XCTAssertThrowsError(try service.prepare(candidateIDs: ["nextBuild:" + output.path]))
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: output.appendingPathComponent("keep").path))
  }
  func testPlanCannotExpireDuringInspectionAndThenDelete() throws {
    let f = try Fixture(lifetime: 0.5)
    defer { f.cleanup() }
    let plan = try f.plan()
    let slow = try AgentArtifactService(
      stateDirectory: f.state, activityChecker: SlowActivity(), quietInterval: 0)
    XCTAssertThrowsError(try slow.execute(planID: plan.id, expectedHostID: plan.hostID))
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.output.path))
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: f.state.appendingPathComponent(plan.id + ".started.json").path))
  }
  func testAbandonedExecutionsDoNotExhaustManifestQuota() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let state = try AgentState(url: f.state)
    var previous: CleanupPlan?
    for _ in 0..<34 {
      let plan = try f.plan()
      if let previous {
        XCTAssertEqual(try f.service.receipt(planID: previous.id).outcome, .interrupted)
        XCTAssertFalse(state.exists(previous.id + ".plan.plist"))
        XCTAssertFalse(state.exists(previous.id + ".started.json"))
      }
      try state.write(["planID": plan.id], to: plan.id + ".started.json")
      previous = plan
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.output.path))
  }
  func testToolCacheKindsAreNeitherListedNorPlanned() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let containerKinds = Set(ArtifactKind.allCases.filter(\.isKnownContainerArtifact))
    try f.service.grant(rootID: f.rootID, kinds: containerKinds.union([.nextBuild]))
    var ids: [String] = []
    for container in ArtifactContainers.all(in: f.root) {
      let name: String
      switch container.children {
      case .each, .eachFromOtherVendors: name = "Example"
      case let .named(names): name = names[0]
      }
      let child = container.url.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
      try Data("cached".utf8).write(to: child.appendingPathComponent("payload"))
      ids.append("\(container.kind.rawValue):\(child.standardizedFileURL.path)")
    }
    let inventory = try f.service.inventory()
    XCTAssertEqual(inventory.candidates.map(\.artifact.kind), [.nextBuild])
    for id in ids {
      XCTAssertThrowsError(try f.service.prepare(candidateIDs: [id]), id)
    }
    for container in ArtifactContainers.all(in: f.root) {
      XCTAssertTrue(FileManager.default.fileExists(atPath: container.url.path))
    }
  }
  func testReadConfigurationDoesNotAuthorizeDeletion() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let inventory = try f.service.inventory()
    XCTAssertEqual(inventory.candidates.count, 1)
    XCTAssertFalse(inventory.candidates[0].authorized)
    XCTAssertThrowsError(try f.service.prepare(candidateIDs: inventory.candidates.map(\.id)))
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.output.path))
  }
  func testSuccessfulCleanupAndDurableIdempotentReceipt() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let plan = try f.plan()
    let result = try f.execute(plan)
    XCTAssertEqual(result.outcome, .completed)
    XCTAssertTrue(result.accountingComplete)
    XCTAssertGreaterThan(result.estimatedRemovedBytes, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.output.path))
    XCTAssertEqual(
      try String(contentsOf: f.project.appendingPathComponent("source.ts"), encoding: .utf8),
      "source")
    let fresh = try AgentArtifactService(stateDirectory: f.state)
    XCTAssertEqual(try fresh.execute(planID: plan.id, expectedHostID: plan.hostID), result)
    XCTAssertEqual(try fresh.receipt(planID: plan.id), result)
  }
  func testRevokedPermissionInvalidatesPlan() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let plan = try f.plan()
    try f.service.revoke(rootID: f.rootID)
    XCTAssertThrowsError(try f.execute(plan))
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.output.path))
  }
  func testChildContentReplacementInvalidatesPlan() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let plan = try f.plan()
    try Data(repeating: 43, count: 4096).write(to: f.output.appendingPathComponent("chunk"))
    XCTAssertThrowsError(try f.execute(plan))
  }
  func testDirectoryReplacementInvalidatesPlan() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let plan = try f.plan()
    try FileManager.default.moveItem(at: f.output, to: f.project.appendingPathComponent("old"))
    try FileManager.default.createDirectory(at: f.output, withIntermediateDirectories: true)
    XCTAssertThrowsError(try f.execute(plan))
  }
  func testChangedMarkerInvalidatesPlan() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let plan = try f.plan()
    try Data("{\"changed\":true}".utf8).write(to: f.project.appendingPathComponent("package.json"))
    XCTAssertThrowsError(try f.execute(plan))
  }
  func testWrongHostAndMalformedIDRefused() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let plan = try f.plan()
    XCTAssertThrowsError(try f.service.execute(planID: plan.id, expectedHostID: UUID().uuidString))
    XCTAssertThrowsError(
      try f.service.execute(planID: "../configuration", expectedHostID: plan.hostID))
  }
  func testExpiredPlanRefused() throws {
    let f = try Fixture(lifetime: 0.001)
    defer { f.cleanup() }
    let plan = try f.plan()
    Thread.sleep(forTimeInterval: 0.02)
    XCTAssertThrowsError(try f.execute(plan))
  }
  func testBusyUnknownAndRecentOutputsRefused() throws {
    for status in [ActivityAssessment.State.busy, .unknown] {
      let f = try Fixture(activity: status)
      defer { f.cleanup() }
      XCTAssertThrowsError(try f.plan())
    }
    let f = try Fixture(quiet: 30)
    defer { f.cleanup() }
    XCTAssertThrowsError(try f.plan())
  }
  func testDescendantLinkIsUnlinkedWithoutTouchingTarget() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let outside = f.base.appendingPathComponent("outside")
    try Data("precious".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(
      at: f.output.appendingPathComponent("link"), withDestinationURL: outside)
    let plan = try f.plan()
    XCTAssertEqual(try f.execute(plan).outcome, .completed)
    XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "precious")
  }
  func testReplacedLinkIsRefused() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let link = f.output.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/first")
    let plan = try f.plan()
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/second")
    XCTAssertThrowsError(try f.execute(plan))
  }
  func testRootAndAncestorLinksRefused() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let link = f.base.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.root)
    XCTAssertThrowsError(try f.service.configureRoot(link))
    XCTAssertThrowsError(try f.service.configureRoot(link.appendingPathComponent("project")))
  }
  func testNestedVersionControlRefused() throws {
    for name in [".git", ".hg", ".svn"] {
      let f = try Fixture()
      defer { f.cleanup() }
      try Data("metadata".utf8).write(to: f.output.appendingPathComponent(name))
      let result = try f.service.inventory()
      XCTAssertTrue(result.candidates.isEmpty)
      XCTAssertFalse(result.errors.isEmpty)
    }
  }
  func testNestedVersionControlInOtherLetterCaseRefused() throws {
    for name in [".GIT", ".Hg", ".SVN"] {
      let f = try Fixture()
      defer { f.cleanup() }
      let nested = f.output.appendingPathComponent("vendor/" + name)
      try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
      try Data("ref: refs/heads/main".utf8).write(to: nested.appendingPathComponent("HEAD"))
      XCTAssertTrue(try f.service.inventory().candidates.isEmpty, name)
      try f.service.grant(rootID: f.rootID, kinds: [.nextBuild])
      let id = "nextBuild:" + f.output.standardizedFileURL.path
      XCTAssertThrowsError(try f.service.prepare(candidateIDs: [id]), name) { error in
        XCTAssertEqual(
          error.localizedDescription, "Nested version-control data cannot be cleaned", name)
      }
      XCTAssertTrue(FileManager.default.fileExists(atPath: nested.appendingPathComponent("HEAD").path))
    }
  }
  func testGitTrackedOutputRefused() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    XCTAssertEqual(try HostCommand.run(["/usr/bin/git", "-C", f.project.path, "init", "-q"]).0, 0)
    XCTAssertEqual(
      try HostCommand.run(["/usr/bin/git", "-C", f.project.path, "add", ".next/chunk"]).0, 0)
    XCTAssertThrowsError(try f.plan())
  }
  func testInventoryGoesOnAfterAFileDisappearsDuringTheScan() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    // Names are visited in order, so `aaa` is checked before `project`.
    let vanishing = f.root.appendingPathComponent("aaa")
    try Data("temporary".utf8).write(to: vanishing)
    var checks = 0
    let result = try f.service.inventory(cancelled: {
      checks += 1
      // The first check is at the start of the root folder, before its names are read.
      if checks == 2 { try? FileManager.default.removeItem(at: vanishing) }
      return false
    })
    XCTAssertEqual(result.errors, [])
    XCTAssertEqual(
      result.candidates.map(\.artifact.path), [PathSafety.physicalSystemPath(f.output).path])
  }
  func testPlanEstimateCountsAHardLinkedFileOnceAndNotWhenItLivesOutside() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let size = 1_048_576
    let store = f.base.appendingPathComponent("store")
    try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
    try Data(repeating: 7, count: size).write(to: store.appendingPathComponent("package"))
    try FileManager.default.linkItem(
      at: store.appendingPathComponent("package"), to: f.output.appendingPathComponent("package"))
    try Data(repeating: 8, count: size).write(to: f.output.appendingPathComponent("first"))
    try FileManager.default.linkItem(
      at: f.output.appendingPathComponent("first"), to: f.output.appendingPathComponent("second"))
    let estimate = try f.plan().estimatedBytes
    XCTAssertGreaterThanOrEqual(estimate, Int64(size))
    XCTAssertLessThan(estimate, Int64(size) * 2)
  }
  func testStateModesAndLinksAreRefused() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let bad = f.base.appendingPathComponent("bad")
    try FileManager.default.createDirectory(
      at: bad, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    XCTAssertThrowsError(try AgentArtifactService(stateDirectory: bad))
    let link = f.base.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.state)
    XCTAssertThrowsError(try AgentArtifactService(stateDirectory: link))
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o644],
      ofItemAtPath: f.state.appendingPathComponent("configuration.json").path)
    XCTAssertThrowsError(try f.service.status())
  }
  func testInterruptedJournalNeverDeletesOnRetry() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let plan = try f.plan()
    let state = try AgentState(url: f.state)
    try state.write(["planID": plan.id], to: plan.id + ".started.json")
    let result = try f.service.receipt(planID: plan.id)
    XCTAssertEqual(result.outcome, .interrupted)
    XCTAssertFalse(result.accountingComplete)
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.output.path))
    XCTAssertEqual(try f.execute(plan), result)
    XCTAssertFalse(state.exists(plan.id + ".plan.plist"))
    XCTAssertEqual(result.plannedArtifactIDs, plan.candidates.map(\.id))
  }
  func testOpeningTheStateRemovesTemporaryFilesOlderThanAnHour() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let abandoned = f.state.appendingPathComponent(".write-1-1")
    let recent = f.state.appendingPathComponent(".write-1-2")
    try Data(repeating: 1, count: 4096).write(to: abandoned)
    try Data(repeating: 1, count: 4096).write(to: recent)
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: abandoned.path)
    _ = try AgentState(url: f.state)
    XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
  }
  func testOpeningANewStateFolderWaitsWhileAnotherProcessCreatesIt() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(
      "hemdiff-new-state-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    let state = PathSafety.physicalSystemPath(base.appendingPathComponent("state"))
    let directory = state.path.withCString { hmd_private_directory($0) }
    XCTAssertGreaterThanOrEqual(directory, 0)
    defer { _ = hmd_close(directory) }
    // The lock of a process that is creating the configuration at this moment.
    let lock = hmd_lock(directory)
    XCTAssertGreaterThanOrEqual(lock, 0)
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { _ = hmd_close(lock) }

    XCTAssertNoThrow(try AgentState(url: state))
  }
  func testReadsAnswerWhileAnotherOperationHoldsTheStateLockAndChangesAreRefused() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let holder = try AgentState(url: f.state)
    try holder.locked {
      let second = try AgentArtifactService(
        stateDirectory: f.state, activityChecker: TestActivity(state: .noDetectedActivity))
      XCTAssertEqual(try second.status().roots.map(\.id), [f.rootID])
      XCTAssertGreaterThan(try second.diskSpace(at: f.root).totalBytes, 0)
      XCTAssertEqual(try second.inventory().candidates.count, 1)
      XCTAssertEqual(try second.reclaimable().deletableFolders, 0)
      XCTAssertThrowsError(try second.setMinimumAge(600))
      XCTAssertThrowsError(try f.service.grant(rootID: f.rootID, kinds: [.nextBuild]))
    }
  }
  func testCancelledInventoryAndPlanningDoNotMutate() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    XCTAssertTrue(try f.service.inventory(cancelled: { true }).cancelled)
    let ids = try f.service.inventory().candidates.map(\.id)
    try f.service.grant(rootID: f.rootID, kinds: [.nextBuild])
    XCTAssertThrowsError(try f.service.prepare(candidateIDs: ids, cancelled: { true }))
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.output.path))
  }
  func testCommandDeadlineAfterOutputClosesAndCancellation() throws {
    let start = Date()
    XCTAssertThrowsError(try HostCommand.run(["/bin/sh", "-c", "exec 1>&-; sleep 10"], timeout: 1))
    XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    XCTAssertThrowsError(try HostCommand.run(["/bin/sh", "-c", "sleep 10"], cancelled: { true }))
  }
  #if os(macOS)
    func testACommandGetsOnlyItsThreeStandardDescriptors() throws {
      // A descriptor without close-on-exec, like the write end of another call's pipe.
      let open = Darwin.open("/dev/null", O_RDONLY)
      XCTAssertGreaterThanOrEqual(open, 0)
      let inherited: Int32 = 47
      XCTAssertEqual(dup2(open, inherited), inherited)
      close(open)
      defer { close(inherited) }
      let result = try HostCommand.run([
        "/bin/sh", "-c", "if true <&47; then echo open; else echo closed; fi",
      ])
      XCTAssertEqual(String(decoding: result.1, as: UTF8.self), "closed\n")
    }
  #endif
  func testACommandThatEndsAtOnceReturnsAtOnce() throws {
    // One slow start on a busy machine must not fail the test, so the middle of five counts.
    var seconds: [TimeInterval] = []
    for _ in 0..<5 {
      let start = Date()
      XCTAssertEqual(try HostCommand.run(["/usr/bin/true"]).0, 0)
      seconds.append(Date().timeIntervalSince(start))
    }
    XCTAssertLessThan(seconds.sorted()[2], 0.08)
  }
  func testKnownIdleBuildProcessWithProjectCWDIsBusy() throws {
    #if os(macOS) || os(Linux)
      let f = try Fixture()
      defer { f.cleanup() }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
      process.arguments = ["-c", "import time; time.sleep(10)"]
      process.currentDirectoryURL = f.project
      try process.run()
      defer {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
      }
      Thread.sleep(forTimeInterval: 0.1)
      let assessment = try HostArtifactActivityChecker().assess(
        project: f.project, artifact: f.output)
      XCTAssertEqual(assessment.state, .busy, assessment.detail)
    #endif
  }
  #if os(macOS)
    func testACancelDuringTheOpenFilesCheckIsACancel() throws {
      let f = try Fixture()
      defer { f.cleanup() }
      // The first check comes before `lsof` starts. Every later check is a cancel.
      var checks = 0
      XCTAssertThrowsError(
        try HostArtifactActivityChecker().assess(
          project: f.project, artifact: f.output,
          cancelled: {
            checks += 1
            return checks > 1
          })
      ) { error in XCTAssertTrue(error is CancellationError, "\(error)") }
    }
  #endif
  func testInternalAndExternalHardlinksRemainSafe() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let original = f.output.appendingPathComponent("chunk")
    let sibling = f.output.appendingPathComponent("second")
    let external = f.base.appendingPathComponent("external")
    try FileManager.default.linkItem(at: original, to: sibling)
    try FileManager.default.linkItem(at: original, to: external)
    let plan = try f.plan()
    XCTAssertEqual(try f.execute(plan).outcome, .completed)
    XCTAssertEqual(try Data(contentsOf: external), Data(repeating: 42, count: 4096))
  }
  func testDeletingOneFileWithThousandsOfNamesStaysFast() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let original = f.output.appendingPathComponent("chunk")
    for index in 0..<6_000 {
      try FileManager.default.linkItem(at: original, to: f.output.appendingPathComponent("name-\(index)"))
    }
    let candidate = try XCTUnwrap(f.service.inventory().candidates.first)
    let stamp = try ArtifactFilesystem.snapshot(
      candidate.artifact, quietInterval: 0, now: Date(), cancelled: { false })
    let start = Date()
    _ = try ArtifactFilesystem.remove(candidate.artifact, stamp: stamp, cancelled: { false })
    let seconds = Date().timeIntervalSince(start)
    print("Removing 6,000 names of one file took \(seconds) seconds")
    // Work that grows with the square of the names takes 20 seconds or more here.
    XCTAssertLessThan(seconds, 5)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.output.path))
  }
  func testPublicPlanExcludesPrivateManifestAndMarkerContents() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let plan = try f.plan()
    let encoded = String(decoding: try JSONEncoder().encode(plan), as: UTF8.self)
    XCTAssertFalse(encoded.contains("snapshots"))
    XCTAssertFalse(encoded.contains("markerDigests"))
    let storedPlan: StoredCleanupPlan = try AgentState(url: f.state).read(plan.id + ".plan.plist")
    let stored = String(decoding: try JSONEncoder().encode(storedPlan), as: UTF8.self)
    XCTAssertTrue(stored.contains("markerDigests"))
    XCTAssertFalse(stored.contains("private\\\":true"))
  }
  func testCompletedManifestIsRemovedButReceiptSurvives() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let plan = try f.plan()
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: f.state.appendingPathComponent(plan.id + ".plan.plist").path))
    let receipt = try f.execute(plan)
    XCTAssertEqual(receipt.outcome, .completed)
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: f.state.appendingPathComponent(plan.id + ".plan.plist").path))
    XCTAssertEqual(try f.service.receipt(planID: plan.id).outcome, .completed)
    XCTAssertEqual(try f.execute(plan).outcome, .completed)
  }
  func testReceiptsOlderThanThirtyDaysAreRemovedOncePerService() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try f.service.grant(rootID: f.rootID, kinds: [.nextBuild])
    let ids = try f.service.inventory().candidates.map(\.id)
    func service() throws -> AgentArtifactService {
      try AgentArtifactService(
        stateDirectory: f.state, activityChecker: TestActivity(state: .noDetectedActivity),
        quietInterval: 0)
    }
    let pending = try service().prepare(candidateIDs: ids)
    let state = try AgentState(url: f.state)
    func receipt(_ id: String, daysAgo: Double) throws -> URL {
      try state.write(
        CleanupReceipt(
          planID: id, hostID: pending.hostID, finishedAt: Date(), outcome: .completed,
          plannedArtifactIDs: [], removedArtifactIDs: [], estimatedRemovedBytes: 0, failures: [:],
          accountingComplete: true), to: id + ".receipt.json")
      let url = f.state.appendingPathComponent(id + ".receipt.json")
      try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)], ofItemAtPath: url.path)
      return url
    }
    let withPlan = try receipt(pending.id, daysAgo: 40)
    let old = try receipt(UUID().uuidString, daysAgo: 31)
    let recent = try receipt(UUID().uuidString, daysAgo: 29)

    _ = try f.service.prepare(candidateIDs: ids)
    XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: withPlan.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))

    let later = try receipt(UUID().uuidString, daysAgo: 31)
    _ = try f.service.prepare(candidateIDs: ids)
    XCTAssertTrue(FileManager.default.fileExists(atPath: later.path), "One service object looks once")

    _ = try service().prepare(candidateIDs: ids)
    XCTAssertFalse(FileManager.default.fileExists(atPath: later.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: withPlan.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
  }
  func testExpiredManifestIsRemovedWhenPreparingAgain() throws {
    let f = try Fixture(lifetime: 0.001)
    defer { f.cleanup() }
    let first = try f.plan()
    Thread.sleep(forTimeInterval: 0.01)
    _ = try f.plan()
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: f.state.appendingPathComponent(first.id + ".plan.plist").path))
  }
  func testMigratedStateRefused() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let state = try AgentState(url: f.state)
    let config = try state.configuration()
    let changed = AgentConfiguration(
      version: 1, hostID: config.hostID, machineBinding: "other-machine", roots: config.roots)
    try state.write(changed, to: "configuration.json")
    XCTAssertThrowsError(try f.service.status())
    XCTAssertThrowsError(try AgentArtifactService(stateDirectory: f.state))
  }
  func testCancellationAfterJournalProducesDurablePartialReceipt() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let plan = try f.plan()
    let result = try f.service.execute(
      planID: plan.id, expectedHostID: plan.hostID,
      cancelled: {
        FileManager.default.fileExists(
          atPath: f.state.appendingPathComponent(plan.id + ".started.json").path)
      })
    XCTAssertEqual(result.outcome, .partial)
    XCTAssertFalse(result.accountingComplete)
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.output.path))
    XCTAssertEqual(try f.execute(plan), result)
  }
  func testSpecialFileRefusedWithoutBlocking() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let fifo = f.output.appendingPathComponent("fifo")
    XCTAssertEqual(try HostCommand.run(["/usr/bin/mkfifo", fifo.path]).0, 0)
    let inventory = try f.service.inventory()
    XCTAssertTrue(inventory.candidates.isEmpty)
    XCTAssertFalse(inventory.errors.isEmpty)
  }
  func testNewEntryDuringDeletionIsPreserved() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try Data("second".utf8).write(to: f.output.appendingPathComponent("z-last"))
    let candidate = try XCTUnwrap(f.service.inventory().candidates.first)
    let snapshot = try ArtifactFilesystem.snapshot(
      candidate.artifact, quietInterval: 0, now: Date(), cancelled: { false })
    var steps = 0
    let added = f.output.appendingPathComponent("new-source")
    XCTAssertThrowsError(
      try ArtifactFilesystem.remove(
        candidate.artifact, stamp: snapshot,
        cancelled: {
          steps += 1
          if steps == 3 { try? Data("keep".utf8).write(to: added) }
          return false
        }))
    XCTAssertEqual(try String(contentsOf: added, encoding: .utf8), "keep")
  }
  func testSharedHardlinksAcrossArtifactsRefusedBeforeMutation() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let modules = f.project.appendingPathComponent("node_modules")
    try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
    try FileManager.default.linkItem(
      at: f.output.appendingPathComponent("chunk"), to: modules.appendingPathComponent("alias"))
    try f.service.grant(rootID: f.rootID, kinds: [.nextBuild, .nodeModules])
    XCTAssertThrowsError(
      try f.service.prepare(candidateIDs: f.service.inventory().candidates.map(\.id)))
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: f.output.appendingPathComponent("chunk").path))
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: modules.appendingPathComponent("alias").path))
  }
  func testAPlanWithOneFolderIsCheckedOnceBeforeTheDelete() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try f.service.grant(rootID: f.rootID, kinds: [.nextBuild, .nodeModules])
    let activity = CountingActivity()
    let service = try AgentArtifactService(
      stateDirectory: f.state, activityChecker: activity, quietInterval: 0)
    let ids = try service.inventory().candidates.map(\.id)
    let one = try service.prepare(candidateIDs: ids)
    XCTAssertEqual(try service.execute(planID: one.id, expectedHostID: one.hostID).outcome, .completed)
    XCTAssertEqual(activity.count, 2, "One check in prepare and one in execute")

    // A plan with several folders checks all of them, then each again right before its delete.
    try Data("{\"private\":true}".utf8).write(to: f.project.appendingPathComponent("package.json"))
    for name in [".next", "node_modules"] {
      let folder = f.project.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data("output".utf8).write(to: folder.appendingPathComponent("file"))
    }
    let two = try service.prepare(candidateIDs: service.inventory().candidates.map(\.id))
    XCTAssertEqual(two.candidates.count, 2)
    XCTAssertEqual(try service.execute(planID: two.id, expectedHostID: two.hostID).outcome, .completed)
    XCTAssertEqual(activity.count, 2 + 2 + 4)
  }
  func testBothSiblingArtifactsCanBeCleanedInOnePlan() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let modules = f.project.appendingPathComponent("node_modules")
    try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
    try Data("dependency".utf8).write(to: modules.appendingPathComponent("module.js"))
    try f.service.grant(rootID: f.rootID, kinds: [.nextBuild, .nodeModules])
    let plan = try f.service.prepare(candidateIDs: f.service.inventory().candidates.map(\.id))
    XCTAssertEqual(try f.execute(plan).outcome, .completed)
  }

}
