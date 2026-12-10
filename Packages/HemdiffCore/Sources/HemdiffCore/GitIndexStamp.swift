import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// What a repository's index file looked like at one moment.
///
/// Git keeps its list of tracked files in the index file, and it replaces that file on
/// every change. While the stamp is the same, the list is the same. An answer from Git
/// about tracked files can therefore be reused without starting Git again.
public struct GitIndexStamp: Codable, Hashable, Sendable {
  public let path: String
  /// 0 when the repository has no index file yet. Nothing is tracked then.
  public let inode: UInt64
  public let size: Int64
  public let modifiedSeconds: Int64
  public let modifiedNanoseconds: Int64

  /// The stamp of the repository that Git would use for a folder: the one of the nearest
  /// parent folder that holds `.git`. Returns nil when the folder is in no repository,
  /// or when the repository cannot be read.
  public static func current(forFolderAt url: URL) -> GitIndexStamp? {
    var folder = url.standardizedFileURL
    while true {
      let marker = folder.appendingPathComponent(".git")
      var info = stat()
      if lstat(marker.path, &info) == 0 {
        guard let gitFolder = gitFolder(for: marker, info) else { return nil }
        return stamp(ofIndexIn: gitFolder)
      }
      guard errno == ENOENT, folder.path != "/" else { return nil }
      folder.deleteLastPathComponent()
    }
  }

  /// `.git` is a folder in a normal checkout. In a linked worktree and in a submodule it is
  /// a file with one line: `gitdir: <path>`.
  private static func gitFolder(for marker: URL, _ info: stat) -> URL? {
    switch info.st_mode & S_IFMT {
    case S_IFDIR:
      return marker
    case S_IFREG:
      guard info.st_size <= 4_096, let text = try? String(contentsOf: marker, encoding: .utf8),
        text.hasPrefix("gitdir: ")
      else { return nil }
      let path = text.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !path.isEmpty else { return nil }
      return path.hasPrefix("/")
        ? URL(fileURLWithPath: path)
        : marker.deletingLastPathComponent().appendingPathComponent(path).standardizedFileURL
    default:
      return nil
    }
  }

  private static func stamp(ofIndexIn gitFolder: URL) -> GitIndexStamp? {
    let index = gitFolder.appendingPathComponent("index")
    var info = stat()
    if lstat(index.path, &info) != 0 {
      guard errno == ENOENT else { return nil }
      // Without the Git folder itself there is no repository to speak of.
      var folderInfo = stat()
      guard lstat(gitFolder.path, &folderInfo) == 0 else { return nil }
      return GitIndexStamp(path: index.path, inode: 0, size: 0, modifiedSeconds: 0, modifiedNanoseconds: 0)
    }
    guard info.st_mode & S_IFMT == S_IFREG else { return nil }
    #if canImport(Darwin)
      let modified = info.st_mtimespec
    #else
      let modified = info.st_mtim
    #endif
    return GitIndexStamp(
      path: index.path, inode: UInt64(info.st_ino), size: Int64(info.st_size),
      modifiedSeconds: Int64(modified.tv_sec), modifiedNanoseconds: Int64(modified.tv_nsec))
  }
}
