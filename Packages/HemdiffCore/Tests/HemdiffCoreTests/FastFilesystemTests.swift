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

  func testRemoveTreeEnforcesSafetyAndDeletesInParallel() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }

    let outside = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: outside) }
    let preserved = outside.appendingPathComponent("keep.txt")
    try Data("safe".utf8).write(to: preserved)

    // 1. A root that is itself a repository must be refused BEFORE any file is unlinked.
    let vcsTree = root.appendingPathComponent("with-git", isDirectory: true)
    let rootGit = vcsTree.appendingPathComponent(".git", isDirectory: true)
    let siblingFile = vcsTree.appendingPathComponent("a/file.txt")
    try FileManager.default.createDirectory(at: rootGit, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: siblingFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("hello".utf8).write(to: siblingFile)
    // Files next to `.git` are listed before and after it, whatever order the folder gives.
    let filesBesideGit = ["!first", "0", "Makefile", "README", "zz-last"].map { vcsTree.appendingPathComponent($0) }
    for file in filesBesideGit { try Data("source".utf8).write(to: file) }

    let vcsFD = hmd_open_directory(vcsTree.path)
    XCTAssertGreaterThanOrEqual(vcsFD, 0)
    var vcsStat = hmd_stat()
    XCTAssertEqual(hmd_stat_fd(vcsFD, &vcsStat), 0)
    _ = hmd_close(vcsFD)

    XCTAssertThrowsError(
      try FastFilesystem.removeTree(
        parentPath: root.path,
        name: vcsTree.lastPathComponent,
        expectedDevice: vcsStat.device,
        expectedMountID: vcsStat.mount_id,
        expectedInode: vcsStat.inode,
        maxThreads: 4
      )
    ) { error in
      XCTAssertEqual(error as? FastFilesystem.RemovalFailureReason, .nestedVCS)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: siblingFile.path))
    for file in filesBesideGit {
      XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), file.lastPathComponent)
    }

    // 2. Replaced root (wrong inode) must be refused.
    XCTAssertThrowsError(
      try FastFilesystem.removeTree(
        parentPath: root.path,
        name: vcsTree.lastPathComponent,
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

    let removedBytes = try FastFilesystem.removeTree(
      parentPath: root.path,
      name: cleanTree.lastPathComponent,
      expectedDevice: cleanStat.device,
      expectedMountID: cleanStat.mount_id,
      expectedInode: cleanStat.inode,
      maxThreads: 4
    )
    XCTAssertGreaterThan(removedBytes.removedBytes, 0)
    XCTAssertEqual(removedBytes.keptRepositories, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: cleanTree.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: preserved.path))
  }

  func testRemoveTreeKeepsRepositoriesInsideBuildOutput() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("target", isDirectory: true)
    func write(_ relative: String) throws -> URL {
      let url = target.appendingPathComponent(relative)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(repeating: 7, count: 4_096).write(to: url)
      return url
    }
    // Build output next to the repositories, at the top and deeper down.
    let object = try write("release/deps/lib.rlib")
    let nestedObject = try write("checkouts/cache/index.bin")
    // A Git worktree has a `.git` file. Its own files sort before and after `.git`.
    let worktreeSource = try write("wt-selectors/Cargo.toml")
    let worktreeLateFile = try write("wt-selectors/src/main.rs")
    let worktreeGitFile = try write("wt-selectors/.git")
    // A clone has a `.git` folder, here two levels down.
    let cloneSource = try write("checkouts/wpt-full/README.md")
    let cloneHead = try write("checkouts/wpt-full/.git/HEAD")

    let fd = hmd_open_directory(target.path)
    XCTAssertGreaterThanOrEqual(fd, 0)
    var info = hmd_stat()
    XCTAssertEqual(hmd_stat_fd(fd, &info), 0)
    _ = hmd_close(fd)

    let removal = try FastFilesystem.removeTree(
      parentPath: root.path, name: "target", expectedDevice: info.device,
      expectedMountID: info.mount_id, expectedInode: info.inode, maxThreads: 4)

    XCTAssertEqual(removal.keptRepositories, 2)
    XCTAssertGreaterThan(removal.removedBytes, 0)
    for removed in [object, nestedObject] {
      XCTAssertFalse(FileManager.default.fileExists(atPath: removed.path), removed.path)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("release").path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("checkouts/cache").path))
    for kept in [worktreeSource, worktreeLateFile, worktreeGitFile, cloneSource, cloneHead] {
      XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), kept.path)
    }
  }

  private func identity(of directory: URL) -> hmd_stat {
    let fd = hmd_open_directory(directory.path)
    XCTAssertGreaterThanOrEqual(fd, 0)
    var info = hmd_stat()
    XCTAssertEqual(hmd_stat_fd(fd, &info), 0)
    _ = hmd_close(fd)
    return info
  }

  func testRemoveTreeDeletesFoldersTheOwnerCannotWriteTo() throws {
    let root = try makeTempDir()
    defer {
      // Restore access so a failing test still cleans up after itself.
      if let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
        for case let url as URL in walker {
          try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
      }
      try? FileManager.default.removeItem(at: root)
    }
    // The Go module cache stores every package as a read-only tree.
    let target = root.appendingPathComponent("build", isDirectory: true)
    let package = target.appendingPathComponent("pkg/mod/example@v1/internal", isDirectory: true)
    try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 4096).write(to: package.appendingPathComponent("lib.go"))
    try Data(repeating: 2, count: 4096).write(to: target.appendingPathComponent("pkg/mod/go.sum"))
    for path in ["pkg/mod/example@v1/internal/lib.go", "pkg/mod/example@v1/internal",
                 "pkg/mod/example@v1", "pkg/mod", "pkg"] {
      let url = target.appendingPathComponent(path)
      let isFile = path.hasSuffix(".go")
      try FileManager.default.setAttributes(
        [.posixPermissions: isFile ? 0o444 : 0o555], ofItemAtPath: url.path)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: target.path)

    let info = identity(of: target)
    let removal = try FastFilesystem.removeTree(
      parentPath: root.path, name: "build", expectedDevice: info.device,
      expectedMountID: info.mount_id, expectedInode: info.inode, maxThreads: 4)

    XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    XCTAssertGreaterThan(removal.removedBytes, 0)
  }

  func testRemoveTreeReportsBytesWhileItRuns() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("target", isDirectory: true)
    for folder in 0..<6 {
      let directory = target.appendingPathComponent("deps-\(folder)", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      for file in 0..<20 {
        try Data(repeating: 7, count: 16_384).write(to: directory.appendingPathComponent("\(file).o"))
      }
    }
    try Data(repeating: 9, count: 8192).write(to: target.appendingPathComponent("top.bin"))

    let info = identity(of: target)
    let progress = FastFilesystem.RemovalProgress()
    XCTAssertEqual(progress.removedBytes, 0)
    let removal = try FastFilesystem.removeTree(
      parentPath: root.path, name: "target", expectedDevice: info.device,
      expectedMountID: info.mount_id, expectedInode: info.inode, maxThreads: 4,
      progress: progress)

    XCTAssertGreaterThanOrEqual(removal.removedBytes, Int64(6 * 20 * 16_384 + 8192))
    XCTAssertEqual(progress.removedBytes, removal.removedBytes)
  }

  #if canImport(Darwin)
  func testRemoveTreeLeavesALockedFileAndDeletesTheRest() throws {
    let root = try makeTempDir()
    let target = root.appendingPathComponent("target", isDirectory: true)
    let locked = target.appendingPathComponent("debug/locked.bin")
    defer {
      _ = chflags(locked.path, 0)
      try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(
      at: target.appendingPathComponent("debug/deps"), withIntermediateDirectories: true)
    try Data(repeating: 3, count: 1024).write(to: locked)
    for name in ["debug/a.o", "debug/deps/b.o", "c.o"] {
      try Data(repeating: 1, count: 4096).write(to: target.appendingPathComponent(name))
    }
    // The user-immutable flag is what Finder's "Locked" checkbox sets.
    XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0)

    let info = identity(of: target)
    let removal = try FastFilesystem.removeTree(
      parentPath: root.path, name: "target", expectedDevice: info.device,
      expectedMountID: info.mount_id, expectedInode: info.inode, maxThreads: 2)

    XCTAssertEqual(removal.leftLocked, 1)
    XCTAssertGreaterThanOrEqual(removal.removedBytes, 3 * 4096)
    XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: target.path).sorted(), ["debug", "debug/locked.bin"])
  }
  #endif

  func testRemoveTreeGoesOnWhileABuildWritesToTheFolder() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("target", isDirectory: true)
    var existing: [URL] = []
    for crate in 0..<40 {
      let folder = target.appendingPathComponent("debug/incremental/crate-\(crate)/session")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      for unit in 0..<60 {
        let file = folder.appendingPathComponent("unit-\(unit).o")
        try Data(repeating: 1, count: 4096).write(to: file)
        existing.append(file)
      }
    }

    // The build: it creates, replaces and deletes files all over the tree until told to stop.
    let stop = DispatchSemaphore(value: 0)
    let stopped = DispatchSemaphore(value: 0)
    let build = Thread {
      var round = 0
      while stop.wait(timeout: .now()) == .timedOut {
        round += 1
        let folder = target.appendingPathComponent("debug/incremental/crate-\(round % 40)/session")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("new-\(round).o")
        try? Data(repeating: 2, count: 4096).write(to: file)
        if round % 3 == 0 { try? FileManager.default.removeItem(at: file) }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("unit-\(round % 60).o"))
      }
      stopped.signal()
    }
    build.start()
    defer {
      stop.signal()
      stopped.wait()
    }

    let info = identity(of: target)
    let removal = try FastFilesystem.removeTree(
      parentPath: root.path, name: "target", expectedDevice: info.device,
      expectedMountID: info.mount_id, expectedInode: info.inode, maxThreads: 8)

    XCTAssertGreaterThanOrEqual(removal.removedBytes, Int64(40 * 60 * 4096) * 9 / 10)
    XCTAssertEqual(existing.filter { FileManager.default.fileExists(atPath: $0.path) }, [])
  }

  func testRemoveTreeDeletesATreeWithEverythingUnderOneFolder() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("target", isDirectory: true)
    for crate in 0..<30 {
      let folder = target.appendingPathComponent("debug/deep/er/crate-\(crate)/a/b")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      for unit in 0..<20 {
        try Data(repeating: 1, count: 4096).write(to: folder.appendingPathComponent("unit-\(unit).o"))
      }
    }

    let info = identity(of: target)
    let removal = try FastFilesystem.removeTree(
      parentPath: root.path, name: "target", expectedDevice: info.device,
      expectedMountID: info.mount_id, expectedInode: info.inode, maxThreads: 8)

    XCTAssertEqual(removal.leftChanged, 0)
    XCTAssertGreaterThanOrEqual(removal.removedBytes, Int64(30 * 20 * 4096))
    XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
  }

  func testMeasureReportsTheNewestWriteInsideTheTree() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hemdiff-newest-\(UUID().uuidString)")
    let nested = root.appendingPathComponent("debug/deps")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let old = Date(timeIntervalSince1970: 1_600_000_000)
    let recent = Date(timeIntervalSince1970: 1_700_000_000)
    let file = nested.appendingPathComponent("lib.rlib")
    try Data(repeating: 1, count: 16).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: recent], ofItemAtPath: file.path)
    for folder in [nested, nested.deletingLastPathComponent(), root] {
      try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: folder.path)
    }

    for threads in [1, 4] {
      let measured = try FastFilesystem.measureDirectory(atPath: root.path, maxThreads: threads)
      XCTAssertEqual(measured.newestModification, recent, "threads: \(threads)")
    }
    let empty = root.appendingPathComponent("empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    XCTAssertNil(try FastFilesystem.measureDirectory(atPath: empty.path).newestModification)
  }

  #if os(macOS)
    /// The priority classes of the threads, other than the caller, that ran a callback.
    private final class WorkerClasses: @unchecked Sendable {
      private let lock = NSLock()
      private var measure: [qos_class_t] = []
      private var delete: [qos_class_t] = []
      func record(deleting: Bool) {
        let current = qos_class_self()
        lock.withLock {
          if deleting { delete.append(current) } else { measure.append(current) }
        }
      }
      var all: (measure: [qos_class_t], delete: [qos_class_t]) { lock.withLock { (measure, delete) } }
    }

    func testWorkerThreadsRunAtThePriorityOfTheirCaller() throws {
      let root = try makeTempDir()
      defer { try? FileManager.default.removeItem(at: root) }
      let tree = root.appendingPathComponent("tree")
      for outer in 0..<32 {
        for inner in 0..<8 {
          let folder = tree.appendingPathComponent("\(outer)/\(inner)")
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          try Data("x".utf8).write(to: folder.appendingPathComponent("file"))
        }
      }
      let node = try DirectoryDescriptor(path: tree.path).stat()
      let classes = WorkerClasses()
      let done = DispatchSemaphore(value: 0)
      let thread = Thread {
        let caller = pthread_self()
        func callback(deleting: Bool) -> Bool {
          if pthread_equal(pthread_self(), caller) == 0 { classes.record(deleting: deleting) }
          return false
        }
        _ = try? FastFilesystem.measureDirectory(
          atPath: tree.path, maxThreads: 8, cancelled: { callback(deleting: false) })
        _ = try? FastFilesystem.removeTree(
          parentPath: root.path, name: "tree", expectedDevice: node.device,
          expectedMountID: node.mountID, expectedInode: node.inode, maxThreads: 8,
          cancelled: { callback(deleting: true) })
        done.signal()
      }
      thread.qualityOfService = .utility
      thread.start()
      XCTAssertEqual(done.wait(timeout: .now() + 60), .success)

      let (measure, delete) = classes.all
      XCTAssertFalse(measure.isEmpty, "No measure worker ran a callback")
      XCTAssertFalse(delete.isEmpty, "No delete worker ran a callback")
      for qos in measure + delete {
        XCTAssertLessThanOrEqual(qos.rawValue, QOS_CLASS_UTILITY.rawValue, "A worker ran at \(qos.rawValue)")
        XCTAssertNotEqual(qos, QOS_CLASS_UNSPECIFIED)
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: tree.path))
    }
  #endif
}
