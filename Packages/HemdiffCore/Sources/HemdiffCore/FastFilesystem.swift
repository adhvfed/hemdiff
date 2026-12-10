import Foundation
import HemdiffPOSIX

public struct FastDirectoryMeasurement: Equatable, Sendable {
  public let bytes: Int64
  public let files: Int
  public let directories: Int
  public let errors: Int
  /// When anything inside the folder was last written. Nil for an empty folder.
  public let newestModification: Date?

  public init(bytes: Int64, files: Int, directories: Int, errors: Int, newestModification: Date? = nil) {
    self.bytes = bytes
    self.files = files
    self.directories = directories
    self.errors = errors
    self.newestModification = newestModification
  }
}

public enum FastEntryKind: UInt8, Sendable {
  case other = 0
  case regularFile = 1
  case directory = 2
  case symbolicLink = 3
}

public struct FastDirectoryEntry: Sendable {
  public let name: String
  public let kind: FastEntryKind
  public let hasBundleBit: Bool
  public let device: Int64
  public let inode: UInt64
  public let size: Int64
  public let allocatedBytes: Int64
  public let modifiedSeconds: Int64
  public let modifiedNanos: Int64
  public let changedSeconds: Int64
  public let changedNanos: Int64
  public let links: UInt32
}

public struct FastDirectoryListing: Sendable {
  public let rootDevice: UInt64
  public let entries: [FastDirectoryEntry]
  public let errors: Int
}

private final class CancellationBox {
  let check: () -> Bool
  init(_ check: @escaping () -> Bool) { self.check = check }
}

private let fastCancelBridge: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { raw in
  guard let raw else { return 0 }
  return Unmanaged<CancellationBox>.fromOpaque(raw).takeUnretainedValue().check() ? 1 : 0
}

public enum FastFilesystem {
  /// Measures allocated on-disk bytes for a directory tree without following symlinks,
  /// without crossing filesystem boundaries, and deduplicating hardlinks by (dev, inode).
  public static func measureDirectory(
    atPath path: String,
    maxThreads: Int = 1,
    cancelled: () -> Bool = { false }
  ) throws -> FastDirectoryMeasurement {
    if cancelled() { throw CancellationError() }
    var raw = hmd_measure_result()
    let status: Int32 = withoutActuallyEscaping(cancelled) { escapingCancel in
      let box = CancellationBox(escapingCancel)
      return withExtendedLifetime(box) {
        let ptr = Unmanaged.passUnretained(box).toOpaque()
        return path.withCString { cPath in
          hmd_measure_tree(cPath, Int32(max(1, min(8, maxThreads))), fastCancelBridge, ptr, &raw)
        }
      }
    }
    if status == -2 { throw CancellationError() }
    guard status == 0 else { throw CocoaError(.fileReadUnknown) }
    return FastDirectoryMeasurement(
      bytes: raw.bytes,
      files: Int(clamping: raw.files),
      directories: Int(clamping: raw.directories),
      errors: Int(clamping: raw.errors),
      newestModification: raw.newest_mtime > 0
        ? Date(timeIntervalSince1970: TimeInterval(raw.newest_mtime)) : nil
    )
  }

  /// Lists one directory with full stat metadata in a single bulk kernel pass (getattrlistbulk on macOS).
  public static func listDirectory(atPath path: String) throws -> FastDirectoryListing {
    var raw = hmd_bulk_dir()
    let status = path.withCString { hmd_list_dir_bulk($0, &raw) }
    guard status == 0 else { throw CocoaError(.fileReadUnknown) }
    defer { hmd_free_bulk_dir(&raw) }

    var entries: [FastDirectoryEntry] = []
    entries.reserveCapacity(raw.count)
    if let rawEntries = raw.entries, let rawNames = raw.names {
      for i in 0..<raw.count {
        let e = rawEntries[i]
        let namePtr = rawNames.advanced(by: Int(e.name_offset))
        let name = String(cString: namePtr)
        let kind = FastEntryKind(rawValue: e.obj_type) ?? .other
        entries.append(
          FastDirectoryEntry(
            name: name,
            kind: kind,
            hasBundleBit: e.has_bundle_bit != 0,
            device: Int64(bitPattern: e.device),
            inode: e.inode,
            size: e.size,
            allocatedBytes: e.alloc_bytes,
            modifiedSeconds: e.mtime_sec,
            modifiedNanos: e.mtime_nsec,
            changedSeconds: e.ctime_sec,
            changedNanos: e.ctime_nsec,
            links: e.links
          )
        )
      }
    }
    return FastDirectoryListing(
      rootDevice: raw.root_device,
      entries: entries,
      errors: Int(clamping: raw.errors)
    )
  }

  /// Why `removeTree` did not start, or stopped.
  public enum RemovalFailureReason: Int32, Error, Equatable, Sendable {
    /// The root is not the folder that was expected.
    case replaced = 1
    /// The root holds `.git`, `.hg` or `.svn`, so it is a repository.
    case nestedVCS = 2
    case ioError = 5
    case cancelled = 6
  }

  /// Bytes removed so far by a running `removeTree`. Another thread can read it while
  /// the removal runs, so an interface can show progress.
  public final class RemovalProgress: @unchecked Sendable {
    fileprivate let counter: UnsafeMutablePointer<Int64>

    public init() {
      counter = .allocate(capacity: 1)
      counter.initialize(to: 0)
    }

    deinit { counter.deallocate() }

    public var removedBytes: Int64 { hmd_load_i64(counter) }
  }

  /// What `removeTree` did. With something kept or left, the tree still exists and holds
  /// only that and the folders that lead to it.
  public struct TreeRemoval: Equatable, Sendable {
    public let removedBytes: Int64
    public let keptRepositories: Int
    /// Sockets, pipes, devices and mounts found in the tree. They are never unlinked.
    public let keptSpecialFiles: Int
    /// Entries that could not be removed because something changed them during the removal.
    /// A build that runs in the folder does that.
    public let leftChanged: Int
    /// Entries that the system refused to remove: locked, or owned by another user.
    public let leftLocked: Int

    public init(
      removedBytes: Int64, keptRepositories: Int = 0, keptSpecialFiles: Int = 0,
      leftChanged: Int = 0, leftLocked: Int = 0
    ) {
      self.removedBytes = removedBytes
      self.keptRepositories = keptRepositories
      self.keptSpecialFiles = keptSpecialFiles
      self.leftChanged = leftChanged
      self.leftLocked = leftLocked
    }
  }

  /// Parallel C no-follow tree remover (`openat(O_NOFOLLOW)` + `unlinkat`). It checks the
  /// root identity, then the mount and the file type of every entry right before the unlink,
  /// so the first file is deleted without a walk over the whole tree first.
  ///
  /// A root that holds `.git`/`.hg`/`.svn` is refused with every file in place. A folder
  /// below the root that holds one is a repository and is kept whole. A socket, a pipe, a
  /// device or a mount is left in place and everything around it is removed.
  ///
  /// An entry that changes during the removal does not stop it. A build that runs in the
  /// folder creates and deletes files all the time. Such an entry is left and counted in
  /// the result, and so is one that the system refuses to remove.
  public static func removeTree(
    parentPath: String,
    name: String,
    expectedDevice: UInt64,
    expectedMountID: UInt64,
    expectedInode: UInt64,
    maxThreads: Int = 4,
    progress: RemovalProgress? = nil,
    cancelled: () -> Bool = { false }
  ) throws -> TreeRemoval {
    if cancelled() { throw CancellationError() }
    var removedBytes: Int64 = 0
    var keptRepositories: Int32 = 0
    var keptSpecialFiles: Int32 = 0
    var leftChanged: Int32 = 0
    var leftLocked: Int32 = 0
    var rawReason: Int32 = 0
    let status: Int32 = withoutActuallyEscaping(cancelled) { escapingCancel in
      let box = CancellationBox(escapingCancel)
      return withExtendedLifetime(box) {
        let ptr = Unmanaged.passUnretained(box).toOpaque()
        return parentPath.withCString { cParent in
          name.withCString { cName in
            hmd_remove_tree(
              cParent,
              cName,
              expectedDevice,
              expectedMountID,
              expectedInode,
              Int32(max(1, min(8, maxThreads))),
              fastCancelBridge,
              ptr,
              &removedBytes,
              &keptRepositories,
              &keptSpecialFiles,
              &leftChanged,
              &leftLocked,
              progress?.counter,
              &rawReason
            )
          }
        }
      }
    }
    if status == 0 {
      return TreeRemoval(
        removedBytes: removedBytes, keptRepositories: Int(keptRepositories),
        keptSpecialFiles: Int(keptSpecialFiles), leftChanged: Int(leftChanged),
        leftLocked: Int(leftLocked))
    }
    if status == -2 || rawReason == Int32(HMD_REMOVE_CANCELLED.rawValue) {
      throw CancellationError()
    }
    throw RemovalFailureReason(rawValue: rawReason) ?? .ioError
  }
}
