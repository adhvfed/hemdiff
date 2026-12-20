import Foundation
import HemdiffPOSIX

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// A kind of file or folder that a program leaves in the temp folder when it exits without
/// cleaning up. The name of each one holds the process ID of the program that made it, so
/// Hemdiff can tell that the program is gone.
public enum LeftoverKind: String, Codable, CaseIterable, Sendable {
  /// The Core ML model that ONNX Runtime writes, and the folder it compiles the model to,
  /// each time a program loads a model for Core ML. ONNX Runtime deletes both when the
  /// program releases the model. A program that is killed, or that exits first, leaves them.
  case onnxRuntimeModel

  public var title: String {
    switch self {
    case .onnxRuntimeModel: "ONNX Runtime models"
    }
  }

  /// What deleting them costs.
  public var consequence: String {
    switch self {
    case .onnxRuntimeModel:
      "The program that made them has exited. ONNX Runtime compiles a model again when a program loads it."
    }
  }

  /// The process ID in `name`, or nil when the name is not of this kind.
  public func ownerProcessID(inName name: String) -> Int32? {
    switch self {
    case .onnxRuntimeModel: Self.onnxRuntimeOwner(name)
    }
  }

  /// The kind of an entry with this name, and the process ID in the name.
  static func match(_ name: String) -> (kind: LeftoverKind, owner: Int32)? {
    for kind in allCases {
      if let owner = kind.ownerProcessID(inName: name) { return (kind, owner) }
    }
    return nil
  }

  /// `onnxruntime-<UUID>-<process ID>-<time stamp>.model.mlmodel` is the model file, and the
  /// same name with `.mlmodelc` is the compiled folder. An ML Program is a folder that ends
  /// in `.mlpackage`. The part between the prefix and the ending is
  /// `ProcessInfo.globallyUniqueString` of the program.
  private static func onnxRuntimeOwner(_ name: String) -> Int32? {
    let prefix = "onnxruntime-"
    let endings = [".model.mlmodelc", ".model.mlmodel", ".model.mlpackage"]
    guard name.hasPrefix(prefix), let ending = endings.first(where: { name.hasSuffix($0) }),
      name.utf8.count > prefix.utf8.count + ending.utf8.count
    else { return nil }
    let parts = name.dropFirst(prefix.count).dropLast(ending.count)
      .split(separator: "-", omittingEmptySubsequences: false)
    func isHex(_ text: Substring) -> Bool {
      text.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }
    // The five groups of the UUID, the process ID, the time stamp.
    guard parts.count == 7,
      zip(parts.prefix(5), [8, 4, 4, 4, 12]).allSatisfy({ $0.utf8.count == $1 && isHex($0) }),
      (1...10).contains(parts[5].utf8.count), parts[5].utf8.allSatisfy({ (48...57).contains($0) }),
      (1...32).contains(parts[6].utf8.count), isHex(parts[6]),
      let processID = Int32(parts[5]), processID > 0
    else { return nil }
    return processID
  }
}

/// A file or folder in the temp folder whose program has exited.
public struct Leftover: Hashable, Sendable {
  public let kind: LeftoverKind
  /// The name in the temp folder.
  public let name: String
  /// The process ID in the name. No process with this ID ran when the leftover was found.
  public let ownerProcessID: Int32
  public let isFolder: Bool
  /// The last write to the file, or to the top of the folder.
  public let modifiedAt: Date
  /// What deleting a file frees. Zero for a folder, which is measured on its own, and for
  /// a file with a second name somewhere, because its data stays on disk.
  let fileBytes: Int64
  let device: UInt64
  let inode: UInt64
}

/// What one look at the temp folder found.
public struct LeftoverScan: Sendable {
  /// The folder that was read, with links resolved.
  public let folder: URL
  public let leftovers: [Leftover]
  /// Entries with a leftover's name whose program still runs. They are not leftovers.
  public let inUseItems: Int
}

/// The leftovers of one kind, as one line of a report.
public struct LeftoverGroup: Codable, Equatable, Sendable {
  public let kind: LeftoverKind
  public let title: String
  public let items: Int
  public let allocatedBytes: Int64
  public let newestWrite: Date?
}

/// What a removal of leftovers did.
public struct LeftoverRemoval: Codable, Equatable, Sendable {
  /// Leftovers that are gone. One that something else deleted first counts too.
  public var removedItems = 0
  public var removedBytes: Int64 = 0
  /// Left alone, because a process with the ID in the name runs again.
  public var inUseItems = 0
  /// Leftovers that are still there, each with the reason. The key is the name.
  public var failures: [String: String] = [:]
  /// True when the removal was stopped before it reached every leftover. A folder that was
  /// being deleted at that moment is still there with part of its files, and what did go
  /// is in `removedBytes`.
  public var cancelled = false

  public init() {}

  mutating func add(_ other: LeftoverRemoval) {
    removedItems += other.removedItems
    removedBytes = removedBytes.addingClamped(other.removedBytes)
    inUseItems += other.inUseItems
    failures.merge(other.failures) { first, _ in first }
    cancelled = cancelled || other.cancelled
  }
}

/// Finds and removes what exited programs left in a temp folder.
///
/// An entry is a leftover when it sits directly in the folder, is a file or a folder, has
/// the name of a `LeftoverKind`, and no process with the ID in that name runs. A new
/// process can get the ID of an old one. Its entries are then kept until it exits too.
///
/// A process that the program forked has another ID. When it runs on after the program
/// and still uses the entry, Hemdiff cannot see that.
public struct TempLeftovers: Sendable {
  /// The folder, with the system aliases `/var` and `/tmp` resolved.
  public let folder: URL
  private let isRunning: @Sendable (Int32) -> Bool

  public init(
    folder: URL, isRunning: @escaping @Sendable (Int32) -> Bool = TempLeftovers.processIsRunning
  ) {
    self.folder = PathSafety.physicalSystemPath(folder)
    self.isRunning = isRunning
  }

  /// The temp folder of the user: `/var/folders/…/T` on a Mac. Nil on other systems. There
  /// a temp folder can be shared with a container, and a process in a container has another
  /// ID outside it, so a running program would look like an exited one.
  ///
  /// The folder comes from the system, because `TMPDIR` points somewhere else in a sandbox.
  public static var userTempFolder: URL? {
    #if os(macOS)
      var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
      let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
      guard length > 1, length <= buffer.count else { return nil }
      let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
      return URL(fileURLWithPath: path, isDirectory: true)
    #else
      return nil
    #endif
  }

  /// True when a process with this ID exists, also when it belongs to another user.
  public static let processIsRunning: @Sendable (Int32) -> Bool = { processID in
    guard processID > 0 else { return true }
    return kill(processID, 0) == 0 || errno != ESRCH
  }

  /// Lists the folder once and asks the system once about each process ID.
  public func find() throws -> LeftoverScan {
    guard !PathSafety.hasSymbolicLink(in: folder) else { throw CocoaError(.fileReadUnknown) }
    let listing = try FastFilesystem.listDirectory(atPath: folder.path)
    var running: [Int32: Bool] = [:]
    var leftovers: [Leftover] = []
    var inUseItems = 0
    for entry in listing.entries where entry.kind == .regularFile || entry.kind == .directory {
      guard let match = LeftoverKind.match(entry.name) else { continue }
      let ownerRuns = running[match.owner] ?? isRunning(match.owner)
      running[match.owner] = ownerRuns
      if ownerRuns {
        inUseItems += 1
        continue
      }
      leftovers.append(
        Leftover(
          kind: match.kind, name: entry.name, ownerProcessID: match.owner,
          isFolder: entry.kind == .directory,
          modifiedAt: Date(
            timeIntervalSince1970: Double(entry.modifiedSeconds)
              + Double(entry.modifiedNanos) / 1_000_000_000),
          fileBytes: entry.kind == .regularFile && entry.links <= 1 ? entry.allocatedBytes : 0,
          device: UInt64(bitPattern: entry.device), inode: entry.inode))
    }
    return LeftoverScan(folder: folder, leftovers: leftovers, inUseItems: inUseItems)
  }

  /// One line for each kind that has leftovers, largest first. This reads every leftover
  /// folder to measure it, on up to four threads, and each of them calls `cancelled`.
  public func groups(
    of leftovers: [Leftover], cancelled: @Sendable () -> Bool = { false }
  ) -> [LeftoverGroup] {
    let folders = leftovers.indices.filter { leftovers[$0].isFolder }
    let workers = Self.workers(for: folders.count)
    let base = folder.path + "/"
    let measured = Self.onWorkers(workers) { worker -> [(index: Int, bytes: Int64)] in
      var measured: [(index: Int, bytes: Int64)] = []
      for position in stride(from: worker, to: folders.count, by: workers) {
        if cancelled() { break }
        let index = folders[position]
        let path = base + leftovers[index].name
        measured.append((index, (try? FastFilesystem.measureDirectory(atPath: path))?.bytes ?? 0))
      }
      return measured
    }
    var sizes = leftovers.map(\.fileBytes)
    for (index, bytes) in measured.joined() { sizes[index] = bytes }

    var groups: [LeftoverKind: (items: Int, bytes: Int64, newest: Date?)] = [:]
    for (index, leftover) in leftovers.enumerated() {
      var group = groups[leftover.kind] ?? (0, 0, nil)
      group.items += 1
      group.bytes = group.bytes.addingClamped(sizes[index])
      group.newest = max(group.newest ?? leftover.modifiedAt, leftover.modifiedAt)
      groups[leftover.kind] = group
    }
    return groups.map {
      LeftoverGroup(
        kind: $0.key, title: $0.key.title, items: $0.value.items, allocatedBytes: $0.value.bytes,
        newestWrite: $0.value.newest)
    }.sorted { ($0.allocatedBytes, $0.kind.rawValue) > ($1.allocatedBytes, $1.kind.rawValue) }
  }

  /// Deletes the leftovers, on up to four threads. Each of them calls `cancelled`.
  ///
  /// Each one is checked again right before its delete: it must still be the file or folder
  /// that `find` saw, it must belong to this user, and no process with its ID may run. A
  /// folder goes through `FastFilesystem.removeTree`, which follows no link and crosses no
  /// mount.
  public func remove(
    _ leftovers: [Leftover], cancelled: @Sendable () -> Bool = { false }
  ) -> LeftoverRemoval {
    var result = LeftoverRemoval()
    guard !leftovers.isEmpty else { return result }
    guard !PathSafety.hasSymbolicLink(in: folder),
      let parent = try? DirectoryDescriptor(path: folder.path)
    else {
      for leftover in leftovers { result.failures[leftover.name] = "The temp folder could not be opened." }
      return result
    }
    let runningOwners = Set(Set(leftovers.map(\.ownerProcessID)).filter(isRunning))
    let user = hmd_uid()

    let workers = Self.workers(for: leftovers.count)
    let partials = Self.onWorkers(workers) { worker -> LeftoverRemoval in
      var partial = LeftoverRemoval()
      for position in stride(from: worker, to: leftovers.count, by: workers) {
        if cancelled() {
          partial.cancelled = true
          break
        }
        let leftover = leftovers[position]
        switch remove(
          leftover, in: parent, user: user, runningOwners: runningOwners, cancelled: cancelled)
        {
        case let .removed(bytes):
          partial.removedItems += 1
          partial.removedBytes = partial.removedBytes.addingClamped(bytes)
        case .inUse:
          partial.inUseItems += 1
        case let .left(bytes, reason):
          partial.removedBytes = partial.removedBytes.addingClamped(bytes)
          partial.failures[leftover.name] = reason
        case let .cancelled(bytes):
          partial.removedBytes = partial.removedBytes.addingClamped(bytes)
          partial.cancelled = true
          return partial
        }
      }
      return partial
    }
    for partial in partials { result.add(partial) }
    return result
  }

  private enum Outcome {
    case removed(Int64)
    case inUse
    /// Still there, with the bytes that did go and the reason.
    case left(Int64, String)
    /// Stopped inside a folder, with the bytes that did go.
    case cancelled(Int64)
  }

  /// A file is checked and then unlinked by its name. A process of the same user that
  /// renames another file onto that name between the two is outside what this guards.
  private func remove(
    _ leftover: Leftover, in parent: DirectoryDescriptor, user: UInt32,
    runningOwners: Set<Int32>, cancelled: @Sendable () -> Bool
  ) -> Outcome {
    guard let match = LeftoverKind.match(leftover.name), match.kind == leftover.kind,
      match.owner == leftover.ownerProcessID
    else { return .left(0, "The name is not the name of a leftover.") }
    guard !runningOwners.contains(leftover.ownerProcessID) else { return .inUse }

    let stamp: NodeStamp
    do {
      // Something else deleted it already, which is the result wanted.
      guard let current = try parent.statIfPresent(leftover.name) else { return .removed(0) }
      stamp = current
    } catch {
      return .left(0, "It could not be read.")
    }
    guard stamp.device == leftover.device, stamp.inode == leftover.inode,
      leftover.isFolder ? stamp.directory : stamp.regular
    else { return .left(0, "Something replaced it after it was found.") }
    guard stamp.uid == user else { return .left(0, "It belongs to another user.") }

    guard leftover.isFolder else {
      if leftover.name.withCString({ hmd_unlink(parent.fd, $0, 0) }) == 0 {
        // With a second name somewhere, the data stays on disk.
        return .removed(stamp.links <= 1 ? stamp.allocatedBytes : 0)
      }
      // Something else deleted it between the check and the unlink.
      return errno == ENOENT ? .removed(0) : .left(0, String(cString: strerror(errno)))
    }
    // Counts the bytes of this folder alone, also when the delete is stopped halfway.
    let freed = FastFilesystem.RemovalProgress()
    do {
      let tree = try FastFilesystem.removeTree(
        parentPath: folder.path, name: leftover.name, expectedDevice: stamp.device,
        expectedMountID: stamp.mountID, expectedInode: stamp.inode, maxThreads: 1,
        progress: freed, cancelled: cancelled)
      let kept = tree.keptRepositories + tree.keptSpecialFiles + tree.leftChanged + tree.leftLocked
      return kept == 0
        ? .removed(tree.removedBytes)
        : .left(tree.removedBytes, "\(kept) of its entries could not be removed.")
    } catch is CancellationError {
      return .cancelled(freed.removedBytes)
    } catch FastFilesystem.RemovalFailureReason.replaced {
      return .left(0, "Something replaced it after it was found.")
    } catch FastFilesystem.RemovalFailureReason.nestedVCS {
      return .left(0, "It holds a repository.")
    } catch {
      return .left(0, "It could not be opened.")
    }
  }

  private static func workers(for count: Int) -> Int {
    max(1, min(4, ProcessInfo.processInfo.activeProcessorCount, count))
  }

  /// Runs `body` once for each worker, each on its own thread, and returns what the workers
  /// returned, in worker order.
  private static func onWorkers<Partial: Sendable>(
    _ count: Int, _ body: @Sendable (Int) -> Partial
  ) -> [Partial] {
    let partials = WorkerPartials<Partial>(count: count)
    DispatchQueue.concurrentPerform(iterations: count) { worker in
      partials.set(body(worker), for: worker)
    }
    return partials.all
  }
}

/// What each worker of `TempLeftovers.onWorkers` returned, one slot for each worker.
private final class WorkerPartials<Partial: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var slots: [Partial?]

  init(count: Int) { slots = Array(repeating: nil, count: count) }

  func set(_ partial: Partial, for worker: Int) {
    lock.lock()
    slots[worker] = partial
    lock.unlock()
  }

  var all: [Partial] {
    lock.lock()
    defer { lock.unlock() }
    return slots.compactMap { $0 }
  }
}

/// The leftovers in the user's temp folder, for a report or a command.
public struct LeftoverReport: Codable, Equatable, Sendable {
  /// The temp folder. Nil on a system where Hemdiff does not look for leftovers.
  public let folder: String?
  /// What the whole temp folder takes on disk, leftovers and everything else. A large
  /// folder with few leftovers means that a program leaves files of a kind Hemdiff does
  /// not know.
  public let folderBytes: Int64
  public let groups: [LeftoverGroup]
  public let deletableItems: Int
  public let deletableBytes: Int64
  /// Entries with a leftover's name whose program still runs.
  public let inUseItems: Int
  /// Present after a delete, or after a dry run of one.
  public let removal: LeftoverRemoval?
  /// True when `removal` says what a delete would do, and nothing was deleted.
  public let dryRun: Bool

  /// Reads the temp folder, and deletes its leftovers when `deleting` is true. With `dryRun`
  /// nothing is deleted and `removal` holds what a delete would remove.
  public static func make(
    in folder: URL? = TempLeftovers.userTempFolder, deleting: Bool = false, dryRun: Bool = false,
    isRunning: @escaping @Sendable (Int32) -> Bool = TempLeftovers.processIsRunning,
    cancelled: @Sendable () -> Bool = { false }
  ) throws -> LeftoverReport {
    guard let folder else {
      return LeftoverReport(
        folder: nil, folderBytes: 0, groups: [], deletableItems: 0, deletableBytes: 0,
        inUseItems: 0, removal: deleting ? LeftoverRemoval() : nil, dryRun: dryRun)
    }
    let temp = TempLeftovers(folder: folder, isRunning: isRunning)
    let scan = try temp.find()
    let folderBytes =
      (try? FastFilesystem.measureDirectory(
        atPath: temp.folder.path, maxThreads: 4, cancelled: cancelled))?.bytes ?? 0
    let groups = temp.groups(of: scan.leftovers, cancelled: cancelled)
    let bytes = groups.reduce(Int64(0)) { $0.addingClamped($1.allocatedBytes) }
    var removal: LeftoverRemoval?
    if deleting, dryRun {
      var planned = LeftoverRemoval()
      planned.removedItems = scan.leftovers.count
      planned.removedBytes = bytes
      removal = planned
    } else if deleting {
      removal = temp.remove(scan.leftovers, cancelled: cancelled)
    }
    return LeftoverReport(
      folder: scan.folder.path, folderBytes: folderBytes, groups: groups,
      deletableItems: scan.leftovers.count, deletableBytes: bytes, inUseItems: scan.inUseItems,
      removal: removal, dryRun: dryRun)
  }
}
