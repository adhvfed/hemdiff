import Foundation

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
