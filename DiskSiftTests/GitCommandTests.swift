import Darwin
import XCTest
@testable import DiskSift

final class GitCommandTests: XCTestCase {
    /// The app runs Git for as long as it is open. A command that kept its pipes would use up
    /// the files the app may have open, and then no folder could be scanned or deleted.
    func testACommandThatHasFinishedKeepsNoFilesOpen() async throws {
        // The first command loads what Foundation opens once and keeps.
        _ = try await GitCommand.launch(executable: "/usr/bin/true", arguments: [], environment: [:], timeout: .seconds(5))
        let before = openFileCount()

        for _ in 0..<40 {
            _ = try await GitCommand.launch(executable: "/bin/echo", arguments: ["output"], environment: [:], timeout: .seconds(5))
        }

        XCTAssertLessThanOrEqual(openFileCount(), before + 4, "40 finished commands left files open")
    }

    func testACommandThatTimedOutKeepsNoFilesOpen() async throws {
        _ = try await GitCommand.launch(executable: "/usr/bin/true", arguments: [], environment: [:], timeout: .seconds(5))
        let before = openFileCount()

        for _ in 0..<10 {
            do {
                _ = try await GitCommand.launch(executable: "/bin/sleep", arguments: ["30"], environment: [:], timeout: .milliseconds(50))
                XCTFail("The command should have timed out")
            } catch {
                XCTAssertEqual(error as? GitCommandError, .timedOut)
            }
        }
        // The pipes close when the killed process is gone, a moment after the caller got its answer.
        for _ in 0..<100 where openFileCount() > before + 4 {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertLessThanOrEqual(openFileCount(), before + 4, "10 commands that timed out left files open")
    }

    private func openFileCount() -> Int {
        (0..<getdtablesize()).count { fcntl($0, F_GETFD) != -1 }
    }
}
