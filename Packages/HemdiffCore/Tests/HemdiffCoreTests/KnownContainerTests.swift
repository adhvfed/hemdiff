import Foundation
import XCTest

@testable import HemdiffCore

private struct IdleActivity: ArtifactActivityChecking {
  func assess(project: URL, artifact: URL) throws -> ActivityAssessment {
    .init(state: .noDetectedActivity, detail: "Fixture")
  }
}

final class KnownContainerTests: XCTestCase {
  private var home: URL!

  override func setUpWithError() throws {
    home = PathSafety.physicalSystemPath(
      FileManager.default.temporaryDirectory.appendingPathComponent(
        "hemdiff-home-\(UUID().uuidString)"))
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: home)
  }

  /// Creates a folder at `relativePath` under the fake home folder and describes
  /// it as an artifact of `kind` whose project path is its parent folder.
  private func artifact(
    _ kind: ArtifactKind, at relativePath: String, projectPath: String? = nil
  ) throws -> Artifact {
    try artifact(kind, at: home.appendingPathComponent(relativePath, isDirectory: true), projectPath: projectPath)
  }

  private func artifact(_ kind: ArtifactKind, at url: URL, projectPath: String? = nil) throws -> Artifact {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try Data("cached".utf8).write(to: url.appendingPathComponent("payload"))
    return Artifact(
      kind: kind, path: url.standardizedFileURL.path,
      projectPath: projectPath ?? url.deletingLastPathComponent().standardizedFileURL.path,
      allocatedBytes: 0, createdAt: nil, modifiedAt: nil,
      fileIdentity: try ArtifactFileIdentity.capture(at: url))
  }

  private func assertRefused(
    _ artifact: Artifact, _ expected: ReclaimValidationError,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertThrowsError(
      try ArtifactReclaimer(homeDirectory: home).validate(artifact), file: file, line: line
    ) {
      XCTAssertEqual($0 as? ReclaimValidationError, expected, file: file, line: line)
    }
  }

  func testEveryContainerKindIsAKnownContainerKind() {
    for container in ArtifactContainers.all(in: home) {
      XCTAssertTrue(container.kind.isKnownContainerArtifact, "\(container.label)")
      XCTAssertTrue(container.kind.markerNames.isEmpty, "\(container.label)")
      XCTAssertTrue(PathSafety.contains(container.url, in: home), "\(container.label)")
    }
    XCTAssertFalse(
      ArtifactContainers.all(in: home).contains { $0.url.path.hasSuffix("/go/pkg/mod") })
  }

  func testAllowedChildOfEveryContainerValidates() throws {
    for container in ArtifactContainers.all(in: home) {
      let name: String
      switch container.children {
      case .each, .eachFromOtherVendors: name = "Example-abc"
      case let .named(names): name = try XCTUnwrap(names.first)
      }
      let child = try artifact(container.kind, at: container.url.appendingPathComponent(name))
      XCTAssertEqual(ArtifactContainers.container(for: child, in: home), container)
      XCTAssertNoThrow(
        try ArtifactReclaimer(homeDirectory: home).validate(child), "\(container.label): \(child.path)")
      XCTAssertEqual(child.projectName, name)
    }
  }

  func testRefusesChildOfAFolderThatIsNotAContainer() throws {
    assertRefused(try artifact(.appCache, at: "Library/CachesCopy/Example"), .unexpectedPath)
    assertRefused(try artifact(.appCache, at: "Library/Caches/Example/Nested"), .unexpectedPath)
    assertRefused(try artifact(.packageCache, at: "Projects/.cargo/registry/cache"), .unexpectedPath)
  }

  func testRefusesNameThatTheContainerDoesNotList() throws {
    assertRefused(try artifact(.packageCache, at: ".cargo/registry/index"), .unexpectedPath)
    assertRefused(try artifact(.packageCache, at: ".gradle/wrapper"), .unexpectedPath)
    assertRefused(try artifact(.packageCache, at: ".npm/_prebuilds"), .unexpectedPath)
  }

  func testRefusesDotNameInContainerThatAllowsEachChild() throws {
    assertRefused(try artifact(.appCache, at: "Library/Caches/.hidden"), .unexpectedPath)
    assertRefused(try artifact(.appCache, at: ".cache/.git"), .unexpectedPath)
  }

  func testRefusesTheCacheOfAnAppleApp() throws {
    assertRefused(try artifact(.appCache, at: "Library/Caches/com.apple.Music"), .unexpectedPath)
  }

  func testRefusesKindThatDoesNotMatchTheContainer() throws {
    assertRefused(try artifact(.packageCache, at: "Library/Caches/Example"), .unexpectedPath)
    assertRefused(try artifact(.xcodeDerivedData, at: ".cargo/registry/cache"), .unexpectedPath)
    assertRefused(try artifact(.appCache, at: "Library/Developer/Xcode/DerivedData/App-abc"), .unexpectedPath)
  }

  func testRefusesProjectPathThatIsNotTheContainer() throws {
    let child = try artifact(.appCache, at: "Library/Caches/Example", projectPath: home.path)
    assertRefused(child, .unexpectedPath)
  }

  func testRefusesTheContainerFolderItself() throws {
    for relative in ["Library/Caches", ".cache", ".cargo/registry", ".gradle", ".npm"] {
      let container = try artifact(.appCache, at: relative)
      for kind in [ArtifactKind.appCache, .packageCache] {
        let asKind = Artifact(
          kind: kind, path: container.path, projectPath: container.path, allocatedBytes: 0,
          createdAt: nil, modifiedAt: nil, fileIdentity: container.fileIdentity)
        assertRefused(asKind, .unexpectedPath)
        let withParent = Artifact(
          kind: kind, path: container.path, projectPath: container.projectPath, allocatedBytes: 0,
          createdAt: nil, modifiedAt: nil, fileIdentity: container.fileIdentity)
        assertRefused(withParent, .unexpectedPath)
      }
    }
  }

  func testRefusesSymlinkedContainer() throws {
    let real = home.appendingPathComponent("elsewhere")
    try FileManager.default.createDirectory(
      at: real.appendingPathComponent("Example"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: home.appendingPathComponent(".cache"), withDestinationURL: real)
    let child = home.appendingPathComponent(".cache/Example")
    let artifact = Artifact(
      kind: .appCache, path: child.path,
      projectPath: home.appendingPathComponent(".cache").path, allocatedBytes: 0,
      createdAt: nil, modifiedAt: nil, fileIdentity: try ArtifactFileIdentity.capture(at: child))
    assertRefused(artifact, .symbolicLink)
  }

  func testRefusesSymlinkedChild() throws {
    let real = home.appendingPathComponent("elsewhere")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    let container = home.appendingPathComponent("Library/Caches")
    try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    let link = container.appendingPathComponent("Example")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    let artifact = Artifact(
      kind: .appCache, path: link.path, projectPath: container.path, allocatedBytes: 0,
      createdAt: nil, modifiedAt: nil, fileIdentity: try ArtifactFileIdentity.capture(at: link))
    assertRefused(artifact, .symbolicLink)
  }

  func testAcceptsCacheCreatedAgainSinceScan() throws {
    let child = try artifact(.packageCache, at: ".cargo/registry/cache")
    // The new folder exists before the old one goes, so the two cannot have the same file
    // number. Linux gives the number of a removed folder to the next one created.
    let replacement = child.url.deletingLastPathComponent().appendingPathComponent("replacement")
    try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
    try FileManager.default.removeItem(at: child.url)
    try FileManager.default.moveItem(at: replacement, to: child.url)
    XCTAssertNoThrow(try ArtifactReclaimer(homeDirectory: home).validate(child))
  }

  func testAppCleanupDeletesOneCacheAndKeepsItsSiblings() throws {
    let cache = try artifact(.packageCache, at: ".cargo/registry/cache")
    let index = home.appendingPathComponent(".cargo/registry/index")
    try FileManager.default.createDirectory(at: index, withIntermediateDirectories: true)
    let source = try artifact(.packageCache, at: ".cargo/registry/src")
    let service = InteractiveCleanup(
      validator: ArtifactReclaimer(homeDirectory: home), activity: IdleActivity(),
      quietInterval: 0, coordinationDirectory: home.appendingPathComponent("coordination"))
    let plan = try service.prepare([cache], allowingActiveOutput: true)
    let result = service.execute(plan)
    XCTAssertEqual(result.reclaimedIDs, [cache.id], "\(result.failures)")
    XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: index.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
  }

  func testHeadlessSnapshotRefusesContainerKindsWithoutTheAppValidator() throws {
    let cache = try artifact(.appCache, at: "Library/Caches/Example")
    XCTAssertThrowsError(
      try ArtifactFilesystem.snapshot(cache, quietInterval: 0, now: Date(), cancelled: { false }))
  }
}
