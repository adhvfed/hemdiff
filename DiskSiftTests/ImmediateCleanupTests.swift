import Foundation
import XCTest
@testable import DiskSift

/// The rules of the Free Space Now button: what it deletes, in which order, and where it stops.
final class ImmediateCleanupTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let gigabyte: Int64 = 1_000_000_000

    private func folder(
        _ name: String, _ kind: ArtifactKind = .rustTarget, gigabytes: Int64, usedDaysAgo days: Double?
    ) -> Artifact {
        Artifact(
            kind: kind, path: "/Users/someone/\(name)", projectPath: "/Users/someone",
            allocatedBytes: gigabytes * gigabyte, createdAt: nil,
            modifiedAt: days.map { now.addingTimeInterval(-$0 * 24 * 60 * 60) },
            fileIdentity: ArtifactFileIdentity(volume: 1, file: UInt64(abs(name.hashValue))))
    }

    private func disk(freeGigabytes: Int64, totalGigabytes: Int64 = 500) -> VolumeSnapshot {
        VolumeSnapshot(name: "Disk", totalBytes: totalGigabytes * gigabyte,
                       availableBytes: freeGigabytes * gigabyte, measuredAt: now)
    }

    func testFoldersNotUsedForAWeekAreAllDeletedLargestFirst() {
        let small = folder("small/target", gigabytes: 2, usedDaysAgo: 40)
        let large = folder("large/target", gigabytes: 30, usedDaysAgo: 8)
        let plan = ImmediateCleanup(artifacts: [small, large], volume: disk(freeGigabytes: 200), now: now)
        XCTAssertEqual(plan.expected, [large, small])
        XCTAssertEqual(plan.expectedBytes, 32 * gigabyte)
        XCTAssertFalse(plan.includesRecent)
    }

    func testNewerFoldersStayWhenTheDiskHasRoom() {
        let old = folder("old/target", gigabytes: 5, usedDaysAgo: 30)
        let today = folder("today/target", gigabytes: 40, usedDaysAgo: 0.1)
        let plan = ImmediateCleanup(artifacts: [today, old], volume: disk(freeGigabytes: 200), now: now)
        XCTAssertEqual(plan.expected, [old])
        XCTAssertFalse(plan.shouldDelete(today, removedBytes: 5 * gigabyte))
    }

    func testNothingToDeleteWhenEverythingIsNewAndTheDiskHasRoom() {
        let today = folder("today/target", gigabytes: 40, usedDaysAgo: 0.1)
        let plan = ImmediateCleanup(artifacts: [today], volume: disk(freeGigabytes: 200), now: now)
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.expectedBytes, 0)
    }

    func testOnAFullDiskNewerFoldersFollowOldestFirstUntilThereIsRoom() {
        // A 500 GB disk has room from 50 GB free. With 2 GB free, 48 GB are missing.
        let old = folder("old/target", gigabytes: 10, usedDaysAgo: 30)
        let threeDays = folder("three-days/target", gigabytes: 30, usedDaysAgo: 3)
        let yesterday = folder("yesterday/target", gigabytes: 20, usedDaysAgo: 1)
        let today = folder("today/target", gigabytes: 60, usedDaysAgo: 0.1)
        let plan = ImmediateCleanup(
            artifacts: [today, yesterday, old, threeDays], volume: disk(freeGigabytes: 2), now: now)

        XCTAssertEqual(plan.neededBytes, 48 * gigabyte)
        XCTAssertEqual(plan.queue, [old, threeDays, yesterday, today])
        XCTAssertEqual(plan.expected, [old, threeDays, yesterday])
        XCTAssertTrue(plan.includesRecent)
        XCTAssertTrue(plan.shouldDelete(yesterday, removedBytes: 40 * gigabyte))
        XCTAssertFalse(plan.shouldDelete(today, removedBytes: 60 * gigabyte))
    }

    func testTheQueueStartsWithTheLargestUnusedFolderThatCanStartAtOnce() {
        let target = folder("project/target", gigabytes: 30, usedDaysAgo: 20)
        let derivedData = folder("DerivedData/App-abc", .xcodeDerivedData, gigabytes: 4, usedDaysAgo: 20)
        let modules = folder("project/node_modules", .nodeModules, gigabytes: 1, usedDaysAgo: 20)
        let today = folder("new/target", gigabytes: 50, usedDaysAgo: 0.1)
        let plan = ImmediateCleanup(
            artifacts: [modules, target, derivedData, today], volume: disk(freeGigabytes: 1), now: now)
        XCTAssertEqual(plan.queue, [target, derivedData, modules, today])
        XCTAssertEqual(
            plan.queue { $0.id != target.id && $0.id != today.id }, [derivedData, target, modules, today])
        XCTAssertEqual(plan.queue { $0.id == today.id }, plan.queue, "A newer folder never jumps the queue")
        XCTAssertEqual(plan.queue { _ in false }, plan.queue)
    }

    func testTheCacheOfAnOpenAppIsLeftAlone() {
        let editor = folder("Library/Caches/com.example.Editor", .appCache, gigabytes: 3, usedDaysAgo: 30)
        let closed = folder("Library/Caches/com.example.Closed", .appCache, gigabytes: 2, usedDaysAgo: 30)
        let plan = ImmediateCleanup(
            artifacts: [editor, closed], volume: disk(freeGigabytes: 1),
            appsRunning: ["com.example.editor.helper", "org.other.App"], now: now)
        XCTAssertEqual(plan.queue, [closed])
    }

    func testAFolderWithoutADateCountsAsNew() {
        let unknown = folder("unknown/target", gigabytes: 9, usedDaysAgo: nil)
        XCTAssertTrue(ImmediateCleanup(artifacts: [unknown], volume: disk(freeGigabytes: 200), now: now).isEmpty)
        XCTAssertEqual(ImmediateCleanup(artifacts: [unknown], volume: disk(freeGigabytes: 1), now: now).expected, [unknown])
    }
}

/// Free Space Now in the app: one call, no review, and the delete starts at once.
@MainActor
final class FreeSpaceNowTests: XCTestCase {
    private let megabyte = 1 << 20

    private func target(
        in fixture: ModelFixture, project: String, megabytes: Int, usedDaysAgo days: Double
    ) throws -> Artifact {
        let target = fixture.url.appendingPathComponent("\(project)/target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("[workspace]".utf8).write(to: target.deletingLastPathComponent().appendingPathComponent("Cargo.toml"))
        try Data(repeating: 7, count: megabytes * megabyte).write(to: target.appendingPathComponent("output"))
        return Artifact(kind: .rustTarget, path: target.path,
                        projectPath: target.deletingLastPathComponent().path,
                        allocatedBytes: Int64(megabytes * megabyte), createdAt: nil,
                        modifiedAt: Date().addingTimeInterval(-days * 24 * 60 * 60),
                        fileIdentity: try ArtifactFileIdentity.capture(at: target))
    }

    private func save(_ artifacts: [Artifact], in fixture: ModelFixture) throws {
        var snapshot = DiskSnapshot.empty
        snapshot.artifacts = artifacts
        try fixture.store.save(snapshot)
    }

    private func disk(freeBytes: Int64) -> VolumeSnapshot {
        VolumeSnapshot(name: "Disk", totalBytes: 200_000_000_000, availableBytes: freeBytes, measuredAt: Date())
    }

    func testItDeletesUnusedFoldersWithoutAReviewAndKeepsTheNewOnes() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let unused = try target(in: fixture, project: "unused", megabytes: 1, usedDaysAgo: 30)
        let today = try target(in: fixture, project: "today", megabytes: 1, usedDaysAgo: 0.1)
        try save([unused, today], in: fixture)
        let model = fixture.model(volume: disk(freeBytes: 100_000_000_000))
        model.refreshVolume()

        await model.freeSpaceNow()

        XCTAssertNil(model.review)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: today.url.appendingPathComponent("output").path))
        XCTAssertEqual(model.snapshot.artifacts.map(\.id), [today.id])
        XCTAssertEqual(model.run?.phase, .finished)
        XCTAssertEqual(model.run?.failures, [])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(model.run).removedBytes, Int64(megabyte))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: unused.projectURL.appendingPathComponent("Cargo.toml").path))
    }

    func testAFolderThatGitWasAskedAboutBeforehandIsDeletedWithoutStartingGit() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let unused = try target(in: fixture, project: "unused", megabytes: 1, usedDaysAgo: 30)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", unused.projectPath, "init", "-q"]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        try save([unused], in: fixture)
        let model = fixture.model(volume: disk(freeBytes: 100_000_000_000))
        model.refreshVolume()

        await model.askGitAboutUnusedFolders()
        // Git stops with an error on this configuration. A folder that still needed Git
        // would stay. The index file is not touched.
        try Data("not a configuration".utf8).write(
            to: unused.projectURL.appendingPathComponent(".git/config"))
        await model.freeSpaceNow()

        XCTAssertEqual(model.run?.failures, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path))
    }

    func testOnAFullDiskItDeletesNewFoldersOldestFirstAndStopsWhenThereIsRoom() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let threeDays = try target(in: fixture, project: "three-days", megabytes: 1, usedDaysAgo: 3)
        let yesterday = try target(in: fixture, project: "yesterday", megabytes: 1, usedDaysAgo: 1)
        let today = try target(in: fixture, project: "today", megabytes: 1, usedDaysAgo: 0.1)
        try save([today, yesterday, threeDays], in: fixture)
        // The disk has room from 20 GB free. One and a half megabytes are missing.
        let model = fixture.model(volume: disk(freeBytes: 20_000_000_000 - Int64(megabyte * 3 / 2)))
        model.refreshVolume()
        XCTAssertEqual(model.pressure, .low)

        await model.freeSpaceNow()

        XCTAssertFalse(FileManager.default.fileExists(atPath: threeDays.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: yesterday.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: today.url.appendingPathComponent("output").path))
        XCTAssertEqual(model.snapshot.artifacts.map(\.id), [today.id])
        XCTAssertEqual(model.run?.failures, [])
    }

    func testItDoesNotWaitForARunningScan() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let unused = try target(in: fixture, project: "unused", megabytes: 1, usedDaysAgo: 30)
        try save([unused], in: fixture)
        // A scan that takes a second to stop after it is told to.
        let model = fixture.model(
            locator: ProjectLocator(indexedPaths: { _ in
                while !Task.isCancelled { Thread.sleep(forTimeInterval: 0.01) }
                Thread.sleep(forTimeInterval: 1)
                throw CancellationError()
            }),
            volume: disk(freeBytes: 100_000_000_000))
        defer { model.cancelScan() }
        model.refreshVolume()
        model.startScan()
        XCTAssertTrue(model.isScanning)

        let started = Date()
        let cleanup = Task { await model.freeSpaceNow() }
        while FileManager.default.fileExists(atPath: unused.path), Date().timeIntervalSince(started) < 5 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let deletedAfter = Date().timeIntervalSince(started)
        await cleanup.value

        XCTAssertLessThan(deletedAfter, 0.5, "The folder must be gone before the scan has stopped")
        XCTAssertEqual(model.run?.phase, .finished)
    }

    func testItDoesNothingDuringSetupOrWhenThereIsNothingUnused() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let unused = try target(in: fixture, project: "unused", megabytes: 1, usedDaysAgo: 30)
        try save([unused], in: fixture)
        let model = fixture.model(volume: disk(freeBytes: 100_000_000_000))
        model.refreshVolume()
        model.isShowingSetup = true
        await model.freeSpaceNow()
        XCTAssertTrue(FileManager.default.fileExists(atPath: unused.path))
        XCTAssertNil(model.run)
    }

    func testOpeningTheWindowOnAFullDiskDoesNotStartAScanWhenThereIsSomethingToDelete() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let unused = try target(in: fixture, project: "unused", megabytes: 1, usedDaysAgo: 30)
        try save([unused], in: fixture)
        let model = fixture.model(volume: disk(freeBytes: 1_000_000_000))
        model.refreshVolume()
        XCTAssertEqual(model.pressure, .critical)

        model.scanIfOutdated()

        XCTAssertFalse(model.isScanning)
    }
}

/// When the "disk is almost full" alert is posted.
final class DiskAlertScheduleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testTheAlertIsDueOnceWhenTheDiskBecomesAlmostFull() {
        var schedule = DiskAlertSchedule()
        XCTAssertFalse(schedule.isDue(pressure: .low, canFree: true, now: start))
        XCTAssertTrue(schedule.isDue(pressure: .critical, canFree: true, now: start.addingTimeInterval(2)))
        XCTAssertFalse(schedule.isDue(pressure: .critical, canFree: true, now: start.addingTimeInterval(4)))
        XCTAssertFalse(schedule.isDue(pressure: .critical, canFree: true, now: start.addingTimeInterval(3600)))
    }

    func testTheAlertIsDueAgainWhenTheDiskFillsUpASecondTime() {
        var schedule = DiskAlertSchedule()
        XCTAssertTrue(schedule.isDue(pressure: .critical, canFree: true, now: start))
        XCTAssertFalse(schedule.isDue(pressure: .fine, canFree: true, now: start.addingTimeInterval(60)))
        XCTAssertTrue(schedule.isDue(pressure: .critical, canFree: true, now: start.addingTimeInterval(3600)))
    }

    func testFreeSpaceThatMovesAroundTheLimitDoesNotRepeatTheAlertWithinTenMinutes() {
        var schedule = DiskAlertSchedule()
        XCTAssertTrue(schedule.isDue(pressure: .critical, canFree: true, now: start))
        XCTAssertFalse(schedule.isDue(pressure: .low, canFree: true, now: start.addingTimeInterval(10)))
        XCTAssertFalse(schedule.isDue(pressure: .critical, canFree: true, now: start.addingTimeInterval(20)))
    }

    func testNoAlertWhenThereIsNothingToFree() {
        var schedule = DiskAlertSchedule()
        XCTAssertFalse(schedule.isDue(pressure: .critical, canFree: false, now: start))
    }
}
