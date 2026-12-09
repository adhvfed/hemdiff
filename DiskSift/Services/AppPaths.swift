import Foundation

/// Where Hemdiff keeps its scan cache.
enum AppPaths {
    /// Set `HEMDIFF_SUPPORT_DIR` to run a second copy of the app, or a test, without
    /// touching the installed app's cache.
    static let support: URL = {
        if let override = ProcessInfo.processInfo.environment["HEMDIFF_SUPPORT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        }
        if isRunningTests {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("HemdiffTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("DiskSift", isDirectory: true)
    }()

    static var snapshot: URL { support.appendingPathComponent("snapshot.json", isDirectory: false) }
    static var indexes: URL { support.appendingPathComponent("Indexes", isDirectory: true) }

    /// The unit tests run inside the app. They must not read or write the user's cache.
    static let isRunningTests: Bool =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil

    /// Deletes file indexes that no scan result points at.
    ///
    /// Each scan writes a new index and the previous one is removed when the scan is saved.
    /// An index is left behind when the app quits mid-scan or a save fails. A young file may
    /// belong to a scan that is still running, so only older files are removed.
    @discardableResult
    static func removeOrphanedIndexes(
        keeping referenced: String?,
        in directory: URL = indexes,
        olderThan age: TimeInterval = 10 * 60,
        now: Date = Date()
    ) -> Int64 {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return 0 }
        let kept = referenced.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        var freed: Int64 = 0
        for file in files {
            let name = file.lastPathComponent
            guard name.hasSuffix(".sqlite") || name.hasSuffix(".sqlite-journal") else { continue }
            let owner = name.hasSuffix("-journal") ? String(file.path.dropLast("-journal".count)) : file.path
            guard URL(fileURLWithPath: owner).standardizedFileURL.path != kept,
                  let values = try? file.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) >= age else { continue }
            if (try? FileManager.default.removeItem(at: file)) != nil {
                freed += Int64(values.totalFileAllocatedSize ?? 0)
            }
        }
        return freed
    }
}
