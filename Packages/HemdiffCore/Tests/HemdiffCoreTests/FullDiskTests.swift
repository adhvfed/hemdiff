#if os(macOS)
  import Foundation
  import XCTest

  @testable import HemdiffCore

  /// A cleanup is the way out of a full disk, so it must work on one.
  final class FullDiskTests: XCTestCase {
    func testDeleteNowFreesSpaceOnADiskWithNoSpaceLeft() throws {
      let disk = try ScratchDisk()
      defer { disk.eject() }

      let project = disk.root.appendingPathComponent("project")
      let output = project.appendingPathComponent("node_modules")
      for package in 0..<10 {
        let folder = output.appendingPathComponent("package-\(package)/lib")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in 0..<20 {
          try Data(repeating: 7, count: 8_192).write(to: folder.appendingPathComponent("\(file).js"))
        }
      }
      try Data("{}".utf8).write(to: project.appendingPathComponent("package.json"))
      let artifact = Artifact(
        kind: .nodeModules, path: output.path, projectPath: project.path,
        allocatedBytes: 1_638_400, createdAt: nil, modifiedAt: nil,
        fileIdentity: try ArtifactFileIdentity.capture(at: output))

      try disk.fill()
      let freeBefore = try disk.freeBytes()

      // The lock folder does not exist yet, and a full disk cannot create it.
      let coordination = disk.root.appendingPathComponent("coordination")
      let service = InteractiveCleanup(coordinationDirectory: coordination)
      let result = service.deleteNow([artifact])

      XCTAssertEqual(result.failures, [:])
      XCTAssertEqual(result.reclaimedIDs, [artifact.id])
      XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
      XCTAssertGreaterThan(try disk.freeBytes(), freeBefore)
    }
  }

  /// A small APFS disk image, attached at a folder of its own.
  private struct ScratchDisk {
    let root: URL
    private let image: URL

    init() throws {
      let base = PathSafety.physicalSystemPath(
        FileManager.default.temporaryDirectory.appendingPathComponent("hemdiff-disk-\(UUID().uuidString)"))
      try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
      image = base.appendingPathComponent("disk.dmg")
      root = base.appendingPathComponent("mount")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      guard Self.hdiutil(["create", "-size", "48m", "-fs", "APFS", "-volname", "HemdiffTest", image.path]),
        Self.hdiutil(["attach", "-nobrowse", "-mountpoint", root.path, image.path])
      else { throw XCTSkip("A disk image could not be created or attached") }
    }

    func eject() {
      _ = Self.hdiutil(["detach", "-force", root.path])
      try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func freeBytes() throws -> Int64 {
      let values = try FileManager.default.attributesOfFileSystem(forPath: root.path)
      return (values[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    /// Writes files until neither a file nor a folder can be created.
    func fill() throws {
      let filler = root.appendingPathComponent("filler")
      try FileManager.default.createDirectory(at: filler, withIntermediateDirectories: true)
      var index = 0
      for size in [1 << 20, 1 << 16, 1 << 12, 1] {
        let chunk = Data(repeating: 1, count: size)
        while index < 100_000,
          FileManager.default.createFile(atPath: filler.appendingPathComponent("\(index)").path, contents: chunk)
        {
          index += 1
        }
      }
      // APFS hands small amounts of space back after a failed write. Take those too.
      for _ in 0..<50 {
        var created = false
        while mkdir(filler.appendingPathComponent("d\(index)").path, 0o700) == 0 {
          index += 1
          created = true
        }
        if !created { break }
        usleep(20_000)
      }
      let probe = root.appendingPathComponent("probe")
      guard mkdir(probe.path, 0o700) != 0, errno == ENOSPC else {
        throw XCTSkip("The disk image could not be filled completely")
      }
    }

    private static func hdiutil(_ arguments: [String]) -> Bool {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
      process.arguments = arguments
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      guard (try? process.run()) != nil else { return false }
      process.waitUntilExit()
      return process.terminationStatus == 0
    }
  }
#endif
