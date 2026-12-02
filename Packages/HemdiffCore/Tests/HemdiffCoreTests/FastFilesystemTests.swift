import Foundation
import HemdiffPOSIX
import XCTest

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

@testable import HemdiffCore

final class FastFilesystemTests: XCTestCase {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("hemdiff-fastfs-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return PathSafety.physicalSystemPath(dir)
  }

  func testMeasureDirectoryDeduplicatesHardlinksAndSkipsSymlinks() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }

    let outside = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: outside) }
    let outsideFile = outside.appendingPathComponent("big.bin")
    try Data(repeating: 0xAB, count: 65_536).write(to: outsideFile)

    let subA = root.appendingPathComponent("a", isDirectory: true)
    let subB = root.appendingPathComponent("b", isDirectory: true)
    try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)

    let file1 = subA.appendingPathComponent("one.bin")
    let data = Data(repeating: 0x42, count: 16_384)
    try data.write(to: file1)
    let hardlink = subB.appendingPathComponent("hardlink.bin")
    try FileManager.default.linkItem(at: file1, to: hardlink)
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("link_out"),
      withDestinationURL: outside
    )

    let single = try FastFilesystem.measureDirectory(atPath: root.path, maxThreads: 1)
    let parallel = try FastFilesystem.measureDirectory(atPath: root.path, maxThreads: 4)
    XCTAssertEqual(single, parallel)
    XCTAssertEqual(single.files, 2)
    XCTAssertEqual(single.directories, 3)  // root + a + b
    XCTAssertEqual(single.errors, 0)
    // Hardlink must only be counted once, and symlink target outside must not be measured.
    XCTAssertGreaterThanOrEqual(single.bytes, 16_384)
    XCTAssertLessThan(single.bytes, 65_536)

    XCTAssertThrowsError(
      try FastFilesystem.measureDirectory(atPath: root.path, maxThreads: 2, cancelled: { true })
    ) { error in
      XCTAssertTrue(error is CancellationError)
    }
  }

  func testListDirectoryMatchesLstatMetadata() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }

    let fileURL = root.appendingPathComponent("sample.bin")
    try Data(repeating: 0x7F, count: 8_192).write(to: fileURL)
    let dirURL = root.appendingPathComponent("subdir", isDirectory: true)
    try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
    let linkURL = root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileURL)

    let listing = try FastFilesystem.listDirectory(atPath: root.path)
    XCTAssertEqual(listing.errors, 0)
    let byName = Dictionary(uniqueKeysWithValues: listing.entries.map { ($0.name, $0) })

    let fileEntry = try XCTUnwrap(byName["sample.bin"])
    XCTAssertEqual(fileEntry.kind, .regularFile)
    XCTAssertEqual(fileEntry.size, 8_192)

    var info = stat()
    XCTAssertEqual(lstat(fileURL.path, &info), 0)
    XCTAssertEqual(fileEntry.device, Int64(info.st_dev))
    XCTAssertEqual(fileEntry.inode, UInt64(info.st_ino))
    XCTAssertEqual(fileEntry.allocatedBytes, Int64(info.st_blocks) * 512)
    XCTAssertEqual(fileEntry.links, UInt32(info.st_nlink))
    #if os(macOS)
      XCTAssertEqual(fileEntry.modifiedSeconds, Int64(info.st_mtimespec.tv_sec))
      XCTAssertEqual(fileEntry.modifiedNanos, Int64(info.st_mtimespec.tv_nsec))
      XCTAssertEqual(fileEntry.changedSeconds, Int64(info.st_ctimespec.tv_sec))
      XCTAssertEqual(fileEntry.changedNanos, Int64(info.st_ctimespec.tv_nsec))
    #endif

    XCTAssertEqual(byName["subdir"]?.kind, .directory)
    XCTAssertEqual(byName["alias"]?.kind, .symbolicLink)
  }

  func testVerifyAndRemoveTreeEnforcesSafetyAndDeletesInParallel() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }

    let outside = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: outside) }
    let preserved = outside.appendingPathComponent("keep.txt")
    try Data("safe".utf8).write(to: preserved)

    // 1. Nested .git must be refused BEFORE any file is unlinked.
    let vcsTree = root.appendingPathComponent("with-git", isDirectory: true)
    let nestedGit = vcsTree.appendingPathComponent("sub/.git", isDirectory: true)
    let siblingFile = vcsTree.appendingPathComponent("a/file.txt")
    try FileManager.default.createDirectory(at: nestedGit, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: siblingFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("hello".utf8).write(to: siblingFile)

    let vcsFD = hmd_open_directory(vcsTree.path)
    XCTAssertGreaterThanOrEqual(vcsFD, 0)
    var vcsStat = hmd_stat()
    XCTAssertEqual(hmd_stat_fd(vcsFD, &vcsStat), 0)
    _ = hmd_close(vcsFD)

    XCTAssertThrowsError(
      try FastFilesystem.verifyRemovableTree(
        atPath: vcsTree.path,
        expectedDevice: vcsStat.device,
        expectedMountID: vcsStat.mount_id,
        expectedInode: vcsStat.inode,
        maxThreads: 4
      )
    ) { error in
      XCTAssertEqual(error as? FastFilesystem.RemovalFailureReason, .nestedVCS)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: siblingFile.path))

    // 2. Replaced root (wrong inode) must be refused.
    XCTAssertThrowsError(
      try FastFilesystem.verifyRemovableTree(
        atPath: vcsTree.path,
        expectedDevice: vcsStat.device,
        expectedMountID: vcsStat.mount_id,
        expectedInode: vcsStat.inode &+ 1,
        maxThreads: 4
      )
    ) { error in
      XCTAssertEqual(error as? FastFilesystem.RemovalFailureReason, .replaced)
    }

    // 3. Clean tree with multiple subdirs + symlink to outside removes tree in parallel
    //    without following the symlink.
    let cleanTree = root.appendingPathComponent("clean-me", isDirectory: true)
    for i in 0..<8 {
      let sub = cleanTree.appendingPathComponent("dir-\(i)", isDirectory: true)
      try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
      for j in 0..<25 {
        try Data(repeating: UInt8(i), count: 4_096).write(
          to: sub.appendingPathComponent("f-\(j).o")
        )
      }
    }
    try FileManager.default.createSymbolicLink(
      at: cleanTree.appendingPathComponent("dir-0/link-out"),
      withDestinationURL: outside
    )

    let cleanFD = hmd_open_directory(cleanTree.path)
    XCTAssertGreaterThanOrEqual(cleanFD, 0)
    var cleanStat = hmd_stat()
    XCTAssertEqual(hmd_stat_fd(cleanFD, &cleanStat), 0)
    _ = hmd_close(cleanFD)

    try FastFilesystem.verifyRemovableTree(
      atPath: cleanTree.path,
      expectedDevice: cleanStat.device,
      expectedMountID: cleanStat.mount_id,
      expectedInode: cleanStat.inode,
      maxThreads: 4
    )
    let removedBytes = try FastFilesystem.removeTree(
      parentPath: root.path,
      name: cleanTree.lastPathComponent,
      expectedDevice: cleanStat.device,
      expectedMountID: cleanStat.mount_id,
      expectedInode: cleanStat.inode,
      maxThreads: 4
    )
    XCTAssertGreaterThan(removedBytes, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: cleanTree.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: preserved.path))
  }
}
