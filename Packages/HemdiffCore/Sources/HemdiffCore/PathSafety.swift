import Foundation
import HemdiffPOSIX

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

public enum PathSafety {
  public static func contains(_ url: URL, in root: URL) -> Bool {
    contains(path: url.standardizedFileURL.path, in: root.standardizedFileURL.path)
  }

  public static func contains(path: String, in rootPath: String) -> Bool {
    if rootPath == "/" { return path.hasPrefix("/") }
    let normalizedRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
    let normalizedPath = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    if normalizedPath == normalizedRoot { return true }
    guard normalizedPath.count > normalizedRoot.count, normalizedPath.hasPrefix(normalizedRoot) else {
      return false
    }
    return normalizedPath[normalizedPath.index(normalizedPath.startIndex, offsetBy: normalizedRoot.count)] == "/"
  }

  // Check every component, including ancestors above the selected folder.
  // macOS's system aliases are permitted only with their standard destinations.
  public static func hasSymbolicLink(in url: URL) -> Bool {
    hasSymbolicLink(atStandardizedPath: url.standardizedFileURL.path)
  }

  public static func hasSymbolicLink(atStandardizedPath path: String) -> Bool {
    path.withCString { hmd_has_symlink_in_path($0) != 0 }
  }

  public static func isDirectory(_ url: URL) -> Bool {
    let path = url.standardizedFileURL.path
    guard !hasSymbolicLink(atStandardizedPath: path) else { return false }
    var info = stat()
    guard path.withCString({ lstat($0, &info) }) == 0 else { return false }
    return (info.st_mode & S_IFMT) == S_IFDIR
  }

  public static func isRegularFile(_ url: URL) -> Bool {
    let path = url.standardizedFileURL.path
    guard !hasSymbolicLink(atStandardizedPath: path) else { return false }
    var info = stat()
    guard path.withCString({ lstat($0, &info) }) == 0 else { return false }
    return (info.st_mode & S_IFMT) == S_IFREG
  }

  public static func textFile(_ url: URL) -> String? {
    let path = url.standardizedFileURL.path
    guard !hasSymbolicLink(atStandardizedPath: path) else { return nil }
    var info = stat()
    guard path.withCString({ lstat($0, &info) }) == 0,
      (info.st_mode & S_IFMT) == S_IFREG,
      info.st_size >= 0, info.st_size <= 65_536
    else { return nil }
    return try? String(contentsOf: url, encoding: .utf8)
  }
}

extension PathSafety {
  /// Foundation intentionally preserves some standard macOS aliases; POSIX O_NOFOLLOW cannot.
  /// Callers must first reject nonstandard symlinks with hasSymbolicLink.
  static func physicalSystemPath(_ url: URL) -> URL {
    var result = url.standardizedFileURL
    #if os(macOS)
      for (alias, physical) in [
        ("/var", "/private/var"), ("/tmp", "/private/tmp"), ("/etc", "/private/etc"),
      ] {
        if result.path == alias || result.path.hasPrefix(alias + "/") {
          result = URL(fileURLWithPath: physical + result.path.dropFirst(alias.count))
          break
        }
      }
    #endif
    return result
  }
}
