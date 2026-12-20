import Foundation

/// An opaque, immutable selection captured before an interactive confirmation.
/// Only this service can construct plans; callers cannot replace their evidence.
public struct InteractiveCleanupPlan: Sendable {
  public let artifacts: [Artifact]
  public let expiresAt: Date
  public let estimatedBytes: Int64
  public let allowsActiveOutput: Bool
  public var skippedArtifactCount: Int { preparationFailures.count }
  fileprivate let snapshots: [String: ArtifactStamp]
  fileprivate let preparationFailures: [String: String]
  fileprivate let serviceID: UUID
}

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

/// Uses the same no-follow inspection and deletion engine as host-local agent cleanup.
/// Interactive confirmation supplies authorization; headless grants are not consulted.
public struct InteractiveCleanup: Sendable {
  private let validator: ArtifactReclaimer
  private let activity: any ArtifactActivityChecking
  private let quietInterval: TimeInterval
  private let lifetime: TimeInterval
  private let coordinationDirectory: URL
  private let serviceID = UUID()

  public init(
    validator: ArtifactReclaimer = .init(),
    activity: any ArtifactActivityChecking = HostArtifactActivityChecker(),
    quietInterval: TimeInterval = 30, lifetime: TimeInterval = 300,
    coordinationDirectory: URL = CleanupExecutionLock.defaultDirectory
  ) {
    self.validator = validator
    self.activity = activity
    self.quietInterval = max(0, quietInterval)
    self.lifetime = max(1, lifetime)
    self.coordinationDirectory = coordinationDirectory
  }

  private func inspect(_ artifact: Artifact, allowingActiveOutput: Bool, cancelled: () -> Bool) throws -> ArtifactStamp {
    do {
      if cancelled() { throw CancellationError() }
      try validator.validate(artifact)
      if !artifact.kind.isKnownContainerArtifact {
        try HostCommand.refuseTracked(artifact, cancelled: cancelled)
      }
      if !allowingActiveOutput {
        let assessment = try activity.assess(
          project: artifact.projectURL, artifact: artifact.url, cancelled: cancelled)
        guard assessment.state == .noDetectedActivity else {
          throw AgentServiceError.refused(assessment.detail)
        }
      }
      return try ArtifactFilesystem.snapshot(
        artifact, quietInterval: quietInterval, now: Date(),
        cancelled: cancelled, validatedKnownContainer: artifact.kind.isKnownContainerArtifact,
        allowingContentChanges: allowingActiveOutput, rootOnly: allowingActiveOutput)
    } catch is CancellationError { throw CancellationError() } catch {
      throw AgentServiceError.refused("\(artifact.path): \(error.localizedDescription)")
    }
  }

  private func inspectLocation(_ artifact: Artifact, cancelled: () -> Bool) throws -> ArtifactStamp {
    do {
      if cancelled() { throw CancellationError() }
      try validator.validate(artifact)
      if !artifact.kind.isKnownContainerArtifact {
        try HostCommand.refuseTracked(artifact, cancelled: cancelled)
      }
      return try ArtifactFilesystem.snapshot(
        artifact, quietInterval: 0, now: Date(),
        cancelled: cancelled, validatedKnownContainer: artifact.kind.isKnownContainerArtifact,
        allowingContentChanges: true, rootOnly: true)
    } catch is CancellationError { throw CancellationError() } catch {
      throw AgentServiceError.refused("\(artifact.path): \(error.localizedDescription)")
    }
  }

  public func prepare(_ artifacts: [Artifact], allowingActiveOutput: Bool = false, cancelled: () -> Bool = { false }) throws
    -> InteractiveCleanupPlan
  {
    guard !artifacts.isEmpty, Set(artifacts.map(\.path)).count == artifacts.count else {
      throw AgentServiceError.refused("Select distinct build folders")
    }
    for artifact in artifacts {
      guard
        !artifacts.contains(where: {
          $0.id != artifact.id && PathSafety.contains(artifact.url, in: $0.url)
        })
      else {
        throw AgentServiceError.refused("Select parent or nested build folders, not both")
      }
    }
    if allowingActiveOutput {
      // The app already has an explicit destructive confirmation. Do not make
      // that confirmation wait for a recursive walk of a potentially enormous
      // dependency tree; the fast C preflight runs after Delete is pressed.
      var snapshots: [String: ArtifactStamp] = [:]
      var failures: [String: String] = [:]
      for artifact in artifacts {
        if cancelled() { throw CancellationError() }
        do {
          try validator.validate(artifact)
          snapshots[artifact.id] = try ArtifactFilesystem.snapshot(
            artifact, quietInterval: 0, now: Date(), cancelled: cancelled,
            validatedKnownContainer: artifact.kind.isKnownContainerArtifact,
            allowingContentChanges: true, rootOnly: true)
        } catch is CancellationError { throw CancellationError() } catch {
          failures[artifact.id] = "\(artifact.path): \(error.localizedDescription)"
        }
      }
      return .init(
        artifacts: artifacts, expiresAt: Date().addingTimeInterval(lifetime),
        estimatedBytes: artifacts.filter { snapshots[$0.id] != nil }
          .reduce(0) { $0.addingClamped(max(0, $1.allocatedBytes)) },
        allowsActiveOutput: true, snapshots: snapshots, preparationFailures: failures,
        serviceID: serviceID)
    }

    var snapshots: [String: ArtifactStamp] = [:]
    var owners: [String: String] = [:]
    for artifact in artifacts {
      let stamp = try inspect(artifact, allowingActiveOutput: false, cancelled: cancelled)
      for node in stamp.nodes.values where node.regular && node.links > 1 {
        let key = "\(node.device):\(node.inode)"
        if let owner = owners[key], owner != artifact.id {
          throw AgentServiceError.refused(
            "Selected folders share hardlinks; clean them one at a time")
        }
        owners[key] = artifact.id
      }
      snapshots[artifact.id] = stamp
    }
    let bytes = snapshots.values.reduce(Int64(0)) { total, snapshot in
      snapshot.nodes.values.reduce(total) { $0.addingClamped($1.allocatedBytes) }
    }
    return .init(
      artifacts: artifacts, expiresAt: Date().addingTimeInterval(lifetime),
      estimatedBytes: bytes, allowsActiveOutput: allowingActiveOutput, snapshots: snapshots,
      preparationFailures: [:], serviceID: serviceID)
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

  public func execute(
    _ plan: InteractiveCleanupPlan, progress: CleanupProgress? = nil,
    cancelled: () -> Bool = { false }
  ) -> ReclaimResult {
    var removed = Set<String>()
    var bytes: Int64 = 0
    var failures: [String: String] = [:]
    var keptRepositories = 0
    var keptSpecialFiles = 0
    do {
      try CleanupExecutionLock.withLock(at: coordinationDirectory) {
        guard plan.serviceID == serviceID, Date() < plan.expiresAt else {
          throw AgentServiceError.refused("Cleanup review expired. Review the folders again.")
        }
        if plan.allowsActiveOutput {
          // Fast interactive plans are validated independently. One unavailable
          // artifact must not prevent reclaiming the other selected artifacts.
          // Location/marker/Git checks are O(1), followed by multi-threaded C
          // preflight (nested VCS/mounts/depth/special files) and parallel no-follow deletion.
          for artifact in plan.artifacts {
            if let refusal = plan.preparationFailures[artifact.id] {
              failures[artifact.id] = refusal
              progress?.failed(artifact, refusal)
              continue
            }
            guard Date() < plan.expiresAt else {
              failures[artifact.id] = "Cleanup review expired. Review the folders again."
              progress?.failed(artifact, failures[artifact.id]!)
              continue
            }
            do {
              progress?.begin(artifact)
              let current = try inspectLocation(artifact, cancelled: cancelled)
              guard let reviewed = plan.snapshots[artifact.id],
                reviewed.matchesLocation(current) else {
                throw AgentServiceError.refused(
                  "Build output location or project marker changed after review.")
              }
              guard Date() < plan.expiresAt else {
                throw AgentServiceError.refused("Cleanup review expired. Review the folders again.")
              }
              let removal = try ArtifactFilesystem.removeActiveFast(
                artifact, stamp: current, progress: progress?.removal, cancelled: cancelled)
              bytes = bytes.addingClamped(removal.removedBytes)
              keptRepositories += removal.keptRepositories
              keptSpecialFiles += removal.keptSpecialFiles
              removed.insert(artifact.id)
              progress?.removed(artifact)
            } catch is CancellationError {
              throw CancellationError()
            } catch {
              failures[artifact.id] = error.localizedDescription
              progress?.failed(artifact, error.localizedDescription)
            }
          }
          return
        }

        func inspectReviewed(_ artifact: Artifact) throws -> ArtifactStamp {
          let current = try inspect(
            artifact, allowingActiveOutput: plan.allowsActiveOutput, cancelled: cancelled)
          guard let reviewed = plan.snapshots[artifact.id],
            plan.allowsActiveOutput ? reviewed.matchesLocation(current) : reviewed.matches(current)
          else {
            throw AgentServiceError.refused("Build output changed after review. Review the folders again.")
          }
          return current
        }
        // Preflight the entire reviewed selection before the first mutation.
        for artifact in plan.artifacts { _ = try inspectReviewed(artifact) }
        for artifact in plan.artifacts {
          guard Date() < plan.expiresAt else {
            throw AgentServiceError.refused("Cleanup review expired. Review remaining folders again.")
          }
          let current = try inspectReviewed(artifact)
          guard Date() < plan.expiresAt else {
            throw AgentServiceError.refused("Cleanup review expired during inspection. Review the folders again.")
          }
          if plan.allowsActiveOutput {
            bytes += try ArtifactFilesystem.removeActive(artifact, stamp: current, cancelled: cancelled)
          } else {
            bytes += try ArtifactFilesystem.remove(artifact, stamp: current, cancelled: cancelled)
          }
          removed.insert(artifact.id)
        }
      }
    } catch {
      // A concurrent write or cancellation can leave an artifact partially removed.
      // Count only completed folders; never claim the whole selection was reclaimed.
      for artifact in plan.artifacts where !removed.contains(artifact.id) {
        failures[artifact.id] =
          error is CancellationError
          ? "Cleanup cancelled. Some entries may already have been removed. Scan again."
          : error.localizedDescription
      }
    }
    return .init(
      reclaimedIDs: removed, reclaimedBytes: bytes, failures: failures,
      keptRepositories: keptRepositories, keptSpecialFiles: keptSpecialFiles)
  }
}
