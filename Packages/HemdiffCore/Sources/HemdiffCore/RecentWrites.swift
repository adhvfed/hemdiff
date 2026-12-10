import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// The result of reading every entry of one folder to find the newest write in it.
public struct WriteCheck: Equatable, Sendable {
  public let checkedAt: Date
  /// Nil for a folder with nothing in it and no readable date.
  public let newestWrite: Date?

  public init(checkedAt: Date, newestWrite: Date?) {
    self.checkedAt = checkedAt
    self.newestWrite = newestWrite
  }
}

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

/// Finds out when a folder was last written to. A build that runs in a folder writes to it,
/// so a folder with a recent write is in use and must not be deleted under that build.
public enum RecentWrites {
  /// How long a `WriteCheck` stands in for reading the whole folder again.
  public static let checkLifetime: TimeInterval = 15

  /// Reads every entry of the folder. A large build folder takes about a tenth of a second.
  public static func check(_ folder: URL, cancelled: () -> Bool = { false }) throws -> WriteCheck {
    let measured = try FastFilesystem.measureDirectory(
      atPath: folder.path, maxThreads: 4, cancelled: cancelled)
    return WriteCheck(
      checkedAt: Date(),
      newestWrite: [measured.newestModification, modified(folder.path)].compactMap { $0 }.max())
  }

  /// The newest write among the folder and its entries down to `depth` levels, reading at most
  /// `entryLimit` entries. It takes a few milliseconds. A build creates and replaces files near
  /// the top of its output folder, so this notices a build that started after a full check.
  public static func newestNearTop(
    of folder: URL, depth: Int = 3, entryLimit: Int = 20_000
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

  /// Throws when something wrote to the folder less than `minimumAge` ago. A `known` check that
  /// is still fresh saves reading the whole folder: only the entries near the top are read again.
  public static func refuseRecentlyWritten(
    _ folder: URL, minimumAge: TimeInterval, known: WriteCheck? = nil, now: Date = Date(),
    cancelled: () -> Bool = { false }
  ) throws {
    let newest: Date?
    if let known, now.timeIntervalSince(known.checkedAt) <= checkLifetime {
      newest = [known.newestWrite, newestNearTop(of: folder)].compactMap { $0 }.max()
    } else {
      newest = try check(folder, cancelled: cancelled).newestWrite
    }
    guard let newest, now.timeIntervalSince(newest) < minimumAge else { return }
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
