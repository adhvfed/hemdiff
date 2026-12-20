import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import DiskSift

@MainActor
final class CleanupRunTests: XCTestCase {
    private func rustTarget(in fixture: ModelFixture, project: String = "project", bytes: Int = 8192) throws -> Artifact {
        let target = fixture.url.appendingPathComponent("\(project)/target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("[workspace]".utf8).write(to: target.deletingLastPathComponent().appendingPathComponent("Cargo.toml"))
        try Data(repeating: 7, count: bytes).write(to: target.appendingPathComponent("output"))
        return Artifact(kind: .rustTarget, path: target.path,
                        projectPath: target.deletingLastPathComponent().path, allocatedBytes: Int64(bytes),
                        createdAt: nil, modifiedAt: nil, fileIdentity: try ArtifactFileIdentity.capture(at: target))
    }

    func testAFinishedCleanupReportsWhatItDeleted() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let artifact = try rustTarget(in: fixture)
        var snapshot = DiskSnapshot.empty
        snapshot.artifacts = [artifact]
        try fixture.store.save(snapshot)
        let model = fixture.model()
        model.selectedArtifactIDs = [artifact.id]

        model.requestCleanupOfSelection()
        XCTAssertEqual(model.review?.artifacts, [artifact])
        await model.delete([artifact], worktrees: [])

        let run = try XCTUnwrap(model.run)
        XCTAssertEqual(run.phase, .finished)
        XCTAssertEqual(run.itemCount, 1)
        XCTAssertEqual(run.removedCount, 1)
        XCTAssertGreaterThan(run.removedBytes, 0)
        XCTAssertTrue(run.failures.isEmpty)
        XCTAssertFalse(run.wasStopped)
        XCTAssertNil(model.review)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isDeleting)
        XCTAssertTrue(model.selectedArtifactIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.path))

        model.dismissRun()
        XCTAssertNil(model.run)
    }

    func testAFolderThatCannotBeDeletedIsListedWithItsReasonAndStaysInTheList() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let locked = try rustTarget(in: fixture, project: "locked")
        let free = try rustTarget(in: fixture, project: "free")
        let lockedFile = locked.path + "/output"
        XCTAssertEqual(chflags(lockedFile, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(lockedFile, 0) }
        var snapshot = DiskSnapshot.empty
        snapshot.artifacts = [locked, free]
        try fixture.store.save(snapshot)
        let model = fixture.model()

        await model.delete([locked, free], worktrees: [])

        let run = try XCTUnwrap(model.run)
        XCTAssertEqual(run.removedCount, 1)
        XCTAssertEqual(run.failures.map(\.path), [locked.path])
        XCTAssertFalse(try XCTUnwrap(run.failures.first).message.isEmpty)
        XCTAssertNil(model.errorMessage, "The reason belongs next to the folder, not in a banner")
        XCTAssertEqual(model.snapshot.artifacts.map(\.id), [locked.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockedFile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: free.path))

        model.retryFailures()
        XCTAssertEqual(model.review?.artifacts, [locked])
        XCTAssertNil(model.run)
    }

    func testASecondCleanupWaitsForTheFirst() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let first = try rustTarget(in: fixture, project: "first")
        let second = try rustTarget(in: fixture, project: "second")
        let model = fixture.model()

        async let running: Void = model.delete([first], worktrees: [])
        await Task.yield()
        if model.isDeleting {
            model.requestCleanup([second])
            XCTAssertNil(model.review)
            XCTAssertEqual(model.errorMessage, "Wait for the current cleanup to finish.")
        }
        await running
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testMovingFilesToTrashIsNotRefusedWhileAScanRuns() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let root = fixture.url.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("large.bin")
        try Data(repeating: 1, count: 4096).write(to: file)
        let trash = fixture.url.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let model = fixture.model(
            locator: ProjectLocator(indexedPaths: { _ in
                while !Task.isCancelled { Thread.sleep(forTimeInterval: 0.01) }
                throw CancellationError()
            }),
            fileOperations: FileOperations(trashItem: { url in
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            })
        )
        defer { model.cancelScan() }
        model.addScanRoot(root)
        model.startScan()
        XCTAssertTrue(model.isScanning)

        let item = ContentItem(path: file.path, kind: .other, allocatedBytes: 4096, modifiedAt: nil,
                               isPackage: false, stamp: try FileStamp.capture(file))
        let moved = await model.trashFiles([item])

        XCTAssertEqual(moved, [file.path])
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.appendingPathComponent("large.bin").path))
        XCTAssertTrue(model.isScanning, "The scan that the move stopped must start again")
    }

    func testOpeningTheWindowScansOnlyWhenTheListIsOld() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        func saved(age: TimeInterval) throws {
            try fixture.store.save(DiskSnapshot(
                schemaVersion: DiskSnapshot.currentSchemaVersion,
                roots: [fixture.url.path], startedAt: .distantPast,
                finishedAt: Date().addingTimeInterval(-age),
                filesVisited: 0, directoriesVisited: 0, errorsSkipped: 0, categories: [], artifacts: []
            ))
        }

        try saved(age: 60)
        let fresh = fixture.model()
        fresh.scanIfOutdated()
        XCTAssertFalse(fresh.isScanning, "A one minute old list is shown as it is")

        try saved(age: AppModel.automaticScanInterval + 60)
        let old = fixture.model()
        old.scansAutomatically = false
        old.scanIfOutdated()
        XCTAssertFalse(old.isScanning, "The setting turns the automatic scan off")
        old.scansAutomatically = true
        old.scanIfOutdated()
        XCTAssertTrue(old.isScanning)
        try await waitUntilIdle(old)
    }

    func testInTheBackgroundTheListIsScannedAgainWhenItIsSixHoursOld() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        func model(listAge: TimeInterval) throws -> AppModel {
            try fixture.store.save(DiskSnapshot(
                schemaVersion: DiskSnapshot.currentSchemaVersion,
                roots: [fixture.url.path], startedAt: .distantPast,
                finishedAt: Date().addingTimeInterval(-listAge),
                filesVisited: 0, directoriesVisited: 0, errorsSkipped: 0, categories: [], artifacts: []
            ))
            return fixture.model()
        }

        let recent = try model(listAge: 60 * 60)
        recent.scanInBackgroundIfOutdated()
        XCTAssertFalse(recent.isScanning, "An hour old list is good enough while nobody looks at it")

        let old = try model(listAge: AppModel.backgroundScanInterval + 60)
        old.scanInBackgroundIfOutdated()
        XCTAssertTrue(old.isScanning)
        try await waitUntilIdle(old)
    }

    func testAScanStillFindsBuildOutputWhenTheFileIndexCannotBeWritten() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let artifact = try rustTarget(in: fixture)
        // A file where the index folder should be: every attempt to create an index fails,
        // which is what a full disk does.
        let blocked = fixture.url.appendingPathComponent("not-a-folder")
        try Data().write(to: blocked)
        let model = fixture.model(indexDirectory: blocked)
        model.addScanRoot(fixture.url.appendingPathComponent("project"))

        model.largeFilesOpened()
        XCTAssertTrue(model.isScanning, "Large Files asks for the file index")
        try await waitUntilIdle(model)

        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.snapshot.artifacts.contains { $0.path == artifact.path })
        XCTAssertNil(model.snapshot.content.indexPath)
        XCTAssertNotEqual(model.snapshot.finishedAt, .distantPast)

        let finishedAt = model.snapshot.finishedAt
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(model.isScanning, "A scan that could not write the index is not repeated")
        XCTAssertEqual(model.snapshot.finishedAt, finishedAt)
    }

    /// A scan location with one file in it, which is what Large Files lists.
    private func downloads(in fixture: ModelFixture) throws -> URL {
        let root = fixture.url.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: root.appendingPathComponent("large.bin"))
        return root
    }

    func testAScanWritesNoFileIndexWhileNobodyUsesLargeFiles() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let model = fixture.model(indexDirectory: fixture.url.appendingPathComponent("Indexes"))
        model.addScanRoot(try downloads(in: fixture))

        model.startScan()
        try await waitUntilIdle(model)

        XCTAssertNil(model.snapshot.content.indexPath)
        XCTAssertEqual(model.snapshot.content.count, 1, "The totals and the largest files are still there")
        let indexes = (try? FileManager.default.contentsOfDirectory(atPath: fixture.url.appendingPathComponent("Indexes").path)) ?? []
        XCTAssertEqual(indexes, [])
    }

    func testOpeningLargeFilesStartsAScanThatWritesTheFileIndex() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let model = fixture.model(indexDirectory: fixture.url.appendingPathComponent("Indexes"))
        model.addScanRoot(try downloads(in: fixture))
        model.startScan()
        try await waitUntilIdle(model)
        XCTAssertNil(model.snapshot.content.indexPath)

        model.largeFilesOpened()
        XCTAssertTrue(model.isScanning)
        try await waitUntilIdle(model)

        let path = try XCTUnwrap(model.snapshot.content.indexPath)
        XCTAssertEqual(try ContentIndex(path: path).page(kinds: [], search: "", order: .size, offset: 0).count, 1)
        XCTAssertFalse(model.isScanning, "With the index on screen no further scan starts")
    }

    func testLargeFilesOpenedDuringAScanGetsItsFileIndexFromAScanAfterIt() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let model = fixture.model(indexDirectory: fixture.url.appendingPathComponent("Indexes"))
        model.addScanRoot(try downloads(in: fixture))

        model.startScan()
        model.largeFilesOpened()
        let deadline = Date().addingTimeInterval(60)
        while (model.isScanning || model.snapshot.content.indexPath == nil) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertNotNil(model.snapshot.content.indexPath)
    }

    func testAStoppedScanIsNotStartedAgainForLargeFiles() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let model = fixture.model(locator: ProjectLocator(indexedPaths: { _ in
            while !Task.isCancelled { Thread.sleep(forTimeInterval: 0.01) }
            throw CancellationError()
        }))
        model.addScanRoot(try downloads(in: fixture))

        model.largeFilesOpened()
        XCTAssertTrue(model.isScanning)
        model.cancelScan()
        try await waitUntilIdle(model)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertFalse(model.isScanning)
    }

    func testAScanWritesTheFileIndexForHalfAnHourAfterLargeFilesWasClosed() {
        let fixture = try! ModelFixture()
        defer { fixture.remove() }
        let model = fixture.model()
        let closed = Date()
        XCTAssertFalse(model.needsFileIndex(at: closed))

        model.largeFilesOpened()
        XCTAssertTrue(model.needsFileIndex(at: closed))
        model.largeFilesClosed(at: closed)

        XCTAssertTrue(model.needsFileIndex(at: closed.addingTimeInterval(60)))
        XCTAssertFalse(model.needsFileIndex(at: closed.addingTimeInterval(AppModel.fileIndexLifetime + 1)))
    }

    /// Returns as soon as the scan is over. The limit is generous because a scan of a
    /// small folder takes several seconds when the machine is busy.
    private func waitUntilIdle(_ model: AppModel) async throws {
        let deadline = Date().addingTimeInterval(60)
        while model.isScanning && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isScanning)
    }
}

@MainActor
final class WindowLayoutTests: XCTestCase {
    /// A long message once made the window content thousands of points tall,
    /// so the visible part of the window was empty.
    func testALongMessageDoesNotChangeTheSizeTheWindowAsksFor() throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let model = fixture.model()
        let quiet = fittingHeight(of: model)

        let sentence = "Could not remove artifact directory /Users/someone/go/pkg/mod/github.com/example/module@v1.2.3/android/build. "
        model.errorMessage = String(repeating: sentence, count: 12)
        model.noticeMessage = String(repeating: "Deleted 38 folders (81,84 GB). Kept 55 Git repositories found inside. ", count: 12)

        for destination in AppDestination.allCases {
            model.destination = destination
            XCTAssertEqual(fittingHeight(of: model), quiet, accuracy: 1, "\(destination)")
        }
    }

    private func fittingHeight(of model: AppModel) -> CGFloat {
        let host = NSHostingView(rootView: RootView().environmentObject(model).frame(minWidth: 780, minHeight: 560))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }
}

final class CleanupListTests: XCTestCase {
    private func artifact(_ kind: ArtifactKind, _ path: String, project: String, bytes: Int64,
                          repository: String? = nil) -> Artifact {
        Artifact(kind: kind, path: path, projectPath: project,
                 repositoryRootPath: repository, repositoryCommonPath: repository.map { $0 + "/.git" },
                 allocatedBytes: bytes, createdAt: nil, modifiedAt: nil,
                 fileIdentity: ArtifactFileIdentity(volume: 1, file: UInt64(abs(path.hashValue))))
    }

    func testFoldersOfOneRepositoryShareACardAndTheLargestCardComesFirst() {
        let web = artifact(.nodeModules, "/w/shop/apps/web/node_modules", project: "/w/shop/apps/web", bytes: 300, repository: "/w/shop")
        let api = artifact(.rustTarget, "/w/shop/api/target", project: "/w/shop/api", bytes: 500, repository: "/w/shop")
        let tool = artifact(.rustTarget, "/w/tool/target", project: "/w/tool", bytes: 900)

        let groups = CleanupList.groups(artifacts: [web, api, tool], worktrees: [], category: nil, search: "")

        XCTAssertEqual(groups.map(\.title), ["tool", "shop"])
        XCTAssertEqual(groups[1].artifacts, [api, web])
        XCTAssertEqual(groups[1].bytes, 800)
        XCTAssertEqual(web.displayName, "apps/web/node_modules")
    }

    func testTheCategoryAndTheSearchNarrowTheList() {
        let target = artifact(.rustTarget, "/w/tool/target", project: "/w/tool", bytes: 900)
        let cache = artifact(.ruffCache, "/w/tool/.ruff_cache", project: "/w/tool", bytes: 10)

        let caches = CleanupList.groups(artifacts: [target, cache], worktrees: [], category: .caches, search: "")
        XCTAssertEqual(caches.flatMap(\.artifacts), [cache])

        let search = CleanupList.groups(artifacts: [target, cache], worktrees: [], category: nil, search: "ruff")
        XCTAssertEqual(search.flatMap(\.artifacts), [cache])
        XCTAssertTrue(CleanupList.groups(artifacts: [target], worktrees: [], category: nil, search: "nothing").isEmpty)
    }

    func testACardIsDrawnAsItsHeadAndOneLineForEachRow() {
        let web = artifact(.nodeModules, "/w/shop/web/node_modules", project: "/w/shop/web", bytes: 300, repository: "/w/shop")
        let api = artifact(.rustTarget, "/w/shop/api/target", project: "/w/shop/api", bytes: 500, repository: "/w/shop")
        let tool = artifact(.rustTarget, "/w/tool/target", project: "/w/tool", bytes: 900)
        let groups = CleanupList.groups(artifacts: [web, api, tool], worktrees: [], category: nil, search: "")

        let lines = CleanupList.lines(for: groups, collapsed: [], showingKept: [])

        XCTAssertEqual(lines.map(\.id), [
            "header:" + groups[0].id, "artifact:" + tool.id,
            "header:" + groups[1].id, "artifact:" + api.id, "artifact:" + web.id,
        ])
        XCTAssertEqual(lines.map(\.isHeader), [true, false, true, false, false])
        XCTAssertEqual(lines.map(\.endsCard), [false, true, false, false, true])
        XCTAssertEqual(lines.map(\.hasDivider), [false, true, false, true, true])
        XCTAssertEqual(Set(lines.map(\.id)).count, lines.count, "The list tells its lines apart by id")
    }

    func testACollapsedCardIsDrawnAsItsHeadOnly() {
        let api = artifact(.rustTarget, "/w/shop/api/target", project: "/w/shop/api", bytes: 500)
        let tool = artifact(.rustTarget, "/w/tool/target", project: "/w/tool", bytes: 900)
        let groups = CleanupList.groups(artifacts: [api, tool], worktrees: [], category: nil, search: "")

        let lines = CleanupList.lines(for: groups, collapsed: [groups[0].id], showingKept: [])

        XCTAssertEqual(lines.map(\.id), ["header:" + groups[0].id, "header:" + groups[1].id, "artifact:" + api.id])
        XCTAssertEqual(lines.map(\.endsCard), [true, false, true])
    }

    func testTheWorktreesThatStayAreListedOnlyWhenAskedFor() {
        func worktree(_ name: String, stays: Bool) -> Worktree {
            Worktree(path: "/w/shop-trees/" + name, repositoryPath: "/w/shop", repositoryName: "shop",
                     branch: name, allocatedBytes: 100, lastUsedAt: nil,
                     verdict: stays ? .kept(.uncommittedChanges(1)) : .removable(.merged))
        }
        let merged = worktree("merged", stays: false)
        let dirty = worktree("dirty", stays: true)
        let groups = CleanupList.groups(artifacts: [], worktrees: [merged, dirty], category: nil, search: "")
        let card = groups[0].id

        let hidden = CleanupList.lines(for: groups, collapsed: [], showingKept: [])
        XCTAssertEqual(hidden.map(\.id), ["header:" + card, "worktree:" + merged.id, "kept:" + card])
        XCTAssertEqual(hidden.map(\.hasDivider), [false, true, true])
        XCTAssertEqual(hidden.last?.content, .keptToggle(groupID: card, count: 1, isShowing: false))

        let shown = CleanupList.lines(for: groups, collapsed: [], showingKept: [card])
        XCTAssertEqual(shown.map(\.id), ["header:" + card, "worktree:" + merged.id, "worktree:" + dirty.id, "kept:" + card])
        XCTAssertEqual(shown.map(\.hasDivider), [false, true, true, false])
        XCTAssertEqual(shown.map(\.endsCard), [false, false, false, true])

        // A card with nothing to remove has no button. It always lists what stays.
        let onlyKept = CleanupList.groups(artifacts: [], worktrees: [dirty], category: .worktrees, search: "")
        let always = CleanupList.lines(for: onlyKept, collapsed: [], showingKept: [])
        XCTAssertEqual(always.map(\.id), ["header:" + card, "worktree:" + dirty.id])
        XCTAssertEqual(always.map(\.endsCard), [false, true])
    }

    func testDiskPressureFollowsTheFreeSpace() {
        func pressure(free: Int64, total: Int64 = 500_000_000_000) -> DiskPressure {
            DiskPressure(volume: VolumeSnapshot(name: "Disk", totalBytes: total, availableBytes: free, measuredAt: Date()))
        }
        XCTAssertEqual(pressure(free: 120_000_000_000), .fine)
        XCTAssertEqual(pressure(free: 30_000_000_000), .low)
        XCTAssertEqual(pressure(free: 4_000_000_000), .critical)
        XCTAssertEqual(pressure(free: 25_000_000_000, total: 100_000_000_000), .fine)
    }
}

final class AppPathsTests: XCTestCase {
    func testOldIndexesThatNoScanResultUsesAreRemoved() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HemdiffIndexTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func file(_ name: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data(repeating: 0, count: 4096).write(to: url)
            return url
        }
        let current = try file("current.sqlite")
        let orphan = try file("orphan.sqlite")
        let journal = try file("orphan.sqlite-journal")
        let other = try file("notes.txt")
        let later = Date().addingTimeInterval(3600)

        let untouched = AppPaths.removeOrphanedIndexes(keeping: current.path, in: directory)
        XCTAssertEqual(untouched, 0, "A young index can belong to a scan that is still running")
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))

        let freed = AppPaths.removeOrphanedIndexes(keeping: current.path, in: directory, now: later)

        XCTAssertGreaterThan(freed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testTestsNeverUseTheInstalledAppsCache() {
        XCTAssertTrue(AppPaths.isRunningTests)
        XCTAssertFalse(AppPaths.support.path.contains("Application Support"))
    }
}
