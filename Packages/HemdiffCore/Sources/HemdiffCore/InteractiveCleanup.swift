import Foundation

/// A running cleanup, readable from another thread. An interface reads `state` on a timer
/// to show the bytes freed so far and the folder being deleted.
public final class CleanupProgress: @unchecked Sendable {
  public struct State: Equatable, Sendable {
    public var removedBytes: Int64 = 0
    public var currentPath: String?
    public var removedIDs = Set<Artifact.ID>()
    public var failures: [Artifact.ID: String] = [:]
  }

  let removal = FastFilesystem.RemovalProgress()
  private let lock = NSLock()
  private var current = State()

  public init() {}

  /// The bytes freed so far. Cheaper than `state` when only this number is needed.
  public var removedBytes: Int64 { removal.removedBytes }

  public var state: State {
    lock.lock()
    var copy = current
    lock.unlock()
    copy.removedBytes = removal.removedBytes
    return copy
  }

  func begin(_ artifact: Artifact) {
    lock.lock()
    current.currentPath = artifact.path
    lock.unlock()
  }

  func removed(_ artifact: Artifact) {
    lock.lock()
    current.removedIDs.insert(artifact.id)
    current.currentPath = nil
    lock.unlock()
  }

  func failed(_ artifact: Artifact, _ message: String) {
    lock.lock()
    current.failures[artifact.id] = message
    current.currentPath = nil
    lock.unlock()
  }
}

/// Deletes build output when a person presses a delete button in the app. That press is the
/// permission, so the grants of the command-line tool are not read. Each folder is checked
/// right before its delete, and the C remover never follows a link or crosses a mount.
public struct InteractiveCleanup: Sendable {
  private let validator: ArtifactReclaimer
  private let coordinationDirectory: URL

  public init(
    validator: ArtifactReclaimer = .init(),
    coordinationDirectory: URL = CleanupExecutionLock.defaultDirectory
  ) {
    self.validator = validator
    self.coordinationDirectory = coordinationDirectory
  }

  /// Asks Git, for each folder, whether any file in it is tracked. This starts one Git
  /// process per folder, so it belongs in the background, before a cleanup is needed.
  ///
  /// The result holds the folders with no tracked file, each with the index stamp the
  /// answer is true for. Pass it to `deleteNow`. Folders outside a repository are left out,
  /// because they need no Git process at all.
  public func untrackedProofs(
    for artifacts: [Artifact], cancelled: () -> Bool = { false }
  ) -> [Artifact.ID: GitIndexStamp] {
    var proofs: [Artifact.ID: GitIndexStamp] = [:]
    for artifact in artifacts where !artifact.kind.isKnownContainerArtifact {
      if cancelled() { break }
      guard let before = GitIndexStamp.current(forFolderAt: artifact.projectURL),
        (try? HostCommand.refuseTracked(artifact, cancelled: cancelled)) != nil,
        // An index that changed while Git ran may not be the one Git read.
        GitIndexStamp.current(forFolderAt: artifact.projectURL) == before
      else { continue }
      proofs[artifact.id] = before
    }
    return proofs
  }

  /// True when `deleteNow` can start on this folder without a Git process: a tool cache,
  /// a folder outside every repository, or a folder whose proof still holds.
  public func startsWithoutGit(_ artifact: Artifact, untracked: [Artifact.ID: GitIndexStamp]) -> Bool {
    if artifact.kind.isKnownContainerArtifact { return true }
    guard let proof = untracked[artifact.id] else { return !HostCommand.isInRepository(artifact) }
    return GitIndexStamp.current(forFolderAt: artifact.projectURL) == proof
  }

  /// Deletes folders one after another, starting with the first one at once. This is what
  /// every delete button of the app calls.
  ///
  /// Each folder is checked right before it is deleted, so nothing is inspected up front: it
  /// must be build output at that moment, with no file that Git tracks. It does not have to
  /// be unchanged since the scan. A folder that is already gone counts as deleted. A build
  /// that writes to a folder during the delete does not stop it: see `leftChanged`.
  ///
  /// `shouldDelete` is asked before each folder. A folder it declines is left alone and is
  /// in neither the removed nor the failed set.
  ///
  /// `untracked` comes from `untrackedProofs`. For a folder whose proof still holds, the
  /// answer from Git is reused. For every other folder Git is asked again.
  ///
  /// With `minimumAge`, a folder with a write near its top that is more recent is left alone
  /// and reported in `leftInUse`.
  public func deleteNow(
    _ artifacts: [Artifact], untracked: [Artifact.ID: GitIndexStamp] = [:],
    minimumAge: TimeInterval? = nil,
    progress: CleanupProgress? = nil,
    shouldDelete: (Artifact) -> Bool = { _ in true },
    cancelled: () -> Bool = { false }
  ) -> ReclaimResult {
    var removed = Set<String>()
    var bytes: Int64 = 0
    var failures: [String: String] = [:]
    var leftInUse: [Artifact.ID: Date] = [:]
    var keptRepositories = 0
    var keptSpecialFiles = 0
    var leftChanged = 0
    var leftLocked = 0
    // The bytes freed so far, also in a folder whose delete is stopped halfway.
    let removal = progress?.removal ?? FastFilesystem.RemovalProgress()
    do {
      try CleanupExecutionLock.withLock(at: coordinationDirectory) {
        for artifact in artifacts {
          if cancelled() { throw CancellationError() }
          guard shouldDelete(artifact) else { continue }
          let freedBefore = removal.removedBytes
          progress?.begin(artifact)
          if Self.isGone(artifact.path) {
            // Something else deleted the folder already, which is the result wanted.
            removed.insert(artifact.id)
            progress?.removed(artifact)
            continue
          }
          do {
            try validator.validate(artifact)
            if let minimumAge {
              try RecentWrites.refuseRecentlyWritten(artifact.url, minimumAge: minimumAge)
            }
            if !startsWithoutGit(artifact, untracked: untracked) {
              try HostCommand.refuseTracked(artifact, cancelled: cancelled)
            }
            let current = try ArtifactFilesystem.snapshot(
              artifact, quietInterval: 0, now: Date(), cancelled: cancelled,
              validatedKnownContainer: artifact.kind.isKnownContainerArtifact,
              allowingContentChanges: true, rootOnly: true)
            let tree = try ArtifactFilesystem.removeActiveFast(
              artifact, stamp: current, progress: removal, cancelled: cancelled)
            bytes = bytes.addingClamped(tree.removedBytes)
            keptRepositories += tree.keptRepositories
            keptSpecialFiles += tree.keptSpecialFiles
            leftChanged += tree.leftChanged
            leftLocked += tree.leftLocked
            removed.insert(artifact.id)
            progress?.removed(artifact)
          } catch is CancellationError {
            bytes = bytes.addingClamped(removal.removedBytes - freedBefore)
            throw CancellationError()
          } catch let inUse as RecentlyWritten {
            leftInUse[artifact.id] = inUse.writtenAt
            progress?.failed(artifact, inUse.localizedDescription)
          } catch {
            failures[artifact.id] = error.localizedDescription
            progress?.failed(artifact, error.localizedDescription)
          }
        }
      }
    } catch is CancellationError {
      // Folders that were not reached stay as they are. They are not failures.
    } catch {
      for artifact in artifacts where !removed.contains(artifact.id) && leftInUse[artifact.id] == nil {
        failures[artifact.id] = error.localizedDescription
      }
    }
    return .init(
      reclaimedIDs: removed, reclaimedBytes: bytes, failures: failures,
      keptRepositories: keptRepositories, keptSpecialFiles: keptSpecialFiles, leftInUse: leftInUse,
      leftChanged: leftChanged, leftLocked: leftLocked)
  }

  private static func isGone(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) != 0 && errno == ENOENT
  }
}
