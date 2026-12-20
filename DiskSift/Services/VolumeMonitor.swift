import Combine
import Foundation

/// The free space of the startup disk as it was last read.
///
/// The disk is read every few seconds. Kept in `AppModel`, each reading would draw every
/// view of the window again, because they all watch the model. Only the views that show
/// the free space watch this object.
@MainActor
final class DiskSpace: ObservableObject {
    @Published private(set) var volume: VolumeSnapshot?

    /// The smallest change of the free space that the views animate.
    static let animatedChange: Int64 = 100_000_000

    /// The latest reading differs from the one before by `animatedChange` or more.
    ///
    /// The views roll the number and move the bar for such a change only. On a disk in use
    /// the free space changes a little with every reading, and an animation for each
    /// reading keeps the window drawing all the time.
    private(set) var changedVisibly = false

    var pressure: DiskPressure { volume.map(DiskPressure.init) ?? .fine }

    /// Takes a new reading. A reading with the same numbers as the last one changes nothing.
    func record(_ reading: VolumeSnapshot) {
        if let volume, volume.name == reading.name, volume.totalBytes == reading.totalBytes,
           volume.availableBytes == reading.availableBytes { return }
        changedVisibly = volume.map { abs($0.availableBytes - reading.availableBytes) >= Self.animatedChange } ?? false
        volume = reading
    }
}

struct VolumeMonitor: Sendable {
    /// An answer to give instead of reading the disk. Tests set it to describe a full disk.
    ///
    /// Start the app with `HEMDIFF_PRETEND_FREE_BYTES=2000000000` to see how it behaves
    /// with that much free space, without filling the disk.
    var fixed: VolumeSnapshot? = {
        guard let text = ProcessInfo.processInfo.environment["HEMDIFF_PRETEND_FREE_BYTES"],
              let free = Int64(text),
              let real = try? VolumeMonitor(fixed: nil).measure() else { return nil }
        return VolumeSnapshot(name: real.name, totalBytes: real.totalBytes, availableBytes: free, measuredAt: Date())
    }()

    /// True when the free space on screen comes from `HEMDIFF_PRETEND_FREE_BYTES`. The window
    /// says so next to the number, so nobody takes it for the real disk.
    static let isPretending = ProcessInfo.processInfo.environment["HEMDIFF_PRETEND_FREE_BYTES"] != nil

    func measure(at url: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> VolumeSnapshot {
        if let fixed { return fixed }
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: url.path)
        let total = (attributes[.systemSize] as? NSNumber)?.int64Value ?? 0
        let free = (attributes[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        let values = try? url.resourceValues(forKeys: [.volumeNameKey])

        return VolumeSnapshot(
            name: values?.volumeName ?? "Macintosh HD",
            totalBytes: total,
            availableBytes: free,
            measuredAt: Date()
        )
    }
}
