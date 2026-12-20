import Crypto
import Foundation
import HemdiffPOSIX

struct NodeStamp: Codable, Equatable, Sendable {
  let device: UInt64, mountID: UInt64, inode: UInt64, size: UInt64, blocks: UInt64
  let mtimeSeconds: Int64, mtimeNanoseconds: Int64, ctimeSeconds: Int64, ctimeNanoseconds: Int64
  let mode: UInt32, uid: UInt32, links: UInt32
  init(_ s: hmd_stat) {
    device = s.device
    mountID = s.mount_id
    inode = s.inode
    size = s.size
    blocks = s.blocks
    mode = s.mode
    uid = s.uid
    links = s.links
    mtimeSeconds = s.mtime_sec
    mtimeNanoseconds = s.mtime_nsec
    ctimeSeconds = s.ctime_sec
    ctimeNanoseconds = s.ctime_nsec
  }
  var directory: Bool { mode & 0o170000 == 0o040000 }
  var symbolicLink: Bool { mode & 0o170000 == 0o120000 }
  var regular: Bool { mode & 0o170000 == 0o100000 }
  var modified: Date {
    Date(
      timeIntervalSince1970: max(
        Double(mtimeSeconds) + Double(mtimeNanoseconds) / 1_000_000_000,
        Double(ctimeSeconds) + Double(ctimeNanoseconds) / 1_000_000_000))
  }
  /// Block counts come from the kernel. A nonsense value saturates instead of trapping.
  var allocatedBytes: Int64 { Int64(min(blocks, UInt64(Int64.max) / 512)) * 512 }
  func sameIdentity(_ other: NodeStamp) -> Bool {
    device == other.device && mountID == other.mountID && inode == other.inode && mode == other.mode
  }
}
struct ArtifactStamp: Codable, Equatable, Sendable {
  let project: NodeStamp
  let nodes: [String: NodeStamp]
  let markers: [String: NodeStamp]
  let markerDigests: [String: String]
  func matchesLocation(_ other: ArtifactStamp) -> Bool {
    guard let root = nodes[""], let otherRoot = other.nodes[""] else { return false }
    return project.sameIdentity(other.project) && root.sameIdentity(otherRoot)
      && markers == other.markers && markerDigests == other.markerDigests
  }
  func matches(_ other: ArtifactStamp) -> Bool {
    project.sameIdentity(other.project) && nodes == other.nodes && markers == other.markers
      && markerDigests == other.markerDigests
  }
}
final class DirectoryDescriptor {
  let fd: Int32
  init(path: String) throws {
    fd = hmd_open_directory(PathSafety.physicalSystemPath(URL(fileURLWithPath: path)).path)
    if fd < 0 {
      throw AgentServiceError.refused("Cannot open directory without following links: \(path)")
    }
  }
  init(parent: DirectoryDescriptor, name: String) throws {
    fd = name.withCString { hmd_open_child(parent.fd, $0) }
    if fd < 0 { throw AgentServiceError.refused("Directory changed or is inaccessible: \(name)") }
  }
  init(ownedFD: Int32) { fd = ownedFD }
  deinit { _ = hmd_close(fd) }
  func stat() throws -> NodeStamp {
    var s = hmd_stat()
    guard hmd_stat_fd(fd, &s) == 0 else {
      throw AgentServiceError.refused("Cannot inspect directory")
    }
    return NodeStamp(s)
  }
  func stat(_ name: String) throws -> NodeStamp {
    var s = hmd_stat()
    guard name.withCString({ hmd_stat_child(fd, $0, &s) }) == 0 else {
      throw AgentServiceError.refused("Entry disappeared: \(name)")
    }
    return NodeStamp(s)
  }
  /// Nil when the entry is gone. Something that runs in the folder can delete it at any time.
  func statIfPresent(_ name: String) throws -> NodeStamp? {
    var s = hmd_stat()
    guard name.withCString({ hmd_stat_child(fd, $0, &s) }) == 0 else {
      if errno == ENOENT { return nil }
      throw AgentServiceError.refused("Cannot inspect entry: \(name)")
    }
    return NodeStamp(s)
  }
  func names() throws -> [String] {
    var count = 0
    guard let pointer = hmd_names(fd, &count) else {
      throw AgentServiceError.refused("Cannot list directory")
    }
    defer { hmd_free(pointer) }
    let data = Data(bytes: pointer, count: count)
    return try data.split(separator: 0).map { bytes in
      guard let name = String(data: Data(bytes), encoding: .utf8), !name.contains("/"), name != ".",
        name != ".."
      else { throw AgentServiceError.refused("Unsupported file name encoding") }
      return name
    }.sorted()
  }
}

struct ArtifactFilesystem {
  /// Every tree walk here recurses once per level. Refuse past this depth, so a
  /// pathological tree is reported instead of overflowing the stack mid-deletion.
  static let maximumDepth = 256

  static func canonical(_ url: URL) throws -> URL {
    guard !PathSafety.hasSymbolicLink(in: url) else {
      throw AgentServiceError.refused("Symbolic links are not allowed")
    }
    let canonical = PathSafety.physicalSystemPath(url)
    _ = try DirectoryDescriptor(path: canonical.path)
    return canonical
  }
  /// `recentWriteRefusal` receives the age of a write that is newer than `quietInterval` and
  /// returns the refusal message. Without it, the message is a general one.
  static func snapshot(
    _ artifact: Artifact, quietInterval: TimeInterval, now: Date, cancelled: () -> Bool, validatedKnownContainer: Bool = false, allowingContentChanges: Bool = false, rootOnly: Bool = false,
    recentWriteRefusal: ((_ age: TimeInterval) -> String)? = nil
  ) throws -> ArtifactStamp {
    func refuseRecentWrite(_ node: NodeStamp) -> AgentServiceError {
      let age = max(0, now.timeIntervalSince(node.modified))
      return .refused(
        recentWriteRefusal?(age) ?? "Build output changed recently; wait for it to become idle")
    }
    let project = try DirectoryDescriptor(path: artifact.projectPath)
    let root = try DirectoryDescriptor(path: artifact.path)
    let rootStat = try root.stat()
    guard rootStat.mountID == (try project.stat()).mountID else {
      throw AgentServiceError.refused("Artifact crosses a filesystem boundary")
    }
    var nodes = [String: NodeStamp]()
    func walk(_ dir: DirectoryDescriptor, _ relative: String, _ stamp: NodeStamp, depth: Int) throws {
      if cancelled() { throw CancellationError() }
      guard depth <= maximumDepth else {
        throw AgentServiceError.refused("Build output is nested too deeply to inspect")
      }
      guard stamp.directory || stamp.regular || stamp.symbolicLink, stamp.mountID == rootStat.mountID
      else { throw AgentServiceError.refused("Mounts and special files cannot be cleaned") }
      guard allowingContentChanges || now.timeIntervalSince(stamp.modified) >= quietInterval else {
        throw refuseRecentWrite(stamp)
      }
      nodes[relative] = stamp
      for name in try dir.names() {
        guard ![".git", ".hg", ".svn"].contains(name) else {
          throw AgentServiceError.refused("Nested version-control data cannot be cleaned")
        }
        if cancelled() { throw CancellationError() }
        let child = try dir.stat(name)
        let path = relative.isEmpty ? name : relative + "/" + name
        guard child.directory || child.regular || child.symbolicLink,
          child.mountID == rootStat.mountID
        else { throw AgentServiceError.refused("Mounts and special files cannot be cleaned") }
        if child.directory {
          let descriptor = try DirectoryDescriptor(parent: dir, name: name)
          let opened = try descriptor.stat()
          guard allowingContentChanges ? opened.sameIdentity(child) : opened == child else {
            throw AgentServiceError.refused("Directory changed during inspection")
          }
          try walk(descriptor, path, child, depth: depth + 1)
        } else {
          guard allowingContentChanges || now.timeIntervalSince(child.modified) >= quietInterval else {
            throw refuseRecentWrite(child)
          }
          nodes[path] = child
        }
      }
      let current = try dir.stat()
      guard allowingContentChanges ? current.sameIdentity(stamp) : current == stamp else {
        throw AgentServiceError.refused("Directory changed during inspection")
      }
    }
    if rootOnly {
      nodes[""] = rootStat
    } else {
      try walk(root, "", rootStat, depth: 0)
    }
    var markers = [String: NodeStamp]()
    var digests = [String: String]()
    for name in artifact.kind.markerNames {
      if let node = try? project.stat(name), node.regular {
        guard node.size <= 65_536 else {
          throw AgentServiceError.refused("Project marker exceeds bounded evidence size")
        }
        var count = 0
        guard let pointer = name.withCString({ hmd_read_evidence(project.fd, $0, &count, 65_536) })
        else { throw AgentServiceError.refused("Project marker changed during inspection") }
        let data = Data(bytes: pointer, count: count)
        hmd_free(pointer)
        guard try project.stat(name) == node else {
          throw AgentServiceError.refused("Project marker changed during inspection")
        }
        digests[name] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        markers[name] = node
      }
    }
    guard !markers.isEmpty || (validatedKnownContainer && artifact.kind.isKnownContainerArtifact) else {
      throw AgentServiceError.refused("No bounded project marker evidence")
    }
    if artifact.kind == .terraformProviders {
      for name in try project.names()
      where ["tf", "tofu"].contains(URL(fileURLWithPath: name).pathExtension) {
        let node = try project.stat(name)
        guard node.regular else {
          throw AgentServiceError.refused("Terraform source evidence is not a regular file")
        }
        markers[name] = node
      }
    }
    return ArtifactStamp(
      project: try project.stat(), nodes: nodes, markers: markers, markerDigests: digests)
  }

  /// Streaming read-only inventory inspection: enforces the same mount, depth, special-file,
  /// symlink, nested-VCS, and marker-evidence rules as `snapshot`, without retaining every
  /// descendant `NodeStamp` in RAM.
  ///
  /// `modified` is the newest write of any entry in the tree, by the same per-entry date that
  /// the quiet check of `snapshot` uses. A build writes deep inside its output folder, so the
  /// date of the top folder alone can be days older than the last build.
  static func inspectInventory(
    _ artifact: Artifact, cancelled: () -> Bool
  ) throws -> (bytes: Int64, modified: Date, evidence: [String]) {
    let project = try DirectoryDescriptor(path: artifact.projectPath)
    let root = try DirectoryDescriptor(path: artifact.path)
    let rootStat = try root.stat()
    guard rootStat.mountID == (try project.stat()).mountID else {
      throw AgentServiceError.refused("Artifact crosses a filesystem boundary")
    }
    var bytes: Int64 = rootStat.allocatedBytes
    var newest = rootStat.modified
    struct InodeKey: Hashable { let device: UInt64; let inode: UInt64 }
    var seenHardlinks = Set<InodeKey>()
    func walk(_ dir: DirectoryDescriptor, _ stamp: NodeStamp, depth: Int) throws {
      if cancelled() { throw CancellationError() }
      guard depth <= maximumDepth else {
        throw AgentServiceError.refused("Build output is nested too deeply to inspect")
      }
      guard stamp.directory || stamp.regular || stamp.symbolicLink, stamp.mountID == rootStat.mountID
      else { throw AgentServiceError.refused("Mounts and special files cannot be cleaned") }
      for name in try dir.names() {
        guard ![".git", ".hg", ".svn"].contains(name) else {
          throw AgentServiceError.refused("Nested version-control data cannot be cleaned")
        }
        if cancelled() { throw CancellationError() }
        let child = try dir.stat(name)
        guard child.directory || child.regular || child.symbolicLink,
          child.mountID == rootStat.mountID
        else { throw AgentServiceError.refused("Mounts and special files cannot be cleaned") }
        newest = max(newest, child.modified)
        if child.directory {
          let descriptor = try DirectoryDescriptor(parent: dir, name: name)
          let opened = try descriptor.stat()
          guard opened.sameIdentity(child) else {
            throw AgentServiceError.refused("Directory changed during inspection")
          }
          bytes = bytes.addingClamped(child.allocatedBytes)
          try walk(descriptor, child, depth: depth + 1)
        } else if child.regular {
          if child.links <= 1 || seenHardlinks.insert(InodeKey(device: child.device, inode: child.inode)).inserted {
            bytes = bytes.addingClamped(child.allocatedBytes)
          }
        }
      }
      let current = try dir.stat()
      guard current.sameIdentity(stamp) else {
        throw AgentServiceError.refused("Directory changed during inspection")
      }
      newest = max(newest, current.modified)
    }
    try walk(root, rootStat, depth: 0)

    var evidence: [String] = []
    for name in artifact.kind.markerNames {
      if let node = try? project.stat(name), node.regular {
        guard node.size <= 65_536 else {
          throw AgentServiceError.refused("Project marker exceeds bounded evidence size")
        }
        var count = 0
        guard let pointer = name.withCString({ hmd_read_evidence(project.fd, $0, &count, 65_536) })
        else { throw AgentServiceError.refused("Project marker changed during inspection") }
        hmd_free(pointer)
        guard try project.stat(name) == node else {
          throw AgentServiceError.refused("Project marker changed during inspection")
        }
        evidence.append(name)
      }
    }
    guard !evidence.isEmpty else {
      throw AgentServiceError.refused("No bounded project marker evidence")
    }
    if artifact.kind == .terraformProviders {
      for name in try project.names()
      where ["tf", "tofu"].contains(URL(fileURLWithPath: name).pathExtension) {
        let node = try project.stat(name)
        guard node.regular else {
          throw AgentServiceError.refused("Terraform source evidence is not a regular file")
        }
        evidence.append(name)
      }
    }
    return (bytes, newest, evidence.sorted())
  }
  /// Explicit interactive override: permit changing contents, but never follow links,
  /// cross mounts, remove nested version control, or accept a replaced root.
  static func removeActive(_ artifact: Artifact, stamp: ArtifactStamp, cancelled: () -> Bool) throws -> Int64 {
    let parent = try DirectoryDescriptor(path: artifact.url.deletingLastPathComponent().path)
    let name = artifact.url.lastPathComponent
    let root = try DirectoryDescriptor(parent: parent, name: name)
    guard let expected = stamp.nodes[""], try root.stat().sameIdentity(expected) else {
      throw AgentServiceError.refused("Artifact replaced before deletion")
    }
    var removed: Int64 = 0
    func walk(_ directory: DirectoryDescriptor, depth: Int) throws {
      if cancelled() { throw CancellationError() }
      guard depth <= maximumDepth else {
        throw AgentServiceError.refused("Build output is nested too deeply to delete")
      }
      let names = try directory.names()
      // Check the whole directory's names before touching any of its contents,
      // so even entries sorting before .git stay intact in a nested repository.
      guard !names.contains(where: { [".git", ".hg", ".svn"].contains($0.lowercased()) }) else {
        throw AgentServiceError.refused("Nested version-control data cannot be cleaned")
      }
      for name in names {
        if cancelled() { throw CancellationError() }
        let entry = try directory.stat(name)
        guard entry.mountID == expected.mountID,
          entry.directory || entry.regular || entry.symbolicLink
        else { throw AgentServiceError.refused("Mounts and special files cannot be cleaned") }
        if entry.directory {
          let child = try DirectoryDescriptor(parent: directory, name: name)
          guard try child.stat().sameIdentity(entry) else {
            throw AgentServiceError.refused("Directory replaced during deletion")
          }
          try walk(child, depth: depth + 1)
        }
        guard try directory.stat(name).sameIdentity(entry) else {
          throw AgentServiceError.refused("Entry replaced during deletion")
        }
        guard name.withCString({ hmd_unlink(directory.fd, $0, entry.directory ? 1 : 0) }) == 0 else {
          throw AgentServiceError.refused("Could not remove entry: \(name). A running build may be recreating files.")
        }
        removed = removed.addingClamped(entry.allocatedBytes)
      }
    }
    try walk(root, depth: 0)
    guard try parent.stat(name).sameIdentity(expected), try root.names().isEmpty else {
      throw AgentServiceError.refused("Build output changed during deletion. A running build may be recreating files.")
    }
    guard name.withCString({ hmd_unlink(parent.fd, $0, 1) }) == 0 else {
      throw AgentServiceError.refused("Could not remove artifact directory")
    }
    return removed.addingClamped(expected.allocatedBytes)
  }

  /// Deletes build output for the app, with the parallel C remover (`openat(O_NOFOLLOW)` +
  /// `unlinkat`). It starts deleting at once: every entry is checked right before its unlink.
  /// It never follows a link or crosses a mount.
  ///
  /// A build may run in the folder. An entry that the build changes during the delete is left,
  /// and the rest is deleted. A repository inside the build output (a Git worktree, a cloned
  /// test suite) is kept whole and everything around it is removed. A socket, a pipe or a
  /// mount is left in place in the same way.
  ///
  /// It throws when the root was replaced since `stamp`, when the root is a repository, and
  /// when the system refused every entry.
  static func removeActiveFast(
    _ artifact: Artifact,
    stamp: ArtifactStamp,
    progress: FastFilesystem.RemovalProgress? = nil,
    cancelled: () -> Bool
  ) throws -> FastFilesystem.TreeRemoval {
    guard let expected = stamp.nodes[""] else {
      throw AgentServiceError.refused("Artifact replaced before deletion")
    }
    let physical = PathSafety.physicalSystemPath(artifact.url)
    let threads = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))
    let removal: FastFilesystem.TreeRemoval
    do {
      removal = try FastFilesystem.removeTree(
        parentPath: physical.deletingLastPathComponent().path,
        name: physical.lastPathComponent,
        expectedDevice: expected.device,
        expectedMountID: expected.mountID,
        expectedInode: expected.inode,
        maxThreads: threads,
        progress: progress,
        cancelled: cancelled
      )
    } catch let reason as FastFilesystem.RemovalFailureReason {
      switch reason {
      case .replaced:
        throw AgentServiceError.refused("The folder was replaced while the delete started. Try again.")
      case .nestedVCS:
        throw AgentServiceError.refused("This folder is a repository, so it is not build output")
      case .ioError:
        throw AgentServiceError.refused("The folder could not be opened")
      case .cancelled:
        throw CancellationError()
      }
    }
    guard removal.removedBytes > 0 || removal.leftLocked == 0 else {
      throw AgentServiceError.refused(
        "The files are locked or owned by another user, so they could not be removed")
    }
    return removal
  }

  /// Rechecks every entry before unlinking it through its open parent descriptor.
  /// New/changed entries are preserved. Arbitrary hostile same-user rename races remain outside the guarantee.
  static func remove(_ artifact: Artifact, stamp: ArtifactStamp, cancelled: () -> Bool) throws
    -> Int64
  {
    let parent = try DirectoryDescriptor(path: artifact.url.deletingLastPathComponent().path)
    let name = artifact.url.lastPathComponent
    let root = try DirectoryDescriptor(parent: parent, name: name)
    guard let expected = stamp.nodes[""], try root.stat() == expected else {
      throw AgentServiceError.refused("Artifact changed before deletion")
    }
    var removed: Int64 = 0
    var remainingNodes = stamp.nodes
    // Build once: dependency trees can contain thousands of hardlinks.
    let aliasesByInode = Dictionary(grouping: stamp.nodes.filter { $0.value.regular && $0.value.links > 1 }) {
      "\($0.value.device):\($0.value.inode)"
    }.mapValues { $0.map(\.key) }
    func walk(_ directory: DirectoryDescriptor, _ relative: String, depth: Int) throws {
      if cancelled() { throw CancellationError() }
      guard depth <= maximumDepth else {
        throw AgentServiceError.refused("Build output is nested too deeply to delete")
      }
      for name in try directory.names() {
        if cancelled() { throw CancellationError() }
        let path = relative.isEmpty ? name : relative + "/" + name
        guard let expected = remainingNodes[path], try directory.stat(name) == expected else {
          throw AgentServiceError.refused("New or changed entry preserved: \(path)")
        }
        if expected.directory {
          let child = try DirectoryDescriptor(parent: directory, name: name)
          guard try child.stat() == expected else {
            throw AgentServiceError.refused("Directory replaced: \(path)")
          }
          try walk(child, path, depth: depth + 1)
          guard try directory.stat(name).sameIdentity(expected) else {
            throw AgentServiceError.refused("Directory replaced: \(path)")
          }
        }
        var linkedFile: DirectoryDescriptor?
        if expected.regular && expected.links > 1 {
          let fd = name.withCString { hmd_open_regular(directory.fd, $0) }
          guard fd >= 0 else {
            throw AgentServiceError.refused("Cannot verify hardlinked file: \(path)")
          }
          linkedFile = DirectoryDescriptor(ownedFD: fd)
          guard try linkedFile!.stat() == expected else {
            throw AgentServiceError.refused("Hardlinked file changed: \(path)")
          }
        }
        guard name.withCString({ hmd_unlink(directory.fd, $0, expected.directory ? 1 : 0) }) == 0
        else { throw AgentServiceError.refused("Could not remove entry: \(path)") }
        if let linkedFile {
          let after = try linkedFile.stat()
          guard after.sameIdentity(expected), after.size == expected.size,
            after.mtimeSeconds == expected.mtimeSeconds,
            after.mtimeNanoseconds == expected.mtimeNanoseconds,
            after.links + 1 == expected.links
          else { throw AgentServiceError.refused("Hardlinked file changed during cleanup") }
          // Unlink changes ctime/nlink on every remaining name for this inode. Use the
          // post-unlink descriptor stamp only after verifying content metadata is unchanged.
          let aliases = aliasesByInode["\(expected.device):\(expected.inode)"] ?? []
          for key in aliases { remainingNodes[key] = after }
        }
        removed = removed.addingClamped(expected.allocatedBytes)
      }
    }
    try walk(root, "", depth: 0)
    guard try parent.stat(name).sameIdentity(expected), try root.names().isEmpty else {
      throw AgentServiceError.refused("Artifact changed during deletion")
    }
    guard name.withCString({ hmd_unlink(parent.fd, $0, 1) }) == 0 else {
      throw AgentServiceError.refused("Could not remove artifact directory")
    }
    return removed.addingClamped(expected.allocatedBytes)
  }
}

extension Int64 {
  func addingClamped(_ other: Int64) -> Int64 {
    let sum = addingReportingOverflow(other)
    return sum.overflow ? .max : sum.partialValue
  }
}
