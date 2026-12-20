import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import HemdiffCore

private struct IdleInteractiveActivity: ArtifactActivityChecking {
  func assess(project: URL, artifact: URL) throws -> ActivityAssessment {
    .init(state: .noDetectedActivity, detail: "Fixture")
  }
}

private struct BusyInteractiveActivity: ArtifactActivityChecking {
  func assess(project: URL, artifact: URL) throws -> ActivityAssessment {
    .init(state: .busy, detail: "A process has build output open")
  }
}

private final class SlowFinalInspection: ArtifactActivityChecking, @unchecked Sendable {
  private var calls = 0
  func assess(project: URL, artifact: URL) throws -> ActivityAssessment {
    calls += 1
    if calls == 3 { Thread.sleep(forTimeInterval: 1.1) }
    return .init(state: .noDetectedActivity, detail: "Fixture")
  }
}

final class InteractiveCleanupTests: XCTestCase {
  private func fixture(xcode: Bool = false) throws -> (URL, Artifact) {
    let home = PathSafety.physicalSystemPath(
      FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let project =
      xcode
      ? ArtifactContainers.xcodeDerivedDataRoot(in: home) : home.appendingPathComponent("project")
    let output = project.appendingPathComponent(xcode ? "Example-abcdef" : ".next")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    if !xcode { try Data("{}".utf8).write(to: project.appendingPathComponent("package.json")) }
    try Data("original".utf8).write(to: output.appendingPathComponent("output"))
    return (
      home,
      Artifact(
        kind: xcode ? .xcodeDerivedData : .nextBuild, path: output.path,
        projectPath: project.path, allocatedBytes: 0, createdAt: nil, modifiedAt: nil,
        fileIdentity: try ArtifactFileIdentity.capture(at: output))
    )
  }
  func testExplicitOverrideDeletesBusyRecentOutputAndChangesAfterReview() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(
      activity: BusyInteractiveActivity(),
      coordinationDirectory: home.appendingPathComponent("coordination"))
    XCTAssertThrowsError(try service.prepare([artifact]))
    let plan = try service.prepare([artifact], allowingActiveOutput: true)
    XCTAssertTrue(plan.allowsActiveOutput)
    try Data("new build output".utf8).write(to: artifact.url.appendingPathComponent("output"))
    try Data("another file".utf8).write(to: artifact.url.appendingPathComponent("new-output"))
    let result = service.execute(plan)
    XCTAssertEqual(result.reclaimedIDs, [artifact.id])
    XCTAssertTrue(result.failures.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.projectURL.appendingPathComponent("package.json").path))
  }

  func testOverrideRejectsReplacedRoot() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(activity: BusyInteractiveActivity(),
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact], allowingActiveOutput: true)
    try FileManager.default.moveItem(at: artifact.url, to: home.appendingPathComponent("original"))
    try FileManager.default.createDirectory(at: artifact.url, withIntermediateDirectories: true)
    try Data("replacement".utf8).write(to: artifact.url.appendingPathComponent("keep"))
    XCTAssertTrue(service.execute(plan).reclaimedIDs.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.url.appendingPathComponent("keep").path))
  }

  func testOverrideDoesNotFollowSymlinkAndRejectsNestedVersionControl() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let outside = home.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: outside.appendingPathComponent("keep"))
    try FileManager.default.createSymbolicLink(at: artifact.url.appendingPathComponent("link"), withDestinationURL: outside)
    let service = InteractiveCleanup(activity: BusyInteractiveActivity(),
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact], allowingActiveOutput: true)
    try FileManager.default.createDirectory(at: artifact.url.appendingPathComponent(".git"), withIntermediateDirectories: true)
    XCTAssertTrue(service.execute(plan).reclaimedIDs.isEmpty)
    try FileManager.default.removeItem(at: artifact.url.appendingPathComponent(".git"))
    XCTAssertEqual(service.execute(plan).reclaimedIDs, [artifact.id])
    XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("keep"), encoding: .utf8), "keep")
  }

  func testOverrideStillRejectsChangedProjectMarker() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(activity: BusyInteractiveActivity(),
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact], allowingActiveOutput: true)
    try Data("{\"changed\":true}".utf8).write(to: artifact.projectURL.appendingPathComponent("package.json"))
    XCTAssertFalse(service.execute(plan).failures.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.path))
  }

  func testReviewExpiringDuringFinalInspectionPreservesOutput() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(
      activity: SlowFinalInspection(), quietInterval: 0, lifetime: 1,
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact])
    let result = service.execute(plan)
    XCTAssertTrue(result.reclaimedIDs.isEmpty)
    XCTAssertFalse(result.failures.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.path))
  }
  func testDescendantChangedAfterReviewPreservesWholeSelection() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(
      activity: IdleInteractiveActivity(), quietInterval: 0,
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact])
    try Data("new user content".utf8).write(to: artifact.url.appendingPathComponent("output"))
    let result = service.execute(plan)
    XCTAssertTrue(result.reclaimedIDs.isEmpty)
    XCTAssertFalse(result.failures.isEmpty)
    XCTAssertEqual(
      try String(contentsOf: artifact.url.appendingPathComponent("output"), encoding: .utf8),
      "new user content")
  }
  func testKnownXcodeContainerUsesSameReviewAndRemoval() throws {
    let (home, artifact) = try fixture(xcode: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(
      validator: ArtifactReclaimer(homeDirectory: home), activity: IdleInteractiveActivity(),
      quietInterval: 0, coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact])
    XCTAssertGreaterThan(plan.estimatedBytes, 0)
    XCTAssertEqual(service.execute(plan).reclaimedIDs, [artifact.id])
    XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.projectPath))
  }
  func testContainerBypassIsNotAvailableToHeadlessSnapshot() throws {
    let (home, artifact) = try fixture(xcode: true)
    defer { try? FileManager.default.removeItem(at: home) }
    XCTAssertThrowsError(
      try ArtifactFilesystem.snapshot(artifact, quietInterval: 0, now: Date(), cancelled: { false })
    )
    let service = InteractiveCleanup(
      activity: IdleInteractiveActivity(), quietInterval: 0,
      coordinationDirectory: home.appendingPathComponent("coordination"))
    XCTAssertThrowsError(try service.prepare([artifact]))
  }
  func testCancelledPreparationDoesNotDeleteAndForeignPlanIsRejected() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(
      activity: IdleInteractiveActivity(), quietInterval: 0,
      coordinationDirectory: home.appendingPathComponent("coordination"))
    XCTAssertThrowsError(try service.prepare([artifact], cancelled: { true }))
    let plan = try service.prepare([artifact])
    let other = InteractiveCleanup(
      activity: IdleInteractiveActivity(), quietInterval: 0,
      coordinationDirectory: home.appendingPathComponent("coordination"))
    XCTAssertTrue(other.execute(plan).reclaimedIDs.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.path))
  }
  func testMarkerChangedDuringConfirmationPreservesOutput() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(
      activity: IdleInteractiveActivity(), quietInterval: 0,
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact])
    try Data("{\"changed\":true}".utf8).write(
      to: artifact.projectURL.appendingPathComponent("package.json"))
    XCTAssertFalse(service.execute(plan).failures.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.path))
  }
  func testStreamingCleanupKeepsNestedRepositoryAndDeletesAroundIt() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let nested = artifact.url.appendingPathComponent("nested")
    try FileManager.default.createDirectory(
      at: nested.appendingPathComponent(".git"), withIntermediateDirectories: true)
    // This name sorts before .git; the repository must be recognized before deletion.
    let source = nested.appendingPathComponent("!keep.swift")
    try Data("source".utf8).write(to: source)
    let otherOutput = artifact.projectURL.appendingPathComponent("node_modules")
    try FileManager.default.createDirectory(at: otherOutput, withIntermediateDirectories: true)
    try Data("dependency".utf8).write(to: otherOutput.appendingPathComponent("output"))
    let other = Artifact(
      kind: .nodeModules, path: otherOutput.path, projectPath: artifact.projectPath,
      allocatedBytes: 0, createdAt: nil, modifiedAt: nil,
      fileIdentity: try ArtifactFileIdentity.capture(at: otherOutput))
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact, other], allowingActiveOutput: true)
    let result = service.execute(plan)
    XCTAssertEqual(result.reclaimedIDs, [artifact.id, other.id])
    XCTAssertTrue(result.failures.isEmpty)
    XCTAssertEqual(result.keptRepositories, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.url.appendingPathComponent("output").path))
    XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "source")
    XCTAssertTrue(FileManager.default.fileExists(atPath: nested.appendingPathComponent(".git").path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
  }

  func testCleanupLeavesAPipeInPlaceAndDeletesEverythingAroundIt() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let cache = artifact.url.appendingPathComponent("cache/server", isDirectory: true)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let pipe = cache.appendingPathComponent("z-pipe")
    XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
    let besidePipe = cache.appendingPathComponent("chunk.js")
    try Data(repeating: 1, count: 4_096).write(to: besidePipe)
    let rootPipe = artifact.url.appendingPathComponent("a-pipe")
    XCTAssertEqual(mkfifo(rootPipe.path, 0o600), 0)
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact], allowingActiveOutput: true)
    let result = service.execute(plan)
    XCTAssertEqual(result.reclaimedIDs, [artifact.id])
    XCTAssertTrue(result.failures.isEmpty)
    XCTAssertEqual(result.keptSpecialFiles, 2)
    XCTAssertGreaterThan(result.reclaimedBytes, 0)
    XCTAssertTrue(FileManager.default.fileExists(atPath: pipe.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: rootPipe.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: besidePipe.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.url.appendingPathComponent("output").path))
  }

  func testStreamingCleanupRechecksGitIndexAfterReview() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact], allowingActiveOutput: true)
    XCTAssertEqual(try HostCommand.run(["/usr/bin/git", "-C", artifact.projectPath, "init", "-q"]).0, 0)
    XCTAssertEqual(try HostCommand.run(["/usr/bin/git", "-C", artifact.projectPath, "add", ".next/output"]).0, 0)
    let result = service.execute(plan)
    XCTAssertTrue(result.reclaimedIDs.isEmpty)
    XCTAssertTrue(result.failures[artifact.id]?.contains("Git-tracked") == true)
    XCTAssertEqual(
      try String(contentsOf: artifact.url.appendingPathComponent("output"), encoding: .utf8), "original")
  }

  func testProgressReportsEachFolderAndTheBytesRemoved() throws {
    let (home, unavailable) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    try FileManager.default.removeItem(at: unavailable.url)
    let output = unavailable.projectURL.appendingPathComponent("node_modules")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    try Data(repeating: 5, count: 65_536).write(to: output.appendingPathComponent("package.tgz"))
    let available = Artifact(
      kind: .nodeModules, path: output.path, projectPath: unavailable.projectPath,
      allocatedBytes: 65_536, createdAt: nil, modifiedAt: nil,
      fileIdentity: try ArtifactFileIdentity.capture(at: output))
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([unavailable, available], allowingActiveOutput: true)
    let progress = CleanupProgress()
    XCTAssertEqual(progress.state, CleanupProgress.State())

    let result = service.execute(plan, progress: progress)

    let state = progress.state
    XCTAssertEqual(state.removedIDs, [available.id])
    XCTAssertEqual(state.failures[unavailable.id], result.failures[unavailable.id])
    XCTAssertEqual(state.removedBytes, result.reclaimedBytes)
    XCTAssertGreaterThanOrEqual(state.removedBytes, 65_536)
    XCTAssertNil(state.currentPath)
  }

  func testUnavailableCachedFolderDoesNotBlockOtherSelectedOutput() throws {
    let (home, unavailable) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    try FileManager.default.removeItem(at: unavailable.url)
    let output = unavailable.projectURL.appendingPathComponent("node_modules")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let available = Artifact(
      kind: .nodeModules, path: output.path, projectPath: unavailable.projectPath,
      allocatedBytes: 4096, createdAt: nil, modifiedAt: nil,
      fileIdentity: try ArtifactFileIdentity.capture(at: output))
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([unavailable, available], allowingActiveOutput: true)
    XCTAssertEqual(plan.skippedArtifactCount, 1)
    XCTAssertEqual(plan.estimatedBytes, available.allocatedBytes)
    XCTAssertTrue(FileManager.default.fileExists(atPath: available.path), "Review must not delete")
    let result = service.execute(plan)
    XCTAssertEqual(result.reclaimedIDs, [available.id])
    XCTAssertNotNil(result.failures[unavailable.id])
    XCTAssertFalse(FileManager.default.fileExists(atPath: available.path))
  }

  func testExpiredReviewCannotDelete() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(
      activity: IdleInteractiveActivity(), quietInterval: 0, lifetime: 1,
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([artifact])
    Thread.sleep(forTimeInterval: 1.05)
    XCTAssertFalse(service.execute(plan).failures.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.path))
  }

  // MARK: Delete without a review

  /// A second build folder in the project of `fixture()`.
  private func nodeModules(in project: URL) throws -> Artifact {
    let output = project.appendingPathComponent("node_modules")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    try Data(repeating: 5, count: 65_536).write(to: output.appendingPathComponent("package.tgz"))
    return Artifact(
      kind: .nodeModules, path: output.path, projectPath: project.path,
      allocatedBytes: 65_536, createdAt: nil, modifiedAt: nil,
      fileIdentity: try ArtifactFileIdentity.capture(at: output))
  }

  func testDeleteNowDeletesFoldersInOrderWithoutAReview() throws {
    let (home, first) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let second = try nodeModules(in: first.projectURL)
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    var asked: [String] = []
    let result = service.deleteNow([first, second], shouldDelete: { asked.append($0.id); return true })
    XCTAssertEqual(asked, [first.id, second.id])
    XCTAssertEqual(result.reclaimedIDs, [first.id, second.id])
    XCTAssertTrue(result.failures.isEmpty)
    XCTAssertGreaterThan(result.reclaimedBytes, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    XCTAssertTrue(FileManager.default.fileExists(
      atPath: first.projectURL.appendingPathComponent("package.json").path))
  }

  func testDeleteNowLeavesAFolderItIsToldToLeave() throws {
    let (home, first) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let second = try nodeModules(in: first.projectURL)
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let result = service.deleteNow([first, second], shouldDelete: { $0.id == first.id })
    XCTAssertEqual(result.reclaimedIDs, [first.id])
    XCTAssertTrue(result.failures.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.appendingPathComponent("package.tgz").path))
  }

  func testDeleteNowContinuesAfterAFolderWithTrackedFiles() throws {
    let (home, tracked) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let other = try nodeModules(in: tracked.projectURL)
    XCTAssertEqual(try HostCommand.run(["/usr/bin/git", "-C", tracked.projectPath, "init", "-q"]).0, 0)
    XCTAssertEqual(try HostCommand.run(["/usr/bin/git", "-C", tracked.projectPath, "add", ".next/output"]).0, 0)
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let result = service.deleteNow([tracked, other])
    XCTAssertEqual(result.reclaimedIDs, [other.id])
    XCTAssertTrue(result.failures[tracked.id]?.contains("Git-tracked") == true)
    XCTAssertEqual(
      try String(contentsOf: tracked.url.appendingPathComponent("output"), encoding: .utf8), "original")
    XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
  }

  func testDeleteNowTreatsAFolderThatIsAlreadyGoneAsDone() throws {
    let (home, gone) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let other = try nodeModules(in: gone.projectURL)
    try FileManager.default.removeItem(at: gone.url)
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let result = service.deleteNow([gone, other])
    XCTAssertEqual(result.reclaimedIDs, [gone.id, other.id])
    XCTAssertTrue(result.failures.isEmpty)
  }

  func testDeleteNowStopsBeforeTheNextFolderWhenCancelled() throws {
    let (home, first) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let second = try nodeModules(in: first.projectURL)
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    var deleted = 0
    let result = service.deleteNow(
      [first, second], shouldDelete: { _ in deleted += 1; return true }, cancelled: { deleted >= 1 })
    XCTAssertTrue(result.failures.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
  }

  func testDeleteNowCountsTheBytesFreedInTheFolderItWasStoppedIn() throws {
    let (home, first) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let output = try nodeModules(in: first.projectURL)
    for index in 0..<1_000 {
      try Data(repeating: 1, count: 4096).write(
        to: output.url.appendingPathComponent("file-\(index)"))
    }
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let progress = CleanupProgress()
    let result = service.deleteNow(
      [output], progress: progress, cancelled: { progress.removedBytes > 0 })
    XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    XCTAssertGreaterThan(progress.removedBytes, 0)
    XCTAssertEqual(result.reclaimedBytes, progress.removedBytes)
  }

  // MARK: Reusing an answer from Git

  private func git(_ arguments: String..., in project: URL) throws {
    let result = try HostCommand.run(["/usr/bin/git", "-C", project.path] + arguments)
    XCTAssertEqual(result.0, 0, "git \(arguments.joined(separator: " "))")
  }

  func testProofsCoverOnlyFoldersInARepositoryThatHoldNoTrackedFile() throws {
    let (home, tracked) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let untracked = try nodeModules(in: tracked.projectURL)
    try git("init", "-q", in: tracked.projectURL)
    try git("add", ".next/output", in: tracked.projectURL)
    let (otherHome, outside) = try fixture()
    defer { try? FileManager.default.removeItem(at: otherHome) }
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))

    let proofs = service.untrackedProofs(for: [tracked, untracked, outside])

    XCTAssertEqual(Set(proofs.keys), [untracked.id])
    XCTAssertTrue(service.startsWithoutGit(untracked, untracked: proofs))
    XCTAssertFalse(service.startsWithoutGit(tracked, untracked: proofs))
    XCTAssertTrue(
      service.startsWithoutGit(outside, untracked: proofs), "Outside a repository Git is never started")
  }

  func testDeleteNowDoesNotStartGitWhileTheProofHolds() throws {
    let (home, first) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let second = try nodeModules(in: first.projectURL)
    try git("init", "-q", in: first.projectURL)
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let proofs = service.untrackedProofs(for: [first])
    // Git stops with an error on this configuration, so a folder that still needs Git
    // cannot be deleted. The index file is not touched.
    try Data("not a configuration".utf8).write(
      to: first.projectURL.appendingPathComponent(".git/config"))

    let result = service.deleteNow([first, second], untracked: proofs)

    XCTAssertEqual(result.reclaimedIDs, [first.id])
    XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
    XCTAssertNotNil(result.failures[second.id], "The folder without a proof still needs Git")
    XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
  }

  func testDeleteNowAsksGitAgainWhenTheIndexChangedAfterTheProof() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    try git("init", "-q", in: artifact.projectURL)
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    let proofs = service.untrackedProofs(for: [artifact])
    XCTAssertNotNil(proofs[artifact.id])
    try git("add", ".next/output", in: artifact.projectURL)

    let result = service.deleteNow([artifact], untracked: proofs)

    XCTAssertTrue(result.failures[artifact.id]?.contains("Git-tracked") == true)
    XCTAssertEqual(
      try String(contentsOf: artifact.url.appendingPathComponent("output"), encoding: .utf8), "original")
  }

  func testTheStampOfALinkedWorktreeIsTheOneOfItsOwnIndex() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let project = artifact.projectURL
    try git("init", "-q", in: project)
    try git("add", "package.json", in: project)
    try git(
      "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "First",
      in: project)
    let worktree = home.appendingPathComponent("linked")
    try git("worktree", "add", "-q", worktree.path, in: project)

    let main = try XCTUnwrap(GitIndexStamp.current(forFolderAt: project))
    let linked = try XCTUnwrap(GitIndexStamp.current(forFolderAt: worktree.appendingPathComponent("src")))
    XCTAssertTrue(main.path.hasSuffix("/project/.git/index"), main.path)
    XCTAssertTrue(linked.path.hasSuffix("/project/.git/worktrees/linked/index"), linked.path)

    try Data("new".utf8).write(to: worktree.appendingPathComponent("new.txt"))
    try git("add", "new.txt", in: worktree)
    XCTAssertNotEqual(GitIndexStamp.current(forFolderAt: worktree), linked)
    XCTAssertEqual(GitIndexStamp.current(forFolderAt: project), main)
  }

  func testAFolderOutsideEveryRepositoryHasNoStamp() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    XCTAssertNil(GitIndexStamp.current(forFolderAt: artifact.projectURL))
  }

  // MARK: Leaving folders that are in use

  /// Sets the date of the folder and of everything in it.
  private func age(_ folder: URL, by seconds: TimeInterval) throws {
    let date = Date().addingTimeInterval(-seconds)
    let paths = [folder.path] + (FileManager.default.enumerator(atPath: folder.path)?
      .compactMap { $0 as? String }.map { folder.appendingPathComponent($0).path } ?? [])
    // Children first: a change inside a folder would give the folder a new date.
    for path in paths.reversed() {
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }
  }

  private func deepFile(in folder: URL) throws -> URL {
    let deep = folder.appendingPathComponent("a/b/c/d/e")
    try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
    let file = deep.appendingPathComponent("unit.o")
    try Data("object".utf8).write(to: file)
    return file
  }

  func testDeleteNowLeavesAFolderThatWasWrittenToMoreRecentlyThanTheMinimumAge() throws {
    let (home, inUse) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let old = try nodeModules(in: inUse.projectURL)
    let written = inUse.url.appendingPathComponent("debug/deps/unit.o")
    try FileManager.default.createDirectory(
      at: written.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("object".utf8).write(to: written)
    try age(inUse.url, by: 3 * 3_600)
    try age(old.url, by: 3 * 3_600)
    // A build created that file five minutes ago, which gave its folder that date.
    for path in [written.path, written.deletingLastPathComponent().path] {
      try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: path)
    }
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))

    let result = service.deleteNow([inUse, old], minimumAge: 30 * 60)

    XCTAssertEqual(result.reclaimedIDs, [old.id])
    XCTAssertEqual(try XCTUnwrap(result.leftInUse[inUse.id]).timeIntervalSinceNow, -300, accuracy: 5)
    XCTAssertTrue(result.failures.isEmpty)
    XCTAssertEqual(
      RecentlyWritten(writtenAt: Date(), age: 300).localizedDescription,
      "Something wrote to this folder 5 minutes ago, so it was left alone")
    XCTAssertTrue(FileManager.default.fileExists(atPath: written.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
  }

  func testDeleteNowDeletesAFolderWrittenToRecentlyWhenNoMinimumAgeIsGiven() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))
    XCTAssertEqual(service.deleteNow([artifact]).reclaimedIDs, [artifact.id])
  }

  func testDeleteNowDeletesAnOldFolderWhenAMinimumAgeIsGiven() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    _ = try deepFile(in: artifact.url)
    try age(artifact.url, by: 3 * 3_600)
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))

    XCTAssertEqual(service.deleteNow([artifact], minimumAge: 30 * 60).reclaimedIDs, [artifact.id])
  }

  // MARK: Folders that changed since the scan

  func testDeleteNowDeletesAFolderThatWasBuiltAgainSinceTheScan() throws {
    let (home, scanned) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    // Something deleted the folder after the scan, and a build created it again.
    let rebuilt = scanned.projectURL.appendingPathComponent("rebuilt")
    try FileManager.default.createDirectory(at: rebuilt, withIntermediateDirectories: true)
    try Data("new output".utf8).write(to: rebuilt.appendingPathComponent("output"))
    try FileManager.default.removeItem(at: scanned.url)
    try FileManager.default.moveItem(at: rebuilt, to: scanned.url)
    XCTAssertNotEqual(try ArtifactFileIdentity.capture(at: scanned.url), scanned.fileIdentity)
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))

    let result = service.deleteNow([scanned])

    XCTAssertEqual(result.reclaimedIDs, [scanned.id])
    XCTAssertTrue(result.failures.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: scanned.path))
  }

  func testDeleteNowGoesOnWhileABuildWritesToTheFolder() throws {
    let (home, artifact) = try fixture()
    defer { try? FileManager.default.removeItem(at: home) }
    var existing: [URL] = []
    for crate in 0..<30 {
      let folder = artifact.url.appendingPathComponent("debug/incremental/crate-\(crate)")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      for unit in 0..<50 {
        let file = folder.appendingPathComponent("unit-\(unit).o")
        try Data(repeating: 1, count: 4096).write(to: file)
        existing.append(file)
      }
    }
    let stop = DispatchSemaphore(value: 0)
    let stopped = DispatchSemaphore(value: 0)
    let build = Thread {
      var round = 0
      while stop.wait(timeout: .now()) == .timedOut {
        round += 1
        let folder = artifact.url.appendingPathComponent("debug/incremental/crate-\(round % 30)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data(repeating: 2, count: 4096).write(to: folder.appendingPathComponent("new-\(round).o"))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("unit-\(round % 50).o"))
      }
      stopped.signal()
    }
    build.start()
    defer {
      stop.signal()
      stopped.wait()
    }
    let service = InteractiveCleanup(
      coordinationDirectory: home.appendingPathComponent("coordination"))

    let result = service.deleteNow([artifact])

    XCTAssertEqual(result.reclaimedIDs, [artifact.id])
    XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
    XCTAssertGreaterThanOrEqual(result.reclaimedBytes, Int64(30 * 50 * 4096) * 9 / 10)
    XCTAssertEqual(existing.filter { FileManager.default.fileExists(atPath: $0.path) }, [])
  }

  func testAgeText() {
    XCTAssertEqual(RecentWrites.ageText(40), "40 seconds")
    XCTAssertEqual(RecentWrites.ageText(300), "5 minutes")
    XCTAssertEqual(RecentWrites.ageText(2 * 3_600), "2 hours")
    XCTAssertEqual(RecentWrites.ageText(9 * 86_400), "9 days")
    XCTAssertEqual(RecentWrites.ageText(3_600), "60 minutes")
  }
}
