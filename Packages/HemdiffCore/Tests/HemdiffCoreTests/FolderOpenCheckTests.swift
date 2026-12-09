import XCTest

@testable import HemdiffCore

final class FolderOpenCheckTests: XCTestCase {
  func testAFolderThatExistsOpens() throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("FolderOpenCheck-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    XCTAssertEqual(FolderOpenCheck().check(folder.path), .opens)
    XCTAssertEqual(FolderOpenCheck().check(folder.path + "/missing"), .fails)
  }

  func testAFolderBehindAConsentPromptGetsNoReplyAndIsAskedOnce() {
    let promptAnswered = DispatchSemaphore(value: 0)
    let opens = Counter()
    let check = FolderOpenCheck(open: { _ in
      if opens.add() == 1 { promptAnswered.wait() }
      return true
    })

    let started = Date()
    XCTAssertEqual(check.check("/protected", waitingAtMost: 0.05), .noReply)
    XCTAssertEqual(check.check("/protected", waitingAtMost: 30), .noReply)
    XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    XCTAssertEqual(opens.value, 1)

    // Once the user replies to the prompt, the folder is checked again.
    promptAnswered.signal()
    let deadline = Date().addingTimeInterval(5)
    var answer = FolderOpenCheck.Answer.noReply
    while answer == .noReply, Date() < deadline {
      Thread.sleep(forTimeInterval: 0.01)
      answer = check.check("/protected", waitingAtMost: 1)
    }
    XCTAssertEqual(answer, .opens)
  }
}

private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  @discardableResult
  func add() -> Int {
    lock.lock()
    defer { lock.unlock() }
    count += 1
    return count
  }

  var value: Int {
    lock.lock()
    defer { lock.unlock() }
    return count
  }
}
