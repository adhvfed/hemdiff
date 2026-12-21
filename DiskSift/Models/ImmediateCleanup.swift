import Foundation

/// What the Free Now button deletes, and in which order. Nothing is reviewed first.
///
/// Build output and caches that nothing wrote to for the minimum age are deleted, largest
/// first. A build that runs in a folder writes to it, so a minimum age of half an hour
/// leaves alone what a build or a coding agent uses right now. Worktrees are never part of it.
///
/// Leftovers in the temp folder are deleted too, at any age. The program that made them
/// has exited, so nothing writes to them or reads them.
struct ImmediateCleanup: Equatable {
    /// The folders that are deleted, largest first.
    let folders: [Artifact]
    /// The leftovers in the temp folder that are deleted, one entry for each kind.
    let leftovers: [LeftoverGroup]
    /// The files and folders that `leftovers` counts.
    let leftoverItems: [Leftover]
    /// The seconds since the last write from which a folder is deleted. 0 deletes any folder.
    let minimumAge: TimeInterval

    /// The ages the window offers, youngest first. 0 stands for any age.
    static let ages: [TimeInterval] = [
        0, 10 * 60, 30 * 60, 60 * 60, 3 * 60 * 60, 12 * 60 * 60,
        24 * 60 * 60, 3 * 24 * 60 * 60, 7 * 24 * 60 * 60, 30 * 24 * 60 * 60,
    ]
    /// Half an hour keeps what a build or an agent works with right now, and lets go of the rest.
    static let defaultAge: TimeInterval = 30 * 60

    /// `appsRunning` holds the bundle identifiers of the open apps. The cache of an open app
    /// is left alone, because the app can misbehave when its cache disappears under it.
    init(
        artifacts: [Artifact], leftovers: [LeftoverGroup] = [], leftoverItems: [Leftover] = [],
        minimumAge: TimeInterval = ImmediateCleanup.defaultAge,
        appsRunning: Set<String> = [], now: Date = Date()
    ) {
        self.minimumAge = minimumAge
        self.leftovers = leftovers
        self.leftoverItems = leftoverItems
        folders = artifacts
            .filter { !Self.belongsToOpenApp($0, appsRunning) && Self.isOldEnough($0, for: minimumAge, now: now) }
            .sorted { $0.allocatedBytes > $1.allocatedBytes }
    }

    /// True when the last write to the folder is at least `minimumAge` ago.
    /// A folder without a known date is old enough only for "any age".
    static func isOldEnough(_ artifact: Artifact, for minimumAge: TimeInterval, now: Date = Date()) -> Bool {
        guard minimumAge > 0 else { return true }
        guard let written = artifact.lastUsedAt else { return false }
        return now.timeIntervalSince(written) >= minimumAge
    }

    /// The folders in the order they are tried, with the largest one that `startsAtOnce`
    /// accepts moved to the front. Some folders need a Git process or a read of every entry
    /// before they can be deleted. With a folder in front that needs neither, the first bytes
    /// are freed without waiting for anything.
    func queue(startingWith startsAtOnce: (Artifact) -> Bool) -> [Artifact] {
        var queue = folders
        if let first = queue.firstIndex(where: startsAtOnce), first > 0 {
            queue.insert(queue.remove(at: first), at: 0)
        }
        return queue
    }

    var folderBytes: Int64 { folders.reduce(0) { $0 + $1.allocatedBytes } }

    var expectedBytes: Int64 { folderBytes + leftovers.bytes }

    var isEmpty: Bool { folders.isEmpty && leftovers.isEmpty }

    /// What each age in `ages` would delete. The window draws its age scale from this.
    static func amounts(artifacts: [Artifact], appsRunning: Set<String> = [], now: Date = Date()) -> [AgeAmount] {
        let candidates = artifacts.filter { !belongsToOpenApp($0, appsRunning) }
        return ages.map { age in
            let matching = candidates.filter { isOldEnough($0, for: age, now: now) }
            return AgeAmount(age: age, bytes: matching.reduce(0) { $0 + $1.allocatedBytes }, folders: matching.count)
        }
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

/// What Free Now deletes at one minimum age.
struct AgeAmount: Identifiable, Equatable {
    let age: TimeInterval
    let bytes: Int64
    let folders: Int
    var id: TimeInterval { age }
}

enum AgeText {
    /// "1 day", "30 minutes". For the sentence "last written to more than 1 day ago".
    static func long(_ age: TimeInterval) -> String {
        let (count, unit) = parts(age)
        let word = ["min": "minute", "h": "hour", "d": "day", "wk": "week", "mo": "month"][unit] ?? unit
        return "\(count) \(word)\(count == 1 ? "" : "s")"
    }

    /// "1 d", "30 min". For the labels under the age scale.
    static func short(_ age: TimeInterval) -> String {
        guard age > 0 else { return "Any" }
        let (count, unit) = parts(age)
        return "\(count) \(unit)"
    }

    /// "last written to more than 1 day ago", or "of any age" for 0.
    static func condition(_ age: TimeInterval) -> String {
        age > 0 ? "last written to more than \(long(age)) ago" : "of any age"
    }

    private static func parts(_ age: TimeInterval) -> (Int, String) {
        let minutes = Int(age / 60)
        if minutes < 60 { return (minutes, "min") }
        if minutes < 24 * 60 { return (minutes / 60, "h") }
        let days = minutes / (24 * 60)
        if days < 7 { return (days, "d") }
        if days < 30 { return (days / 7, "wk") }
        return (days / 30, "mo")
    }
}
