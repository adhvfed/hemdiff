import Foundation

/// Limits a scan to the build output that `reclaim` may delete: of a kind the owner
/// permitted in its root, of one of `kinds`, and inside `under`.
struct ScanFilter {
  /// Nil means every permitted kind.
  var kinds: Set<ArtifactKind>?
  /// Path components of a folder, starting with "/". Nil means every folder.
  var under: [String]?
}

/// Host-local artifact service. Root and permission administration belong to the local CLI,
/// never to an agent-controlled tool. All execution is serialized and journaled.
public final class AgentArtifactService {
  let state: AgentState
  let activity: any ArtifactActivityChecking
  let quietInterval: TimeInterval
  private let planLifetime: TimeInterval
  /// Total and free bytes of the volume that holds a path. Tests replace it to describe a disk.
  var measureVolume: (URL) throws -> (total: Int64, free: Int64) = DiskSpace.measureVolume
  /// The time that ages of writes are measured against. Tests move it forward, because a
  /// file's change time cannot be set into the past.
  var clock: () -> Date = { Date() }
  /// The folder of the lock that the app and every agent hold while they delete. Tests use
  /// their own.
  var cleanupLockDirectory = CleanupExecutionLock.defaultDirectory
  public init(
    stateDirectory: URL,
    activityChecker: any ArtifactActivityChecking = HostArtifactActivityChecker(),
    quietInterval: TimeInterval = 30, planLifetime: TimeInterval = 300
  ) throws {
    guard quietInterval >= 0, planLifetime > 0, planLifetime <= 3600 else {
      throw AgentServiceError.refused("Invalid cleanup timing policy")
    }
    state = try AgentState(url: stateDirectory)
    activity = activityChecker
    self.quietInterval = quietInterval
    self.planLifetime = planLifetime
  }
  public static var defaultStateDirectory: URL {
    #if os(macOS)
      FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Library/Application Support/HemdiffAgent", isDirectory: true)
    #else
      FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        ".local/state/hemdiff", isDirectory: true)
    #endif
  }
  public func status() throws -> AgentStatus {
    let config = try state.configuration()
    return AgentStatus(
      version: config.version, hostID: config.hostID, roots: config.roots,
      minimumAge: config.minimumAge)
  }
  /// The longest minimum age the owner can set: 30 days.
  public static let longestMinimumAge: TimeInterval = 30 * 86_400
  /// Sets how long build output must go without a write before an agent may delete it.
  /// Nil removes the setting. Only the owner sets this, from the command line or the app.
  public func setMinimumAge(_ seconds: TimeInterval?) throws {
    if let seconds {
      guard seconds.isFinite, (0...Self.longestMinimumAge).contains(seconds) else {
        throw AgentServiceError.refused(
          "The minimum age must be from 0 seconds to 30 days.")
      }
    }
    try state.locked {
      var config = try state.configuration()
      config.minimumAge = seconds
      try state.write(config, to: "configuration.json")
    }
  }
  /// Read access only. Mutation requires a separate explicit grant.
  @discardableResult public func configureRoot(_ url: URL) throws -> AgentRoot {
    try state.locked {
      let canonical = try ArtifactFilesystem.canonical(url)
      guard canonical.path != "/", !PathSafety.contains(stateURL, in: canonical) else {
        throw AgentServiceError.refused(
          "A scan root cannot contain agent state or be the filesystem root")
      }
      var config = try state.configuration()
      if let existing = config.roots.first(where: { $0.path == canonical.path }) { return existing }
      guard
        !config.roots.contains(where: {
          PathSafety.contains(canonical, in: URL(fileURLWithPath: $0.path))
            || PathSafety.contains(URL(fileURLWithPath: $0.path), in: canonical)
        })
      else { throw AgentServiceError.refused("Configured roots cannot overlap") }
      let root = AgentRoot(
        id: UUID().uuidString, path: canonical.path,
        identity: try ArtifactFileIdentity.capture(at: canonical), grantedKinds: [])
      config.roots.append(root)
      try state.write(config, to: "configuration.json")
      return root
    }
  }
  // Read back the descriptor path only for root-state overlap validation; injected state URL is retained below.
  private var stateURL: URL { state.url }
  public func grant(rootID: String, kinds: Set<ArtifactKind>) throws {
    try changeGrant(rootID: rootID) { $0.formUnion(kinds) }
  }
  public func revoke(rootID: String, kinds: Set<ArtifactKind>? = nil) throws {
    try changeGrant(rootID: rootID) { if let kinds { $0.subtract(kinds) } else { $0.removeAll() } }
  }
  public func removeRoot(_ rootID: String) throws {
    try state.locked {
      var config = try state.configuration()
      guard config.roots.contains(where: { $0.id == rootID }) else {
        throw AgentServiceError.refused("Unknown root")
      }
      config.roots.removeAll { $0.id == rootID }
      try state.write(config, to: "configuration.json")
    }
  }
  private func changeGrant(rootID: String, _ update: (inout Set<ArtifactKind>) -> Void) throws {
    try state.locked {
      var config = try state.configuration()
      guard let index = config.roots.firstIndex(where: { $0.id == rootID }) else {
        throw AgentServiceError.refused("Unknown root")
      }
      update(&config.roots[index].grantedKinds)
      try state.write(config, to: "configuration.json")
    }
  }
  public func inventory(cancelled: () -> Bool = { false }) throws -> ArtifactInventory {
    try inventory(config: state.configuration(), cancelled: cancelled)
  }
  func inventory(config: AgentConfiguration, filter: ScanFilter? = nil, cancelled: () -> Bool) throws
    -> ArtifactInventory
  {
    var candidates: [ArtifactCandidate] = []
    var errors: [String] = []
    var visited = 0
    let pruned = Self.prunedDirectories
    func wanted(_ kind: ArtifactKind, in root: AgentRoot) -> Bool {
      guard let filter else { return true }
      return root.grantedKinds.contains(kind) && filter.kinds?.contains(kind) != false
    }
    /// True when the folder is inside `under`.
    func inside(_ url: URL) -> Bool {
      guard let under = filter?.under else { return true }
      let parts = url.pathComponents
      return parts.count >= under.count && parts.prefix(under.count).elementsEqual(under)
    }
    /// True when the folder is inside `under`, or holds it.
    func overlaps(_ url: URL) -> Bool {
      guard let under = filter?.under else { return true }
      let parts = url.pathComponents
      let shared = min(parts.count, under.count)
      return parts.prefix(shared).elementsEqual(under.prefix(shared))
    }
    func visit(_ directory: DirectoryDescriptor, url: URL, root: AgentRoot, mountID: UInt64, depth: Int) throws {
      if cancelled() { throw CancellationError() }
      guard depth <= ArtifactFilesystem.maximumDepth else {
        throw AgentServiceError.refused("Directory nested too deeply to scan: \(url.path)")
      }
      guard try directory.stat().mountID == mountID else {
        throw AgentServiceError.refused("Mount boundary skipped: \(url.path)")
      }
      visited += 1
      let names = try directory.names()
      let nameSet = Set(names)
      var artifactFirstComponents = Set<String>()
      for kind in ArtifactKind.allCases
      where !kind.isKnownContainerArtifact
        && nameSet.contains(String(kind.folderName.split(separator: "/")[0]))
        && !nameSet.isDisjoint(with: kind.markerNames)
        && ArtifactRules.matches(kind, project: url)
      {
        let output = url.appendingPathComponent(kind.folderName, isDirectory: true)
        guard PathSafety.isDirectory(output) else { continue }
        guard wanted(kind, in: root), inside(output) else {
          // Build output that this scan does not want is neither measured nor walked.
          artifactFirstComponents.insert(String(kind.folderName.split(separator: "/")[0]))
          continue
        }
        do {
          let identity = try ArtifactFileIdentity.capture(at: output)
          let artifact = Artifact(
            kind: kind, path: output.path, projectPath: url.path, allocatedBytes: 0, createdAt: nil,
            modifiedAt: nil, fileIdentity: identity)
          let inspected = try ArtifactFilesystem.inspectInventory(artifact, cancelled: cancelled)
          let measured = Artifact(
            kind: kind, path: output.path, projectPath: url.path, allocatedBytes: inspected.bytes,
            createdAt: nil, modifiedAt: inspected.modified, fileIdentity: identity)
          candidates.append(
            ArtifactCandidate(
              id: measured.id, rootID: root.id, artifact: measured,
              evidence: inspected.evidence, authorized: root.grantedKinds.contains(kind)))
          artifactFirstComponents.insert(String(kind.folderName.split(separator: "/")[0]))
        } catch is CancellationError { throw CancellationError() } catch {
          errors.append("\(output.path): \(error.localizedDescription)")
        }
      }
      for name in names
      where !pruned.contains(name) && !ArtifactFilesystem.isVersionControlName(name)
        && !artifactFirstComponents.contains(name)
      {
        if cancelled() { throw CancellationError() }
        guard let child = try directory.statIfPresent(name) else { continue }
        if child.directory, overlaps(url.appendingPathComponent(name, isDirectory: true)) {
          do {
            let childDescriptor = try DirectoryDescriptor(parent: directory, name: name)
            try visit(
              childDescriptor,
              url: url.appendingPathComponent(name, isDirectory: true), root: root, mountID: mountID,
              depth: depth + 1)
          } catch is CancellationError { throw CancellationError() } catch {
            errors.append(error.localizedDescription)
          }
        }
      }
    }
    var wasCancelled = false
    for root in config.roots where overlaps(URL(fileURLWithPath: root.path, isDirectory: true)) {
      do {
        guard try ArtifactFileIdentity.capture(at: URL(fileURLWithPath: root.path)) == root.identity
        else {
          throw AgentServiceError.refused("Configured root changed; reconfigure it before scanning")
        }
        let descriptor = try DirectoryDescriptor(path: root.path)
        try visit(
          descriptor,
          url: URL(fileURLWithPath: root.path), root: root, mountID: descriptor.stat().mountID, depth: 0)
      } catch is CancellationError {
        wasCancelled = true
        break
      } catch { errors.append(error.localizedDescription) }
    }
    return ArtifactInventory(
      hostID: config.hostID,
      candidates: candidates.sorted { $0.artifact.allocatedBytes > $1.artifact.allocatedBytes },
      directoriesVisited: visited, errors: errors, cancelled: wasCancelled)
  }
  public func prepare(candidateIDs: [String], cancelled: () -> Bool = { false }) throws
    -> CleanupPlan
  {
    let prepared = try prepare(
      candidateIDs: candidateIDs, requestedAge: 0, activity: activity, cancelled: cancelled)
    guard prepared.stored else {
      throw AgentServiceError.refused(
        "Since the disk is full, Hemdiff cannot store the plan. hemdiff reclaim, or the "
          + "reclaim_space tool over MCP, deletes build output without a stored plan.")
    }
    return prepared.record.plan
  }
  /// Prepares a plan whose write check uses the largest of `requestedAge`, the service's quiet
  /// interval and the owner's minimum age. `stored` is false when the disk was too full to
  /// store the plan. Every other failure to store it throws.
  func prepare(
    candidateIDs: [String], requestedAge: TimeInterval, activity: any ArtifactActivityChecking,
    cancelled: () -> Bool
  ) throws -> (record: StoredCleanupPlan, stored: Bool) {
    try state.locked {
      let (plan, snapshots) = try inspectForPlan(
        candidateIDs: candidateIDs, requestedAge: requestedAge, activity: activity,
        cancelled: cancelled)
      let record = StoredCleanupPlan(plan: plan, snapshots: snapshots)
      do {
        try state.write(record, to: plan.id + ".plan.plist")
      } catch is StateDiskFullError {
        return (record, false)
      }
      return (record, true)
    }
  }
  /// Runs every check of `prepare` and returns the plan without storing it.
  /// The caller holds the state lock.
  func inspectForPlan(
    candidateIDs: [String], requestedAge: TimeInterval, activity: any ArtifactActivityChecking,
    cancelled: () -> Bool
  ) throws -> (CleanupPlan, [String: ArtifactStamp]) {
    guard !candidateIDs.isEmpty, Set(candidateIDs).count == candidateIDs.count else {
      throw AgentServiceError.refused("Select distinct artifact IDs")
    }
    let config = try state.configuration()
    try state.expirePlans(now: Date())
    let selected = try candidateIDs.map {
      try resolveCandidate($0, configuration: config, cancelled: cancelled)
    }
    guard Set(selected.map { $0.artifact.path }).count == selected.count else {
      throw AgentServiceError.refused("Select each artifact path once")
    }
    let requiredAge = max(quietInterval, requestedAge, config.minimumAge ?? 0)
    var snapshots: [String: ArtifactStamp] = [:]
    for candidate in selected {
      try authorize(candidate, configuration: config)
      try checkActivity(candidate.artifact, activity: activity, cancelled: cancelled)
      try HostCommand.refuseTracked(candidate.artifact, cancelled: cancelled)
      snapshots[candidate.id] = try ArtifactFilesystem.snapshot(
        candidate.artifact, quietInterval: requiredAge, now: clock(), cancelled: cancelled,
        recentWriteRefusal: recentWriteRefusal(
          requiredAge: requiredAge, minimumAge: config.minimumAge))
    }
    // Hardlink metadata changes across artifacts during unlink. Keep those operations
    // separate so every artifact is fully revalidated before any mutation begins.
    var ownersByInode: [String: String] = [:]
    for (candidateID, snapshot) in snapshots {
      for node in snapshot.nodes.values where node.regular && node.links > 1 {
        let inode = "\(node.device):\(node.inode)"
        if let owner = ownersByInode[inode], owner != candidateID {
          throw AgentServiceError.refused(
            "Selected artifacts share hardlinks; prepare and clean them one at a time")
        }
        ownersByInode[inode] = candidateID
      }
    }
    let now = Date()
    let plan = CleanupPlan(
      id: UUID().uuidString, hostID: config.hostID, createdAt: now,
      expiresAt: now.addingTimeInterval(planLifetime), candidates: selected,
      estimatedBytes: selected.reduce(0) { $0 + $1.artifact.allocatedBytes },
      quietInterval: requiredAge)
    return (plan, snapshots)
  }
  public func execute(planID: String, expectedHostID: String, cancelled: () -> Bool = { false })
    throws -> CleanupReceipt
  {
    try execute(
      planID: planID, expectedHostID: expectedHostID, activity: activity, cancelled: cancelled)
  }
  func execute(
    planID: String, expectedHostID: String, activity: any ArtifactActivityChecking,
    cancelled: () -> Bool
  ) throws -> CleanupReceipt {
    try state.validateID(planID)
    return try CleanupExecutionLock.withLock(at: cleanupLockDirectory) {
      try state.locked {
        let config = try state.configuration()
        guard expectedHostID == config.hostID else {
          throw AgentServiceError.refused("Plan belongs to another host")
        }
        if state.exists(planID + ".receipt.json") {
          return try state.read(planID + ".receipt.json")
        }
        let record: StoredCleanupPlan = try state.read(planID + ".plan.plist")
        guard record.plan.hostID == config.hostID, record.plan.id == planID else {
          throw AgentServiceError.refused("Plan identity mismatch")
        }
        if state.exists(planID + ".started.json") {
          return try state.recoverInterruptedPlan(record.plan)
        }
        return try delete(
          record, configuration: config, planIsStored: true, activity: activity,
          cancelled: cancelled)
      }
    }
  }
  /// Deletes the folders of a plan that the disk was too full to store, with every check of
  /// `execute`. Only `reclaim` calls it.
  func executeUnstored(
    _ record: StoredCleanupPlan, activity: any ArtifactActivityChecking, cancelled: () -> Bool
  ) throws -> CleanupReceipt {
    try CleanupExecutionLock.withLock(at: cleanupLockDirectory) {
      try state.locked {
        let config = try state.configuration()
        guard record.plan.hostID == config.hostID else {
          throw AgentServiceError.refused("Plan belongs to another host")
        }
        return try delete(
          record, configuration: config, planIsStored: false, activity: activity,
          cancelled: cancelled)
      }
    }
  }
  /// Checks every folder of the plan again, then deletes them one by one and records the
  /// receipt. The caller holds the cleanup lock and the state lock.
  ///
  /// When the plan is not stored, the disk was full. No start journal is written then,
  /// because only a stored plan can be recovered from one. The receipt is written if there
  /// is space again, and the delete counts without it.
  private func delete(
    _ record: StoredCleanupPlan, configuration config: AgentConfiguration, planIsStored: Bool,
    activity: any ArtifactActivityChecking, cancelled: () -> Bool
  ) throws -> CleanupReceipt {
    let plan = record.plan
    let planID = plan.id
    guard plan.expiresAt > Date() else {
      throw AgentServiceError.refused("Cleanup plan expired")
    }
    func revalidate(_ candidate: ArtifactCandidate) throws -> ArtifactStamp {
      if cancelled() { throw CancellationError() }
      try authorize(candidate, configuration: config)
      try ArtifactReclaimer().validate(candidate.artifact)
      try HostCommand.refuseTracked(candidate.artifact, cancelled: cancelled)
      try checkActivity(candidate.artifact, activity: activity, cancelled: cancelled)
      guard let stamp = record.snapshots[candidate.id] else {
        throw AgentServiceError.refused("Plan has no snapshot")
      }
      let requiredAge = max(quietInterval, plan.quietInterval, config.minimumAge ?? 0)
      let current = try ArtifactFilesystem.snapshot(
        candidate.artifact, quietInterval: requiredAge, now: clock(),
        cancelled: cancelled,
        recentWriteRefusal: recentWriteRefusal(
          requiredAge: requiredAge, minimumAge: config.minimumAge))
      guard current.matches(stamp) else {
        throw AgentServiceError.refused("Artifact or project evidence changed since planning")
      }
      return stamp
    }
    var checked: [String: ArtifactStamp] = [:]
    for candidate in plan.candidates { checked[candidate.id] = try revalidate(candidate) }
    guard plan.expiresAt > Date() else {
      throw AgentServiceError.refused("Cleanup plan expired during inspection")
    }
    if planIsStored {
      try state.write(["planID": planID, "hostID": config.hostID], to: planID + ".started.json")
    }
    var removed: [String] = []
    var failures: [String: String] = [:]
    var bytes: Int64 = 0
    for candidate in plan.candidates {
      do {
        if cancelled() { throw CancellationError() }
        // With several folders, deleting the ones before this one takes time, so it is checked
        // again. A single folder was checked a moment ago.
        let stamp: ArtifactStamp
        if plan.candidates.count == 1, let first = checked[candidate.id] {
          stamp = first
        } else {
          stamp = try revalidate(candidate)
        }
        guard plan.expiresAt > Date() else {
          throw AgentServiceError.refused("Cleanup plan expired during inspection")
        }
        _ = try ArtifactFilesystem.remove(
          candidate.artifact, stamp: stamp, cancelled: cancelled)
        removed.append(candidate.id)
        bytes += candidate.artifact.allocatedBytes
      } catch {
        failures[candidate.id] = "Cleanup may be partial: " + error.localizedDescription
        break
      }
    }
    let receipt = CleanupReceipt(
      planID: planID, hostID: config.hostID, finishedAt: Date(),
      outcome: failures.isEmpty ? .completed : .partial,
      plannedArtifactIDs: plan.candidates.map(\.id), removedArtifactIDs: removed,
      estimatedRemovedBytes: bytes, failures: failures, accountingComplete: failures.isEmpty)
    do {
      try state.write(receipt, to: planID + ".receipt.json")
    } catch is StateDiskFullError where !planIsStored {}
    try? state.discardManifest(planID)
    return receipt
  }
  public func receipt(planID: String) throws -> CleanupReceipt {
    try state.validateID(planID)
    return try state.locked {
      if state.exists(planID + ".receipt.json") { return try state.read(planID + ".receipt.json") }
      let config = try state.configuration()
      let stored: StoredCleanupPlan = try state.read(planID + ".plan.plist")
      guard stored.plan.id == planID, stored.plan.hostID == config.hostID,
        state.exists(planID + ".started.json")
      else {
        throw AgentServiceError.refused("No execution receipt exists for this plan")
      }
      return try state.recoverInterruptedPlan(stored.plan)
    }
  }
  private static let prunedDirectories: Set<String> = [
    ".git", "node_modules", "target", ".next", ".build", ".terraform", ".turbo", ".venv", "venv",
    ".pytest_cache", ".ruff_cache", ".mypy_cache",
  ]

  // IDs are selectors, never authority. Resolve only an exact rule-derived path inside
  // a configured root, then perform the same evidence and traversal checks as inventory.
  private func resolveCandidate(
    _ id: String, configuration: AgentConfiguration,
    cancelled: () -> Bool
  ) throws -> ArtifactCandidate {
    if cancelled() { throw CancellationError() }
    let parts = id.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2, let kind = ArtifactKind(rawValue: String(parts[0])),
      !kind.isKnownContainerArtifact, parts[1].hasPrefix("/")
    else {
      throw AgentServiceError.refused("Invalid artifact ID")
    }
    let selectedURL = URL(fileURLWithPath: String(parts[1])).standardizedFileURL
    guard selectedURL.path == String(parts[1]) else {
      throw AgentServiceError.refused("Noncanonical artifact path")
    }
    let output = PathSafety.physicalSystemPath(selectedURL)
    var project = output
    for _ in kind.folderName.split(separator: "/") { project.deleteLastPathComponent() }
    guard project.appendingPathComponent(kind.folderName).path == output.path,
      let root = configuration.roots.first(where: {
        PathSafety.contains(project, in: URL(fileURLWithPath: $0.path))
      }),
      try ArtifactFileIdentity.capture(at: URL(fileURLWithPath: root.path)) == root.identity
    else {
      throw AgentServiceError.refused("Artifact is outside configured roots or its root changed")
    }
    let rootDescriptor = try DirectoryDescriptor(path: root.path)
    let mount = try rootDescriptor.stat().mountID
    var cursor = project
    while cursor.path != root.path {
      if cancelled() { throw CancellationError() }
      guard !Self.prunedDirectories.contains(cursor.lastPathComponent),
        !ArtifactFilesystem.isVersionControlName(cursor.lastPathComponent),
        try DirectoryDescriptor(path: cursor.path).stat().mountID == mount
      else {
        throw AgentServiceError.refused(
          "Artifact is nested in an excluded directory or another mount")
      }
      let parent = cursor.deletingLastPathComponent()
      for ancestorKind in ArtifactKind.allCases where !ancestorKind.isKnownContainerArtifact {
        let ancestorOutput = parent.appendingPathComponent(ancestorKind.folderName)
        if PathSafety.contains(project, in: ancestorOutput),
          ArtifactRules.matches(ancestorKind, project: parent)
        {
          throw AgentServiceError.refused("Select the enclosing artifact instead")
        }
      }
      cursor = parent
    }
    let identity = try ArtifactFileIdentity.capture(at: output)
    let artifact = Artifact(
      kind: kind, path: output.path, projectPath: project.path,
      allocatedBytes: 0, createdAt: nil, modifiedAt: nil, fileIdentity: identity)
    try ArtifactReclaimer().validate(artifact)
    let stamp = try ArtifactFilesystem.snapshot(
      artifact, quietInterval: 0, now: clock(), cancelled: cancelled)
    let measured = Artifact(
      kind: kind, path: output.path, projectPath: project.path,
      allocatedBytes: Self.freedBytes(Array(stamp.nodes.values)),
      createdAt: nil, modifiedAt: stamp.nodes.values.map(\.modified).max(), fileIdentity: identity)
    return ArtifactCandidate(
      id: measured.id, rootID: root.id, artifact: measured,
      evidence: stamp.markers.keys.sorted(), authorized: root.grantedKinds.contains(kind))
  }

  /// The bytes a delete of these nodes frees. A file with several names inside the folder
  /// counts once. A file with a name outside the folder, like a package in a pnpm store,
  /// stays on disk and counts zero.
  static func freedBytes(_ nodes: [NodeStamp]) -> Int64 {
    struct Inode: Hashable { let device: UInt64, inode: UInt64 }
    var total: Int64 = 0
    var names: [Inode: (node: NodeStamp, count: UInt32)] = [:]
    for node in nodes {
      // A folder's link count holds its subfolders, not other names.
      if node.directory || node.links <= 1 {
        total = total.addingClamped(node.allocatedBytes)
      } else {
        names[Inode(device: node.device, inode: node.inode), default: (node, 0)].count += 1
      }
    }
    for (node, count) in names.values where count >= node.links {
      total = total.addingClamped(node.allocatedBytes)
    }
    return total
  }

  private func authorize(_ candidate: ArtifactCandidate, configuration: AgentConfiguration) throws {
    guard let root = configuration.roots.first(where: { $0.id == candidate.rootID }),
      root.grantedKinds.contains(candidate.artifact.kind),
      (try? ArtifactFileIdentity.capture(at: URL(fileURLWithPath: root.path))) == root.identity,
      PathSafety.contains(candidate.artifact.projectURL, in: URL(fileURLWithPath: root.path)),
      !candidate.artifact.kind.isKnownContainerArtifact
    else { throw AgentServiceError.refused("No current cleanup permission for this artifact") }
  }
  /// The refusal for build output with a write newer than `requiredAge`.
  private func recentWriteRefusal(requiredAge: TimeInterval, minimumAge: TimeInterval?)
    -> (TimeInterval) -> String
  {
    { age in
      var text =
        "Something wrote to this build output \(RecentWrites.ageText(age)) ago. "
        + "Cleanup needs \(RecentWrites.ageText(requiredAge)) without a write."
      if let minimumAge, minimumAge > 0 {
        text += " The owner of this machine set the minimum age to \(RecentWrites.ageText(minimumAge))."
      }
      return text
    }
  }
  private func checkActivity(
    _ artifact: Artifact, activity: any ArtifactActivityChecking, cancelled: () -> Bool
  ) throws {
    let assessment = try activity.assess(
      project: artifact.projectURL, artifact: artifact.url, cancelled: cancelled)
    guard assessment.state == .noDetectedActivity else {
      throw AgentServiceError.refused(assessment.detail)
    }
  }
}
