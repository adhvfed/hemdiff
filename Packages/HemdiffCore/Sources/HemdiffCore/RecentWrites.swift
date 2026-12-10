import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Thrown for a folder that something wrote to less than the minimum age ago.
public struct RecentlyWritten: Error, LocalizedError, Equatable {
  /// The newest write found in the folder.
  public let writtenAt: Date
  /// The seconds from that write to the check.
  public let age: TimeInterval
  public var errorDescription: String? {
    "Something wrote to this folder \(RecentWrites.ageText(age)) ago, so it was left alone"
  }
}

/// Finds out whether a folder was written to a short time ago. A build that runs in a folder
/// writes to it, so a folder with a recent write is in use.
public enum RecentWrites {
  /// The newest write among the folder and its entries down to `depth` levels, reading at most
  /// `entryLimit` entries. It takes a few milliseconds, where reading a whole build folder
  /// takes seconds. A build creates and replaces entries near the top of its output folder,
  /// so this notices a build that ran after the scan measured the folder.
  public static func newestNearTop(
    of folder: URL, depth: Int = 2, entryLimit: Int = 2_000
  ) -> Date? {
    var newest = modified(folder.path)
    var remaining = entryLimit
    var level = [folder.path]
    for _ in 0..<depth where !level.isEmpty && remaining > 0 {
      var next: [String] = []
      for directory in level {
        guard remaining > 0, let stream = opendir(directory) else { continue }
        defer { closedir(stream) }
        while remaining > 0, let entry = readdir(stream) {
          let name = withUnsafePointer(to: &entry.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
          }
          if name == "." || name == ".." { continue }
          remaining -= 1
          var info = stat()
          guard fstatat(dirfd(stream), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
          let written = date(info)
          if newest.map({ written > $0 }) ?? true { newest = written }
          if info.st_mode & S_IFMT == S_IFDIR { next.append(directory + "/" + name) }
        }
      }
      level = next
    }
    return newest
  }

  /// Throws when something wrote near the top of the folder less than `minimumAge` ago.
  public static func refuseRecentlyWritten(
    _ folder: URL, minimumAge: TimeInterval, now: Date = Date()
  ) throws {
    guard let newest = newestNearTop(of: folder), now.timeIntervalSince(newest) < minimumAge
    else { return }
    throw RecentlyWritten(writtenAt: newest, age: max(0, now.timeIntervalSince(newest)))
  }

  /// "40 seconds", "12 minutes", "3 hours", "9 days".
  public static func ageText(_ seconds: TimeInterval) -> String {
    func counted(_ value: Double, _ unit: String) -> String {
      let count = max(1, Int(value))
      return "\(count) \(unit)\(count == 1 ? "" : "s")"
    }
    if seconds < 90 { return counted(seconds, "second") }
    if seconds < 90 * 60 { return counted(seconds / 60, "minute") }
    if seconds < 36 * 60 * 60 { return counted(seconds / 3_600, "hour") }
    return counted(seconds / 86_400, "day")
  }

  private static func modified(_ path: String) -> Date? {
    var info = stat()
    return lstat(path, &info) == 0 ? date(info) : nil
  }

  private static func date(_ info: stat) -> Date {
    #if canImport(Darwin)
      let time = info.st_mtimespec
    #else
      let time = info.st_mtim
    #endif
    return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
  }
}
