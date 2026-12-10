import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Tells whether a folder opens, without waiting forever for the reply.
///
/// macOS protects some folders with a consent prompt. While the prompt is on
/// screen, `open` does not return. This check runs `open` on a thread of its
/// own and stops waiting after a short time, so one protected folder cannot
/// hold up a scan.
public final class FolderOpenCheck: @unchecked Sendable {
  public enum Answer: Sendable {
    case opens
    case fails
    /// `open` has not returned yet. The folder is most likely behind a
    /// consent prompt.
    case noReply
  }

  public static let shared = FolderOpenCheck()

  private let open: @Sendable (String) -> Bool
  private let lock = NSLock()
  private var pathsWithoutReply = Set<String>()

  public init(open: @escaping @Sendable (String) -> Bool = FolderOpenCheck.openDirectory) {
    self.open = open
  }

  /// A path whose earlier check still has no reply reports `noReply` at once,
  /// so each such folder costs one wait and one thread per app launch.
  public func check(_ path: String, waitingAtMost seconds: TimeInterval = 2) -> Answer {
    lock.lock()
    let isFirstCheck = pathsWithoutReply.insert(path).inserted
    lock.unlock()
    guard isFirstCheck else { return .noReply }

    let replied = DispatchSemaphore(value: 0)
    let reply = Reply()
    let thread = Thread { [self] in
      let opened = open(path)
      reply.opened = opened
      lock.lock()
      pathsWithoutReply.remove(path)
      lock.unlock()
      replied.signal()
    }
    thread.name = "Hemdiff folder open check"
    thread.start()

    guard replied.wait(timeout: .now() + seconds) == .success else { return .noReply }
    return reply.opened ? .opens : .fails
  }

  public static let openDirectory: @Sendable (String) -> Bool = { path in
    let descriptor = openFolder(path)
    guard descriptor >= 0 else { return false }
    close(descriptor)
    return true
  }

  /// Written by the checking thread before it signals, read by the caller after.
  private final class Reply: @unchecked Sendable {
    var opened = false
  }
}

/// The system call `open`, outside the class, where `open` is the property of a check.
private func openFolder(_ path: String) -> Int32 {
  open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
}
