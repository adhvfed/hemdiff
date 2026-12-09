import Foundation

struct VolumeMonitor: Sendable {
    /// An answer to give instead of reading the disk. Tests set it to describe a full disk.
    var fixed: VolumeSnapshot?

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
