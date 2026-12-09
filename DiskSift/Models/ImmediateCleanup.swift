import Foundation

/// What the Free Space Now button deletes, and in which order. Nothing is reviewed first.
///
/// Build output and caches that nothing wrote to for a week are all deleted, largest first.
/// When the disk is still short of room after that, newer folders follow, oldest first,
/// and only until the disk has room again. Worktrees are never part of it.
struct ImmediateCleanup: Equatable {
    /// Folders that nothing wrote to for a week. All of them are deleted.
    let unused: [Artifact]
    /// Newer folders, oldest first. They are deleted one by one while the disk is short of room.
    let recent: [Artifact]
    /// The bytes to free before the disk has room again. 0 when it has room already.
    let neededBytes: Int64
    private let unusedIDs: Set<Artifact.ID>

    static let unusedAfter: TimeInterval = 7 * 24 * 60 * 60

    /// `appsRunning` holds the bundle identifiers of the open apps. The cache of an open app
    /// is left alone, because the app can misbehave when its cache disappears under it.
    init(artifacts: [Artifact], volume: VolumeSnapshot?, appsRunning: Set<String> = [], now: Date = Date()) {
        let limit = now.addingTimeInterval(-Self.unusedAfter)
        var unused: [Artifact] = []
        var recent: [Artifact] = []
        for artifact in artifacts where !Self.belongsToOpenApp(artifact, appsRunning) {
            // A folder without a known date counts as new. It is deleted only when needed.
            if let used = artifact.lastUsedAt, used < limit {
                unused.append(artifact)
            } else {
                recent.append(artifact)
            }
        }
        unused.sort { $0.allocatedBytes > $1.allocatedBytes }
        // A tool cache needs no Git check, and that check starts a process. With one in
        // front, the first bytes are freed without waiting for anything.
        if let cache = unused.firstIndex(where: { $0.kind.isKnownContainerArtifact }), cache > 0 {
            unused.insert(unused.remove(at: cache), at: 0)
        }
        recent.sort { ($0.lastUsedAt ?? limit) < ($1.lastUsedAt ?? limit) }
        self.unused = unused
        self.recent = recent
        unusedIDs = Set(unused.map(\.id))
        neededBytes = volume.map { max(0, DiskPressure.roomyFreeBytes(on: $0) - $0.availableBytes) } ?? 0
    }

    /// Every folder that can be deleted, in the order it is tried.
    var queue: [Artifact] { unused + recent }

    /// The folders that are deleted when every folder has the size the scan measured.
    var expected: [Artifact] {
        var freed = unused.reduce(Int64(0)) { $0 + $1.allocatedBytes }
        var result = unused
        for artifact in recent {
            guard freed < neededBytes else { break }
            result.append(artifact)
            freed += artifact.allocatedBytes
        }
        return result
    }

    var expectedBytes: Int64 { expected.reduce(0) { $0 + $1.allocatedBytes } }

    var isEmpty: Bool { unused.isEmpty && (recent.isEmpty || neededBytes == 0) }

    /// True when newer folders are deleted too, because the unused ones do not free enough.
    var includesRecent: Bool { expected.count > unused.count }

    /// Asked right before each folder, with the bytes this cleanup has freed so far.
    func shouldDelete(_ artifact: Artifact, removedBytes: Int64) -> Bool {
        unusedIDs.contains(artifact.id) || removedBytes < neededBytes
    }

    private static func belongsToOpenApp(_ artifact: Artifact, _ appsRunning: Set<String>) -> Bool {
        guard artifact.kind == .appCache else { return false }
        // App caches are named after the bundle identifier: `com.example.Editor`.
        // A helper of the same app adds to it: `com.example.Editor.helper`.
        let name = artifact.url.lastPathComponent.lowercased()
        return appsRunning.contains { running in
            let running = running.lowercased()
            return running == name || running.hasPrefix(name + ".") || name.hasPrefix(running + ".")
        }
    }
}
