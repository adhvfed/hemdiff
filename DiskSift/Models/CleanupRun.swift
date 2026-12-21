import AppKit
import Foundation

/// The sections of the main window.
enum AppDestination: String, CaseIterable, Identifiable {
    case cleanup
    case files
    case trash

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cleanup: "Clean Up"
        case .files: "Large Files"
        case .trash: "Trash"
        }
    }

    var icon: String {
        switch self {
        case .cleanup: "sparkles"
        case .files: "doc.on.doc"
        case .trash: "trash"
        }
    }
}

/// What the user checked and is asked to confirm before anything is deleted.
struct CleanupReview: Equatable {
    var artifacts: [Artifact]
    var worktrees: [Worktree] = []
    /// Leftovers in the temp folder, one entry for each kind.
    var leftovers: [LeftoverGroup] = []
    /// The files and folders that `leftovers` counts. The delete removes these and no others.
    var leftoverItems: [Leftover] = []

    /// The lines of the list in the question: one for each folder, worktree and kind of leftover.
    var count: Int { artifacts.count + worktrees.count + leftovers.count }
    var bytes: Int64 {
        artifacts.reduce(0) { $0 + $1.allocatedBytes } + worktrees.reduce(0) { $0 + $1.allocatedBytes }
            + leftovers.bytes
    }
    var isEmpty: Bool { artifacts.isEmpty && worktrees.isEmpty && leftovers.isEmpty }
}

extension [LeftoverGroup] {
    /// The files and folders in the temp folder that these entries stand for.
    var items: Int { reduce(0) { $0 + $1.items } }
    var bytes: Int64 { reduce(0) { $0 + $1.allocatedBytes } }
}

/// One folder that a cleanup could not delete, with the reason to show next to it.
struct CleanupFailure: Identifiable, Equatable {
    let id: String
    let path: String
    let message: String

    var name: String { URL(fileURLWithPath: path).lastPathComponent }
}

/// A cleanup from the moment the user confirms it until they dismiss its result.
struct CleanupRun: Equatable {
    enum Phase: Equatable { case deleting, finished }

    var phase = Phase.deleting
    let itemCount: Int
    /// The scanned size of everything in this run. Progress is measured against it.
    let expectedBytes: Int64
    var removedBytes: Int64 = 0
    var removedCount = 0
    var currentPath: String?
    var failures: [CleanupFailure] = []
    var keptRepositories = 0
    var keptSpecialFiles = 0
    /// Folders left alone because something wrote to them more recently than the minimum age.
    var leftInUse = 0
    /// Files that a build changed while its folder was deleted. They stayed.
    var leftChanged = 0
    /// Files that macOS refused to delete: locked, or owned by another user.
    var leftLocked = 0
    /// Leftovers in the temp folder that stayed, because a program with the process ID in
    /// their name runs again.
    var leftoversInUse = 0
    var wasStopped = false
    var freeBytesBefore: Int64?
    var freeBytesAfter: Int64?
    /// Seconds from the click that started the cleanup to the first freed byte.
    var startDelay: TimeInterval?

    /// 0...1. The scanned size is an estimate, so the bar never claims to be done early.
    var fraction: Double {
        guard phase == .deleting else { return 1 }
        guard expectedBytes > 0 else { return 0 }
        return min(0.99, max(0, Double(removedBytes) / Double(expectedBytes)))
    }

}

/// The moment of the click or key press that the app is handling right now, in seconds
/// since the Mac started. A cleanup measures from it how long its first delete took.
@MainActor
enum ClickTime {
    static var current: TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        // An action that no fresh event caused, such as one sent by an assistive app,
        // counts from now.
        guard let event = NSApp.currentEvent, now - event.timestamp < 1, event.timestamp <= now else { return now }
        return event.timestamp
    }
}

/// The kinds of thing the Clean Up list offers to delete.
enum CleanupCategory: String, CaseIterable, Identifiable {
    case buildOutput
    case caches
    case worktrees
    /// What exited programs left in the temp folder.
    case leftovers

    var id: String { rawValue }

    var title: String {
        switch self {
        case .buildOutput: "Build output"
        case .caches: "Caches"
        case .worktrees: "Worktrees"
        case .leftovers: "Leftovers"
        }
    }
}

extension ArtifactKind {
    var category: CleanupCategory {
        switch self {
        case .turboCache, .pytestCache, .ruffCache, .mypyCache,
             .xcodeDeviceSupport, .simulatorCache, .appCache, .packageCache: .caches
        case .rustTarget, .nodeModules, .nextBuild, .xcodeDerivedData, .swiftBuild,
             .terraformProviders, .mavenTarget, .gradleBuild: .buildOutput
        }
    }
}

/// How close the startup disk is to full.
enum DiskPressure: Equatable {
    case fine
    case low
    case critical

    init(volume: VolumeSnapshot) {
        let free = volume.availableBytes
        let fraction = volume.totalBytes > 0 ? Double(free) / Double(volume.totalBytes) : 1
        if free < 5_000_000_000 || fraction < 0.03 {
            self = .critical
        } else if free < Self.roomyFreeBytes(on: volume) {
            self = .low
        } else {
            self = .fine
        }
    }

    /// The free space from which the disk counts as fine: 20 GB, or a tenth of a larger disk.
    static func roomyFreeBytes(on volume: VolumeSnapshot) -> Int64 {
        max(20_000_000_000, (volume.totalBytes + 9) / 10)
    }
}
