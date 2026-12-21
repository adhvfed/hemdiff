import Foundation
import XCTest
@testable import DiskSift

final class WorktreeInspectorTests: XCTestCase {
    /// Sees every fixture worktree as last used three days ago.
    private let inspector = WorktreeInspector(now: { Date().addingTimeInterval(3 * 24 * 60 * 60) })

    func testMergedWorktreeIsRemovedAndItsBranchAndMainCheckoutStay() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("merged", branch: "merged")
        try await fixture.commit(in: tree, file: "feature.txt")
        try await fixture.git(["-C", fixture.main.path, "merge", "--ff-only", "merged"])

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .removable(.merged))
        XCTAssertEqual(listed.branch, "merged")
        XCTAssertEqual(listed.repositoryPath, fixture.main.path)
        XCTAssertEqual(listed.repositoryName, "main")
        XCTAssertGreaterThan(listed.allocatedBytes, 0)

        let result = await inspector.remove(listed)
        XCTAssertEqual(try result.get(), listed.allocatedBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.main.appendingPathComponent("README").path))
        try await fixture.git(["-C", fixture.main.path, "rev-parse", "--verify", "refs/heads/merged"])
    }

    func testBranchPushedToOriginIsRemovable() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("pushed", branch: "pushed")
        try await fixture.commit(in: tree, file: "feature.txt")
        try await fixture.git(["-C", tree.path, "push", "origin", "pushed"])

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .removable(.pushed))
    }

    func testDetachedHeadAtMainIsRemovable() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("detached", branch: nil)

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertNil(listed.branch)
        XCTAssertEqual(listed.verdict, .removable(.merged))
    }

    func testCommitsThatExistOnlyHereAreCounted() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("unpushed", branch: "unpushed")
        try await fixture.commit(in: tree, file: "one.txt")
        try await fixture.git(["-C", tree.path, "push", "origin", "unpushed"])
        try await fixture.commit(in: tree, file: "two.txt")
        try await fixture.commit(in: tree, file: "three.txt")

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .kept(.unpushedCommits(2)))
    }

    func testUncommittedChangesKeepTheWorktree() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("dirty", branch: "dirty")
        try Data("changed\n".utf8).write(to: tree.appendingPathComponent("README"))
        try Data("new\n".utf8).write(to: tree.appendingPathComponent("untracked.txt"))

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .kept(.uncommittedChanges(2)))
        let result = await inspector.remove(listed)
        XCTAssertEqual(result, .failure(.kept(.uncommittedChanges(2))))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.appendingPathComponent("untracked.txt").path))
    }

    func testBuildOutputThatGitIgnoresDoesNotKeepTheWorktreeAndIsRemovedWithIt() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("ignored", branch: "ignored")
        let modules = tree.appendingPathComponent("node_modules")
        try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 64 * 1_024).write(to: modules.appendingPathComponent("x"))

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .removable(.merged))
        XCTAssertGreaterThanOrEqual(listed.allocatedBytes, 64 * 1_024)
        _ = try await inspector.remove(listed).get()
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.path))
    }

    func testAnIgnoredFileThatOnlyThisWorktreeHasKeepsIt() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        try fixture.ignore(".env\nkeys/\n*.tsbuildinfo\n")
        let tree = try await fixture.worktree("secrets", branch: "secrets")
        try Data("TOKEN=only-here\n".utf8).write(to: tree.appendingPathComponent(".env"))
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("keys"), withIntermediateDirectories: true)
        try Data("key\n".utf8).write(to: tree.appendingPathComponent("keys/signing.pem"))
        try Data("{}\n".utf8).write(to: tree.appendingPathComponent("tsconfig.tsbuildinfo"))

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .kept(.ignoredFiles([".env", "keys/"])))
        XCTAssertEqual(listed.verdict.summary, "Has files Git ignores: .env, keys/")
        let result = await inspector.remove(listed)
        XCTAssertEqual(result, .failure(.kept(.ignoredFiles([".env", "keys/"]))))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.appendingPathComponent(".env").path))
    }

    func testAnIgnoredFileCopiedFromTheMainCheckoutDoesNotKeepTheWorktree() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        try fixture.ignore(".env\n")
        let tree = try await fixture.worktree("copied", branch: "copied")
        try Data("TOKEN=shared\n".utf8).write(to: fixture.main.appendingPathComponent(".env"))
        try Data("TOKEN=shared\n".utf8).write(to: tree.appendingPathComponent(".env"))

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .removable(.merged))

        try Data("TOKEN=changed-here\n".utf8).write(to: tree.appendingPathComponent(".env"))
        let result = await inspector.remove(listed)
        XCTAssertEqual(result, .failure(.kept(.ignoredFiles([".env"]))))
    }

    func testAWorktreeThatARunningProgramWorksInIsKept() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("busy", branch: "busy")
        let folder = tree.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let program = Process()
        program.executableURL = URL(fileURLWithPath: "/bin/sleep")
        program.arguments = ["60"]
        program.currentDirectoryURL = folder
        try program.run()
        defer { program.terminate() }

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .kept(.inUse))
        let result = await inspector.remove(listed)
        XCTAssertEqual(result, .failure(.kept(.inUse)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path))
    }

    func testAChangeThatGitStatusIsToldToSkipKeepsTheWorktree() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("hidden", branch: "hidden")
        try await fixture.git(["-C", tree.path, "update-index", "--assume-unchanged", "README"])
        try Data("a local edit\n".utf8).write(to: tree.appendingPathComponent("README"))

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .kept(.hiddenFromStatus))
    }

    func testRecentlyUsedWorktreeIsKept() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("fresh", branch: "fresh")
        let now = WorktreeInspector(now: { Date() })

        let listed = try await only(tree, from: now.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .kept(.usedRecently))
        XCTAssertNotNil(listed.lastUsedAt)
        let result = await now.remove(listed)
        XCTAssertEqual(result, .failure(.kept(.usedRecently)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path))
    }

    func testLockedWorktreeIsKept() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("locked", branch: "locked")
        try await fixture.git(["-C", fixture.main.path, "worktree", "lock", tree.path])

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .kept(.locked))
        let result = await inspector.remove(listed)
        XCTAssertEqual(result, .failure(.kept(.locked)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path))
    }

    func testMainCheckoutIsNeverListed() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("one", branch: "one")

        let fromMain = await inspector.worktrees(seeds: [fixture.main])
        let fromLinked = await inspector.worktrees(seeds: [tree])
        XCTAssertEqual(fromMain.map(\.path), [tree.path])
        XCTAssertEqual(fromLinked.map(\.path), [tree.path])
        let notLinked = await inspector.worktree(at: fixture.main.path)
        XCTAssertNil(notLinked)
    }

    func testContainerSeedTwoLevelsAboveFindsWorktreesOnce() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let first = try await fixture.worktree("trees/project/first", branch: "first")
        let second = try await fixture.worktree("trees/project/second", branch: nil)
        let trees = fixture.url.appendingPathComponent("trees")

        let fromContainer = await inspector.worktrees(seeds: [trees])
        XCTAssertEqual(fromContainer.map(\.path), [first.path, second.path])
        let fromBoth = await inspector.worktrees(seeds: [trees, fixture.main, first])
        XCTAssertEqual(fromBoth.map(\.path), [first.path, second.path])
    }

    func testContainerSeedDoesNotLookDeeperThanTwoLevels() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let deepMain = fixture.url.appendingPathComponent("deep/a/b/other")
        try await fixture.git(["init", "-b", "main", deepMain.path])
        try await fixture.git(["-C", deepMain.path, "commit", "--allow-empty", "-m", "other"])
        let deepTree = fixture.url.appendingPathComponent("deep/a/b/other-tree")
        try await fixture.git(["-C", deepMain.path, "worktree", "add", "--detach", deepTree.path, "main"])

        let tooDeep = await inspector.worktrees(seeds: [fixture.url.appendingPathComponent("deep")])
        XCTAssertEqual(tooDeep.map(\.path), [])
        let twoLevels = await inspector.worktrees(seeds: [fixture.url.appendingPathComponent("deep/a")])
        XCTAssertEqual(twoLevels.map(\.path), [deepTree.path])
    }

    func testMissingWorktreeFolderIsSkipped() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let kept = try await fixture.worktree("kept", branch: "kept")
        let gone = try await fixture.worktree("gone", branch: "gone")
        try FileManager.default.removeItem(at: gone)

        let listed = await inspector.worktrees(seeds: [fixture.main])
        XCTAssertEqual(listed.map(\.path), [kept.path])
    }

    func testBareRepositoryWorktreesAreListed() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = fixture.url.appendingPathComponent("bare-checkout")
        try await fixture.git(["-C", fixture.origin.path, "worktree", "add", "--detach", tree.path, "main"])

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.origin]))
        XCTAssertEqual(listed.repositoryPath, fixture.origin.path)
        XCTAssertEqual(listed.verdict, .removable(.merged))
    }

    func testRemovalRefusesWhenTheWorktreeChangedAfterListing() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("changing", branch: "changing")
        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .removable(.merged))

        try Data("work in progress\n".utf8).write(to: tree.appendingPathComponent("notes.txt"))
        let result = await inspector.remove(listed)
        XCTAssertEqual(result, .failure(.kept(.uncommittedChanges(1))))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.appendingPathComponent("notes.txt").path))
    }

    func testInspectionDoesNotWriteTheWorktreeIndex() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let tree = try await fixture.worktree("index", branch: "index")
        let gitDirectory = try XCTUnwrap(GitRepository.at(tree)).directory
        let index = gitDirectory.appendingPathComponent("index")
        // A tracked file whose timestamp no longer matches the index makes a plain `git status` refresh the index.
        let past = Date().addingTimeInterval(-3_600)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: tree.appendingPathComponent("README").path)
        try FileManager.default.setAttributes([.modificationDate: past.addingTimeInterval(-3_600)], ofItemAtPath: index.path)
        let before = try Data(contentsOf: index)
        let beforeDate = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: index.path)[.modificationDate] as? Date)

        let listed = try await only(tree, from: inspector.worktrees(seeds: [fixture.main]))
        XCTAssertEqual(listed.verdict, .removable(.merged))
        let afterDate = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: index.path)[.modificationDate] as? Date)
        XCTAssertEqual(afterDate, beforeDate)
        XCTAssertEqual(try Data(contentsOf: index), before)
    }

    func testGitTimeoutStopsTheProcess() async throws {
        let started = Date()
        do {
            _ = try await GitCommand.launch(executable: "/bin/sleep", arguments: ["30"], environment: [:], timeout: .milliseconds(200))
            XCTFail("Expected a timeout")
        } catch GitCommandError.timedOut {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testInspectionTime() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        for index in 0..<8 { _ = try await fixture.worktree("timed/\(index)", branch: "timed-\(index)") }
        let started = Date()
        let listed = await inspector.worktrees(seeds: [fixture.main])
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(listed.count, 8)
        print("Inspected \(listed.count) worktrees in \(Int(elapsed * 1_000)) ms, \(Int(elapsed * 1_000) / listed.count) ms each")
    }

    private func only(_ tree: URL, from worktrees: [Worktree]) throws -> Worktree {
        XCTAssertEqual(worktrees.map(\.path), [tree.path])
        return try XCTUnwrap(worktrees.first { $0.path == tree.path })
    }
}

/// A main checkout with one commit, pushed to a bare repository that serves as `origin`.
private final class WorktreeFixture: @unchecked Sendable {
    let url: URL
    let main: URL
    let origin: URL

    init() async throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskSiftWorktreeTests-\(UUID().uuidString)")
            .standardizedFileURL
        main = url.appendingPathComponent("main")
        origin = url.appendingPathComponent("origin.git")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try await git(["init", "--bare", "-b", "main", origin.path])
        try await git(["init", "-b", "main", main.path])
        try Data("node_modules/\n".utf8).write(to: main.appendingPathComponent(".gitignore"))
        try Data("fixture\n".utf8).write(to: main.appendingPathComponent("README"))
        try await git(["-C", main.path, "add", "."])
        try await git(["-C", main.path, "commit", "-m", "fixture"])
        try await git(["-C", main.path, "remote", "add", "origin", origin.path])
        try await git(["-C", main.path, "push", "origin", "main"])
        try await git(["-C", main.path, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
    }

    /// Adds a worktree at `path` below the fixture folder, on a new branch or detached at main.
    func worktree(_ path: String, branch: String?) async throws -> URL {
        let root = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let branch {
            try await git(["-C", main.path, "worktree", "add", "-b", branch, root.path, "main"])
        } else {
            try await git(["-C", main.path, "worktree", "add", "--detach", root.path, "main"])
        }
        return root
    }

    func commit(in root: URL, file: String) async throws {
        try Data("\(file)\n".utf8).write(to: root.appendingPathComponent(file))
        try await git(["-C", root.path, "add", file])
        try await git(["-C", root.path, "commit", "-m", file])
    }

    func git(_ arguments: [String]) async throws {
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("GIT_") { environment.removeValue(forKey: key) }
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_AUTHOR_NAME"] = "Fixture"
        environment["GIT_AUTHOR_EMAIL"] = "fixture@example.invalid"
        environment["GIT_COMMITTER_NAME"] = "Fixture"
        environment["GIT_COMMITTER_EMAIL"] = "fixture@example.invalid"
        // After a commit, Git starts `git maintenance` in the background, with the worktree as its
        // working directory. `maintenance.auto=false` prevents that, so the inspector finds no
        // running program in the worktree.
        let options = ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "-c", "maintenance.auto=false"]
        let output = try await GitCommand.launch(
            executable: GitCommand.executable,
            arguments: options + arguments,
            environment: environment,
            timeout: .seconds(30))
        guard output.status == 0 else {
            throw NSError(domain: "WorktreeFixture", code: Int(output.status), userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(output.errorMessage)"])
        }
    }

    /// Ignores more paths in every worktree, without a commit.
    func ignore(_ patterns: String) throws {
        try Data(patterns.utf8).write(to: main.appendingPathComponent(".git/info/exclude"))
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

final class WorktreeCleanupTests: XCTestCase {
    @MainActor
    func testStopKeepsTheWorktreesThatWereNotRemovedYet() async throws {
        let fixture = try await WorktreeFixture()
        defer { fixture.remove() }
        let inspector = WorktreeInspector(now: { Date().addingTimeInterval(3 * 24 * 60 * 60) })
        let first = try await fixture.worktree("first", branch: "first")
        let second = try await fixture.worktree("second", branch: "second")
        let listed = await inspector.worktrees(seeds: [fixture.main])
        XCTAssertEqual(listed.map(\.path), [first.path, second.path])
        let app = try ModelFixture()
        defer { app.remove() }
        let model = app.model(worktreeInspector: inspector)

        async let cleanup: Void = model.delete([], worktrees: listed)
        while model.run?.currentPath != first.path, model.run?.phase != .finished {
            try await Task.sleep(for: .milliseconds(1))
        }
        model.stopCleanup()
        await cleanup

        let run = try XCTUnwrap(model.run)
        XCTAssertTrue(run.wasStopped)
        XCTAssertEqual(run.removedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }
}
