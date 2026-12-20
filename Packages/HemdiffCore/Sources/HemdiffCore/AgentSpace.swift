import Foundation

/// How full the disk that holds a path is.
public struct DiskSpace: Codable, Sendable, Equatable {
  /// The same three levels as the app. A disk is `critical` below 5 GB free or below 3 percent
  /// free. It is `low` below 20 GB free or below a tenth of the disk.
  public enum Pressure: String, Codable, Sendable { case fine, low, critical }
  public let path: String
  public let totalBytes: Int64
  public let freeBytes: Int64
  public let freeFraction: Double
  public let pressure: Pressure

  public init(path: String, totalBytes: Int64, freeBytes: Int64) {
    self.path = path
    self.totalBytes = totalBytes
    self.freeBytes = freeBytes
    let fraction = totalBytes > 0 ? Double(freeBytes) / Double(totalBytes) : 1
    freeFraction = fraction
    if freeBytes < 5_000_000_000 || fraction < 0.03 {
      pressure = .critical
    } else if freeBytes < max(20_000_000_000, (totalBytes + 9) / 10) {
      pressure = .low
    } else {
      pressure = .fine
    }
  }

  static func measureVolume(_ url: URL) throws -> (total: Int64, free: Int64) {
    let attributes: [FileAttributeKey: Any]
    do {
      attributes = try FileManager.default.attributesOfFileSystem(forPath: url.path)
    } catch {
      throw AgentServiceError.refused(
        "Hemdiff cannot read the disk size at \(url.path). Check that the path exists.")
    }
    let total = (attributes[.systemSize] as? NSNumber)?.int64Value ?? 0
    let free = (attributes[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    return (total, free)
  }
}

/// How much build output an agent may delete, in total and by the age of its last write.
public struct ReclaimableSpace: Codable, Sendable {
  /// The build output whose last write is at least `olderThan` seconds ago.
  public struct AgeRow: Codable, Sendable, Equatable {
    public let olderThan: TimeInterval
    public let bytes: Int64
    public let folders: Int
    /// Part of `deletableBytes`, from 0 to 1.
    public let fractionOfDeletable: Double
    /// Part of the whole disk, from 0 to 1.
    public let fractionOfDisk: Double
    /// True when this age is below the owner's minimum age. A cleanup asked for at this age
    /// uses the owner's minimum age instead.
    public let belowMinimumAge: Bool
  }
  public let hostID: String
  public let disk: DiskSpace
  public let minimumAge: TimeInterval?
  /// Build output that the configured permissions allow an agent to delete.
  public let deletableBytes: Int64
  public let deletableFolders: Int
  /// Build output that Hemdiff found but has no permission to delete.
  public let unauthorizedBytes: Int64
  public let unauthorizedFolders: Int
  public let ages: [AgeRow]
  /// Folders the scan could not read. `hemdiff inventory` lists them.
  public let scanErrors: Int

  private enum CodingKeys: String, CodingKey {
    case hostID, disk, minimumAge, deletableBytes, deletableFolders, unauthorizedBytes
    case unauthorizedFolders, ages, scanErrors
  }
  /// Writes an unset minimum age as `null`, like `AgentStatus`.
  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(hostID, forKey: .hostID)
    try container.encode(disk, forKey: .disk)
    try container.encode(minimumAge, forKey: .minimumAge)
    try container.encode(deletableBytes, forKey: .deletableBytes)
    try container.encode(deletableFolders, forKey: .deletableFolders)
    try container.encode(unauthorizedBytes, forKey: .unauthorizedBytes)
    try container.encode(unauthorizedFolders, forKey: .unauthorizedFolders)
    try container.encode(ages, forKey: .ages)
    try container.encode(scanErrors, forKey: .scanErrors)
  }

  /// 10 minutes, 30 minutes, 1, 3 and 12 hours, 1, 3, 7 and 30 days.
  public static let standardAges: [TimeInterval] = [
    600, 1_800, 3_600, 10_800, 43_200, 86_400, 259_200, 604_800, 2_592_000,
  ]
}

/// A cleanup of all permitted build output that nothing wrote to for a while.
public struct ReclaimRequest: Sendable, Equatable {
  /// Seconds since the last write. At least 60.
  public var olderThan: TimeInterval
  /// Stop when the disk has this many free bytes.
  public var untilFreeBytes: Int64?
  /// Only these kinds. Nil means every permitted kind.
  public var kinds: Set<ArtifactKind>?
  /// Only build output inside this folder.
  public var under: URL?
  /// Check everything, but delete nothing and store no plan.
  public var dryRun: Bool

  public init(
    olderThan: TimeInterval, untilFreeBytes: Int64? = nil, kinds: Set<ArtifactKind>? = nil,
    under: URL? = nil, dryRun: Bool = false
  ) {
    self.olderThan = olderThan
    self.untilFreeBytes = untilFreeBytes
    self.kinds = kinds
    self.under = under
    self.dryRun = dryRun
  }
}

/// What a `reclaim` call removed and what it left alone.
public struct ReclaimReport: Codable, Sendable {
  public enum StopReason: String, Codable, Sendable {
    /// Every folder that matched was removed or skipped.
    case finished
    /// The disk reached `untilFreeBytes`.
    case targetReached
    /// The caller cancelled. The folders in `removed` are gone.
    case cancelled
  }
  public struct RemovedFolder: Codable, Sendable, Equatable {
    public let path: String
    public let kind: ArtifactKind
    public let bytes: Int64
    public let lastWritten: Date?
  }
  public struct SkippedFolder: Codable, Sendable, Equatable {
    public let path: String
    public let reason: String
  }
  public let hostID: String
  /// The age used: the largest of the age asked for, the owner's minimum age and the
  /// service's quiet interval.
  public let olderThan: TimeInterval
  public let dryRun: Bool
  public let freeBytesBefore: Int64
  /// In a dry run, the free space measured at the end. Nothing was deleted.
  public let freeBytesAfter: Int64
  /// In a dry run, the folders that would be removed.
  public let removed: [RemovedFolder]
  public let skipped: [SkippedFolder]
  public let estimatedRemovedBytes: Int64
  public let stopReason: StopReason
}

extension AgentArtifactService {
  /// The size and free space of the disk that holds `url`, or the home folder.
  public func diskSpace(at url: URL? = nil) throws -> DiskSpace {
    let target = url ?? FileManager.default.homeDirectoryForCurrentUser
    let volume = try measureVolume(target)
    return DiskSpace(path: target.path, totalBytes: volume.total, freeBytes: volume.free)
  }

  /// Scans once and counts the build output that an agent may delete, by age of the last write.
  /// `olderThan` adds one row to the standard ages.
  public func reclaimable(olderThan: TimeInterval? = nil, cancelled: () -> Bool = { false })
    throws -> ReclaimableSpace
  {
    if let olderThan {
      guard olderThan.isFinite, olderThan >= 0 else {
        throw AgentServiceError.refused("The age must be zero or more seconds.")
      }
    }
    let config = try state.configuration()
    let inventory = try inventory(config: config, cancelled: cancelled)
    if inventory.cancelled { throw CancellationError() }
    let disk = try diskSpace()
    let deletable = inventory.candidates.filter(\.authorized)
    let unauthorized = inventory.candidates.filter { !$0.authorized }
    let deletableBytes = deletable.reduce(Int64(0)) { $0.addingClamped($1.artifact.allocatedBytes) }
    let now = clock()
    let ages = Set(ReclaimableSpace.standardAges + (olderThan.map { [$0] } ?? [])).sorted()
    let rows = ages.map { age -> ReclaimableSpace.AgeRow in
      let matching = deletable.filter { candidate in
        guard let written = candidate.artifact.modifiedAt else { return false }
        return now.timeIntervalSince(written) >= age
      }
      let bytes = matching.reduce(Int64(0)) { $0.addingClamped($1.artifact.allocatedBytes) }
      return .init(
        olderThan: age, bytes: bytes, folders: matching.count,
        fractionOfDeletable: deletableBytes > 0 ? Double(bytes) / Double(deletableBytes) : 0,
        fractionOfDisk: disk.totalBytes > 0 ? Double(bytes) / Double(disk.totalBytes) : 0,
        belowMinimumAge: age < (config.minimumAge ?? 0))
    }
    return ReclaimableSpace(
      hostID: config.hostID, disk: disk, minimumAge: config.minimumAge,
      deletableBytes: deletableBytes, deletableFolders: deletable.count,
      unauthorizedBytes: unauthorized.reduce(Int64(0)) {
        $0.addingClamped($1.artifact.allocatedBytes)
      },
      unauthorizedFolders: unauthorized.count, ages: rows, scanErrors: inventory.errors.count)
  }

  /// Deletes permitted build output that nothing wrote to for `request.olderThan` seconds,
  /// oldest first. Each folder goes through every check of `prepare` and `execute`, one plan per
  /// folder. A refused folder is reported in `skipped`, and the next folder is tried.
  ///
  /// On a full disk the plan of a folder cannot be stored. The folder is then checked and
  /// deleted from the plan in memory, because deleting is the way out of a full disk.
  public func reclaim(_ request: ReclaimRequest, cancelled: () -> Bool = { false }) throws
    -> ReclaimReport
  {
    guard request.olderThan.isFinite, request.olderThan >= 60 else {
      throw AgentServiceError.refused("The age must be at least one minute.")
    }
    if let target = request.untilFreeBytes, target < 0 {
      throw AgentServiceError.refused("The free space to reach cannot be negative.")
    }
    let under = request.under.map { PathSafety.physicalSystemPath($0).pathComponents }
    if let under, under.first != "/" {
      throw AgentServiceError.refused("The folder to clean inside must be an absolute path.")
    }
    // The app holds the cleanup lock for its whole delete. Scanning and checking folders that
    // cannot be deleted until then would only cost time.
    if !request.dryRun { try refuseWhileAnotherCleanupRuns() }
    let config = try state.configuration()
    let age = max(request.olderThan, config.minimumAge ?? 0, quietInterval)
    let inventory = try inventory(
      config: config, filter: ScanFilter(kinds: request.kinds, under: under), cancelled: cancelled)
    // Free space is measured on the disk of `under`, or else of the home folder.
    let measuredAt = request.under ?? FileManager.default.homeDirectoryForCurrentUser
    let freeBefore = try measureVolume(measuredAt).free
    func report(
      _ removed: [ReclaimReport.RemovedFolder], _ skipped: [ReclaimReport.SkippedFolder],
      _ stop: ReclaimReport.StopReason
    ) throws -> ReclaimReport {
      ReclaimReport(
        hostID: config.hostID, olderThan: age, dryRun: request.dryRun,
        freeBytesBefore: freeBefore, freeBytesAfter: try measureVolume(measuredAt).free,
        removed: removed, skipped: skipped,
        estimatedRemovedBytes: removed.reduce(Int64(0)) { $0.addingClamped($1.bytes) },
        stopReason: stop)
    }
    if inventory.cancelled { return try report([], [], .cancelled) }

    let now = clock()
    // The scan measured only permitted kinds that were asked for, inside `under`.
    let eligible = inventory.candidates.filter { candidate in
      guard candidate.authorized, let written = candidate.artifact.modifiedAt else { return false }
      return now.timeIntervalSince(written) >= age
    }.sorted {
      ($0.artifact.modifiedAt!, $0.artifact.path) < ($1.artifact.modifiedAt!, $1.artifact.path)
    }

    var removed: [ReclaimReport.RemovedFolder] = []
    var skipped: [ReclaimReport.SkippedFolder] = []
    var estimated: Int64 = 0
    func targetReached() throws -> Bool {
      guard let target = request.untilFreeBytes else { return false }
      if freeBefore.addingClamped(estimated) >= target { return true }
      if request.dryRun { return false }
      return try measureVolume(measuredAt).free >= target
    }
    for candidate in eligible {
      if cancelled() { return try report(removed, skipped, .cancelled) }
      if try targetReached() { return try report(removed, skipped, .targetReached) }
      // One open-files check per folder: `prepare` and `execute` reuse it for a few seconds.
      let activity = ReusedActivityCheck(self.activity)
      do {
        let bytes: Int64
        if request.dryRun {
          let (plan, _) = try state.locked {
            try inspectForPlan(
              candidateIDs: [candidate.id], requestedAge: age, activity: activity,
              cancelled: cancelled)
          }
          bytes = plan.estimatedBytes
        } else {
          try refuseWhileAnotherCleanupRuns()
          let prepared = try prepare(
            candidateIDs: [candidate.id], requestedAge: age, activity: activity,
            cancelled: cancelled)
          let plan = prepared.record.plan
          let receipt: CleanupReceipt
          if prepared.stored {
            do {
              receipt = try execute(
                planID: plan.id, expectedHostID: plan.hostID, activity: activity,
                cancelled: cancelled)
            } catch {
              try? discardUnstartedPlan(plan.id)
              throw error
            }
          } else {
            // The disk is too full to store the plan. Deleting is the way out of that.
            receipt = try executeUnstored(prepared.record, activity: activity, cancelled: cancelled)
          }
          guard receipt.outcome == .completed else {
            var reason = receipt.failures.values.sorted().joined(separator: " ")
            if prepared.stored { reason += " The receipt of plan \(plan.id) has the details." }
            skipped.append(.init(path: candidate.artifact.path, reason: reason))
            continue
          }
          bytes = receipt.estimatedRemovedBytes
        }
        estimated = estimated.addingClamped(bytes)
        removed.append(
          .init(
            path: candidate.artifact.path, kind: candidate.artifact.kind, bytes: bytes,
            lastWritten: candidate.artifact.modifiedAt))
      } catch is CancellationError {
        return try report(removed, skipped, .cancelled)
      } catch {
        if cancelled() { return try report(removed, skipped, .cancelled) }
        skipped.append(.init(path: candidate.artifact.path, reason: error.localizedDescription))
      }
    }
    if cancelled() { return try report(removed, skipped, .cancelled) }
    return try report(removed, skipped, try targetReached() ? .targetReached : .finished)
  }

  /// Takes the cleanup lock and lets it go at once. Throws while the app or another agent
  /// holds it to delete.
  private func refuseWhileAnotherCleanupRuns() throws {
    try CleanupExecutionLock.withLock(at: cleanupLockDirectory) {}
  }

  /// Removes a stored plan that `execute` refused before it started deleting, so a long
  /// `reclaim` does not fill the plan storage.
  private func discardUnstartedPlan(_ planID: String) throws {
    try state.locked {
      guard !state.exists(planID + ".started.json"), !state.exists(planID + ".receipt.json")
      else { return }
      try state.discardManifest(planID)
    }
  }
}

/// Wraps an activity check for one folder. An answer of "no activity" is reused for
/// `lifetime` seconds, so `prepare` and `execute` of one folder list open files once.
/// Busy and unknown answers are never reused.
final class ReusedActivityCheck: ArtifactActivityChecking, @unchecked Sendable {
  private let base: any ArtifactActivityChecking
  private let lifetime: TimeInterval
  private let lock = NSLock()
  private var idleSince: [String: Date] = [:]

  init(_ base: any ArtifactActivityChecking, lifetime: TimeInterval = 10) {
    self.base = base
    self.lifetime = lifetime
  }
  func assess(project: URL, artifact: URL) throws -> ActivityAssessment {
    try assess(project: project, artifact: artifact, cancelled: { false })
  }
  func assess(project: URL, artifact: URL, cancelled: () -> Bool) throws -> ActivityAssessment {
    if cancelled() { throw CancellationError() }
    let key = project.path + "\u{0}" + artifact.path
    let started = Date()
    let known = lock.withLock { idleSince[key] }
    if let known, started.timeIntervalSince(known) <= lifetime {
      return .init(
        state: .noDetectedActivity,
        detail: "No open build output detected; future activity is not excluded")
    }
    let result = try base.assess(project: project, artifact: artifact, cancelled: cancelled)
    lock.withLock {
      if result.state == .noDetectedActivity { idleSince[key] = started } else { idleSince[key] = nil }
    }
    return result
  }
}
