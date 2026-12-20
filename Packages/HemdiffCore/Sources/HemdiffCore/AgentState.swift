import Crypto
import Foundation
import HemdiffPOSIX

struct AgentConfiguration: Codable {
  var version = 1
  let hostID: String
  let machineBinding: String
  var roots: [AgentRoot] = []
  /// Seconds without a write before an agent may delete build output. Nil when the owner has
  /// not set one. Configuration files written before this field existed have no value here.
  var minimumAge: TimeInterval? = nil
}
/// A state file could not be written because the disk, or the user's disk quota, is full.
struct StateDiskFullError: LocalizedError {
  var errorDescription: String? { "Cannot durably persist state record: the disk is full" }
}

final class AgentState {
  let url: URL
  let directory: DirectoryDescriptor
  /// Writes one state file through a temporary file and a rename. Returns 0, or the errno of
  /// the step that failed. Tests replace it to make writes fail like on a full disk.
  var storeRecord: (_ name: String, _ data: Data) -> Int32
  init(url: URL) throws {
    guard !PathSafety.hasSymbolicLink(in: url) else {
      throw AgentServiceError.refused("State directory cannot contain symbolic links")
    }
    let canonical = PathSafety.physicalSystemPath(url)
    self.url = canonical
    let fd = canonical.path.withCString { hmd_private_directory($0) }
    guard fd >= 0 else {
      throw AgentServiceError.refused("State must be an owned private directory with mode 0700")
    }
    let directory = DirectoryDescriptor(ownedFD: fd)
    self.directory = directory
    storeRecord = { name, data in
      let result = data.withUnsafeBytes { bytes in
        name.withCString { hmd_write(directory.fd, $0, bytes.baseAddress, data.count) }
      }
      return result == 0 ? 0 : errno
    }
    removeAbandonedWrites()
    try createConfigurationIfMissing()
    _ = try configuration()
  }
  /// Two processes can open a new state folder at the same moment, such as two calls of one
  /// MCP session. The one that finds the lock taken waits up to two seconds, because creating
  /// the file takes only milliseconds.
  private func createConfigurationIfMissing() throws {
    let deadline = Date().addingTimeInterval(2)
    while !exists("configuration.json") {
      let fd = hmd_lock(directory.fd)
      guard fd >= 0 else {
        guard Date() < deadline else {
          throw AgentServiceError.refused(
            "Another Hemdiff operation is running, or its lock is insecure")
        }
        Thread.sleep(forTimeInterval: 0.01)
        continue
      }
      defer { _ = hmd_close(fd) }
      // Another process may have created it while this one waited for the lock.
      if !exists("configuration.json") {
        try write(
          AgentConfiguration(hostID: UUID().uuidString, machineBinding: try Self.machineBinding()),
          to: "configuration.json")
      }
    }
  }
  /// `hmd_write` writes to `.write-<pid>-<nonce>` and renames it. A process killed in between
  /// leaves that file behind. One that nobody wrote to for an hour is no write in progress.
  private func removeAbandonedWrites() {
    guard let names = try? directory.names() else { return }
    let hourAgo = Date().addingTimeInterval(-3600).timeIntervalSince1970
    for name in names where name.hasPrefix(".write-") {
      guard let node = try? directory.statIfPresent(name), node.regular,
        Double(node.mtimeSeconds) < hourAgo
      else { continue }
      _ = name.withCString { hmd_unlink(directory.fd, $0, 0) }
    }
  }
  private static func machineBinding() throws -> String {
    var buffer = [CChar](repeating: 0, count: 256)
    guard hmd_machine_id(&buffer, buffer.count) == 0 else {
      throw AgentServiceError.refused("Cannot determine stable machine identity")
    }
    let value = String(cString: buffer) + ":" + String(hmd_uid())
    return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
  }
  func locked<T>(_ work: () throws -> T) throws -> T {
    let fd = hmd_lock(directory.fd)
    guard fd >= 0 else {
      throw AgentServiceError.refused(
        "Another Hemdiff operation is running, or its lock is insecure")
    }
    defer { _ = hmd_close(fd) }
    return try work()
  }
  /// Needs no lock: `hmd_write` replaces the file by a rename, so a read sees a whole file.
  func configuration() throws -> AgentConfiguration {
    let config: AgentConfiguration = try read("configuration.json")
    guard config.version == 1, UUID(uuidString: config.hostID) != nil else {
      throw AgentServiceError.refused("Unsupported or damaged state configuration")
    }
    guard config.machineBinding == (try Self.machineBinding()) else {
      throw AgentServiceError.refused(
        "State belongs to another machine or user; initialize a new state directory")
    }
    return config
  }
  func exists(_ name: String) -> Bool { name.withCString { hmd_exists(directory.fd, $0) != 0 } }
  func read<T: Decodable>(_ name: String) throws -> T {
    var count = 0
    guard
      let pointer = name.withCString({
        hmd_read(directory.fd, $0, &count, name.hasSuffix(".plist") ? 128_000_000 : 32_000_000)
      })
    else {
      throw AgentServiceError.refused("State record missing, too large, or insecure: \(name)")
    }
    defer { hmd_free(pointer) }
    let data = Data(bytes: pointer, count: count)
    if name.hasSuffix(".plist") { return try PropertyListDecoder().decode(T.self, from: data) }
    return try JSONDecoder().decode(T.self, from: data)
  }
  func write<T: Encodable>(_ value: T, to name: String) throws {
    let data: Data
    if name.hasSuffix(".plist") {
      let encoder = PropertyListEncoder()
      encoder.outputFormat = .binary
      data = try encoder.encode(value)
    } else {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      data = try encoder.encode(value)
    }
    guard data.count <= (name.hasSuffix(".plist") ? 128_000_000 : 32_000_000) else {
      throw AgentServiceError.refused(
        "Plan is too large for this service version; select fewer artifacts")
    }
    if name.hasSuffix(".plan.plist") {
      let manifests = try directory.names().filter { $0.hasSuffix(".plan.plist") }
      let retainedBytes = try manifests.reduce(UInt64(0)) { $0 + (try directory.stat($1).size) }
      guard manifests.count < 32, retainedBytes + UInt64(data.count) <= 256_000_000 else {
        throw AgentServiceError.refused(
          "Pending plan storage is full; execute existing plans or let them expire")
      }
    }
    let failure = storeRecord(name, data)
    if failure == ENOSPC || failure == EDQUOT { throw StateDiskFullError() }
    guard failure == 0 else {
      throw AgentServiceError.refused("Cannot durably persist state record")
    }
  }
  // Receipts remain small and durable; descendant manifests are disposable after completion.
  func discardManifest(_ planID: String) throws {
    for suffix in [".plan.plist", ".started.json"] {
      let name = planID + suffix
      if exists(name), name.withCString({ hmd_unlink(directory.fd, $0, 0) }) != 0 {
        throw AgentServiceError.refused("Cannot remove completed plan manifest")
      }
    }
  }
  /// A receipt older than this is removed. Each file in the state folder makes every listing
  /// of it slower.
  static let receiptLifetime: TimeInterval = 30 * 86_400
  /// True once this object looked for old receipts. One look per object is enough.
  private var receiptsSwept = false
  /// The caller holds the state lock.
  func expirePlans(now: Date) throws {
    let names = try directory.names()
    if !receiptsSwept {
      receiptsSwept = true
      let oldest = now.addingTimeInterval(-Self.receiptLifetime).timeIntervalSince1970
      for name in names where name.hasSuffix(".receipt.json") {
        let id = String(name.dropLast(".receipt.json".count))
        guard UUID(uuidString: id) != nil, !exists(id + ".plan.plist"),
          let node = try? directory.statIfPresent(name), node.regular,
          Double(node.mtimeSeconds) < oldest
        else { continue }
        _ = name.withCString { hmd_unlink(directory.fd, $0, 0) }
      }
    }
    for name in names where name.hasSuffix(".plan.plist") {
      let id = String(name.dropLast(".plan.plist".count))
      guard UUID(uuidString: id) != nil else { continue }
      if exists(id + ".receipt.json") {
        let _: CleanupReceipt = try read(id + ".receipt.json")
        try discardManifest(id)
        continue
      }
      let stored: StoredCleanupPlan = try read(name)
      guard stored.plan.id == id else { throw AgentServiceError.refused("Plan identity mismatch") }
      if exists(id + ".started.json") {
        // On a full disk the plan and its journal stay, and a later call records the receipt.
        do { _ = try recoverInterruptedPlan(stored.plan) } catch is StateDiskFullError {}
      } else if stored.plan.expiresAt <= now {
        try discardManifest(id)
      }
    }
  }
  // Called only while holding this state's operation lock: a remaining start
  // journal therefore cannot belong to an active execution in this state.
  func recoverInterruptedPlan(_ plan: CleanupPlan) throws -> CleanupReceipt {
    try validateID(plan.id)
    let receipt = CleanupReceipt(
      planID: plan.id, hostID: plan.hostID, finishedAt: Date(),
      outcome: .interrupted, plannedArtifactIDs: plan.candidates.map(\.id), removedArtifactIDs: [],
      estimatedRemovedBytes: 0,
      failures: [
        "execution":
          "Previous execution was interrupted; inspect and prepare a new plan. No deletion was retried."
      ],
      accountingComplete: false)
    try write(receipt, to: plan.id + ".receipt.json")
    try? discardManifest(plan.id)
    return receipt
  }
  func validateID(_ id: String) throws {
    guard let parsed = UUID(uuidString: id), parsed.uuidString == id.uppercased() else {
      throw AgentServiceError.refused("Invalid identifier")
    }
  }
}
