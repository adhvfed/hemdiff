import Combine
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

    private let hour: TimeInterval = 60 * 60

    func testFoldersOlderThanTheMinimumAgeAreDeletedLargestFirst() {
        let small = folder("a/target", gigabytes: 2, usedDaysAgo: 30)
        let large = folder("b/target", gigabytes: 9, usedDaysAgo: 2)
        let today = folder("c/target", gigabytes: 50, usedDaysAgo: 0.5)
        let plan = ImmediateCleanup(artifacts: [small, today, large], minimumAge: 24 * hour, now: now)
        XCTAssertEqual(plan.folders, [large, small])
        XCTAssertEqual(plan.expectedBytes, 11 * gigabyte)
        XCTAssertFalse(plan.isEmpty)
    }

    func testAYoungerMinimumAgeDeletesMoreAndNeverWhatIsNewerThanIt() {
        let halfHour = folder("a/target", gigabytes: 3, usedDaysAgo: 0.5 / 24)
        let fiveMinutes = folder("b/target", gigabytes: 7, usedDaysAgo: 5.0 / (24 * 60))
        XCTAssertEqual(
            ImmediateCleanup(artifacts: [halfHour, fiveMinutes], minimumAge: 10 * 60, now: now).folders, [halfHour])
        XCTAssertTrue(
            ImmediateCleanup(artifacts: [halfHour, fiveMinutes], minimumAge: hour, now: now).isEmpty)
    }

    func testAnyAgeDeletesEverythingAlsoAFolderWithoutADate() {
        let unknown = folder("a/target", gigabytes: 1, usedDaysAgo: nil)
        let now = folder("b/target", gigabytes: 2, usedDaysAgo: 0)
        XCTAssertEqual(ImmediateCleanup(artifacts: [unknown, now], minimumAge: 0, now: self.now).folders, [now, unknown])
        XCTAssertTrue(ImmediateCleanup(artifacts: [unknown], minimumAge: 10 * 60, now: self.now).isEmpty)
    }

    func testTheDefaultAgeIsHalfAnHour() {
        let fortyMinutes = folder("a/target", gigabytes: 1, usedDaysAgo: 40.0 / (24 * 60))
        let twentyMinutes = folder("b/target", gigabytes: 1, usedDaysAgo: 20.0 / (24 * 60))
        XCTAssertEqual(ImmediateCleanup(artifacts: [fortyMinutes, twentyMinutes], now: now).folders, [fortyMinutes])
    }

    func testTheQueueStartsWithTheLargestFolderThatCanStartAtOnce() {
        let target = folder("project/target", gigabytes: 30, usedDaysAgo: 20)
        let derivedData = folder("DerivedData/App-abc", .xcodeDerivedData, gigabytes: 4, usedDaysAgo: 20)
        let modules = folder("project/node_modules", .nodeModules, gigabytes: 1, usedDaysAgo: 20)
        let plan = ImmediateCleanup(artifacts: [modules, target, derivedData], now: now)
        XCTAssertEqual(plan.queue { _ in true }, [target, derivedData, modules])
        XCTAssertEqual(plan.queue { $0.id != target.id }, [derivedData, target, modules])
        XCTAssertEqual(plan.queue { _ in false }, [target, derivedData, modules])
    }

    func testTheCacheOfAnOpenAppIsLeftAlone() {
        let open = folder("Library/Caches/com.example.Editor", .appCache, gigabytes: 3, usedDaysAgo: 20)
        let helper = folder("Library/Caches/com.example.Editor.helper", .appCache, gigabytes: 2, usedDaysAgo: 20)
        let closed = folder("Library/Caches/org.other.Tool", .appCache, gigabytes: 1, usedDaysAgo: 20)
        let plan = ImmediateCleanup(
            artifacts: [open, helper, closed], appsRunning: ["com.example.Editor"], now: now)
        XCTAssertEqual(plan.folders, [closed])
    }

    func testTheAmountsSayWhatEachAgeWouldDelete() {
        let month = folder("a/target", gigabytes: 1, usedDaysAgo: 40)
        let twoDays = folder("b/target", gigabytes: 2, usedDaysAgo: 2)
        let twoHours = folder("c/target", gigabytes: 4, usedDaysAgo: 2.0 / 24)
        let fiveMinutes = folder("d/target", gigabytes: 8, usedDaysAgo: 5.0 / (24 * 60))
        let amounts = ImmediateCleanup.amounts(artifacts: [month, twoDays, twoHours, fiveMinutes], now: now)
        XCTAssertEqual(amounts.map(\.age), ImmediateCleanup.ages)
        func bytes(_ age: TimeInterval) -> Int64? { amounts.first { $0.age == age }?.bytes }
        XCTAssertEqual(bytes(0), 15 * gigabyte)
        XCTAssertEqual(bytes(10 * 60), 7 * gigabyte)
        XCTAssertEqual(bytes(hour), 7 * gigabyte)
        XCTAssertEqual(bytes(3 * hour), 3 * gigabyte)
        XCTAssertEqual(bytes(24 * hour), 3 * gigabyte)
        XCTAssertEqual(bytes(7 * 24 * hour), 1 * gigabyte)
        XCTAssertEqual(bytes(30 * 24 * hour), 1 * gigabyte)
        XCTAssertEqual(amounts.first { $0.age == 24 * hour }?.folders, 2)
    }

    func testAgeWording() {
        XCTAssertEqual(AgeText.short(0), "Any")
        XCTAssertEqual(AgeText.short(30 * 60), "30 min")
        XCTAssertEqual(AgeText.short(12 * hour), "12 h")
        XCTAssertEqual(AgeText.short(7 * 24 * hour), "1 wk")
        XCTAssertEqual(AgeText.short(30 * 24 * hour), "1 mo")
        XCTAssertEqual(AgeText.long(hour), "1 hour")
        XCTAssertEqual(AgeText.long(3 * 24 * hour), "3 days")
        XCTAssertEqual(AgeText.condition(30 * 60), "last written to more than 30 minutes ago")
        XCTAssertEqual(AgeText.condition(0), "of any age")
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
        // The dates on disk say the same as the saved list. The file comes first, because
        // writing it gave the folder a new date.
        let written = Date().addingTimeInterval(-days * 24 * 60 * 60)
        for path in [target.appendingPathComponent("output").path, target.path] {
            try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: path)
        }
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
        let today = try target(in: fixture, project: "today", megabytes: 1, usedDaysAgo: 10.0 / (24 * 60))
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

    func testADiskReadingIsNotAChangeOfTheModelThatEveryViewWatches() throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let model = fixture.model(volume: disk(freeBytes: 100_000_000_000))
        var modelChanges = 0
        var diskChanges = 0
        let modelWatch = model.objectWillChange.sink { modelChanges += 1 }
        let diskWatch = model.disk.objectWillChange.sink { diskChanges += 1 }
        defer { modelWatch.cancel(); diskWatch.cancel() }

        model.refreshVolume()
        model.refreshVolume()

        XCTAssertEqual(model.volume?.availableBytes, 100_000_000_000)
        XCTAssertEqual(modelChanges, 0, "The list of folders must not be drawn again for a disk reading")
        XCTAssertEqual(diskChanges, 1, "The second reading says the same, so nothing is drawn for it")
    }

    func testTheFreeSpaceIsAnimatedOnlyForAChangeThatCanBeSeen() {
        let space = DiskSpace()
        space.record(disk(freeBytes: 20_000_000_000))
        XCTAssertFalse(space.changedVisibly, "The first reading is no change")

        space.record(disk(freeBytes: 20_030_000_000))
        XCTAssertFalse(space.changedVisibly, "A disk in use changes this much between two readings")

        space.record(disk(freeBytes: 22_000_000_000))
        XCTAssertTrue(space.changedVisibly, "A cleanup freed 2 GB")

        space.record(disk(freeBytes: 21_990_000_000))
        XCTAssertFalse(space.changedVisibly)
    }

    func testViewsDrawnShortlyAfterEachOtherShareOneAnswerAboutTheOpenApps() throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        var questions = 0
        let model = AppModel(
            volumeMonitor: VolumeMonitor(fixed: disk(freeBytes: 100_000_000_000)),
            snapshotStore: fixture.store, cleanup: InteractiveCleanup(coordinationDirectory: fixture.url.appendingPathComponent("coordination")),
            tempLeftovers: nil,
            openApps: { questions += 1; return [] },
            homeDirectory: fixture.url, defaults: fixture.defaults, startsAutomatically: false)

        _ = model.immediateCleanup
        _ = model.ageAmounts
        _ = model.immediateCleanup

        XCTAssertEqual(questions, 1)
    }

    func testGitIsAskedAgainWhenTheIndexChangedOrThePauseHasPassed() throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", fixture.url.path, "init", "-q"]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        let before = try XCTUnwrap(GitIndexStamp.current(forFolderAt: fixture.url))
        try Data("index".utf8).write(to: fixture.url.appendingPathComponent(".git/index"))
        let after = try XCTUnwrap(GitIndexStamp.current(forFolderAt: fixture.url))
        let asked = Date()
        let question = GitQuestion(index: before, askedAt: asked)

        XCTAssertTrue(question.stillStands(for: before, at: asked.addingTimeInterval(60)))
        XCTAssertFalse(question.stillStands(for: after, at: asked.addingTimeInterval(60)))
        XCTAssertFalse(question.stillStands(for: before, at: asked.addingTimeInterval(GitQuestion.pause + 1)))
    }

    func testTheChosenAgeDecidesWhatIsDeletedAlsoOnADiskThatIsAlmostFull() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let threeDays = try target(in: fixture, project: "three-days", megabytes: 1, usedDaysAgo: 3)
        let twoHours = try target(in: fixture, project: "two-hours", megabytes: 1, usedDaysAgo: 2.0 / 24)
        let today = try target(in: fixture, project: "today", megabytes: 1, usedDaysAgo: 0.01)
        try save([today, twoHours, threeDays], in: fixture)
        let model = fixture.model(volume: disk(freeBytes: 1_000_000_000))
        model.refreshVolume()
        XCTAssertEqual(model.pressure, .critical)
        model.minimumAge = 60 * 60

        await model.freeSpaceNow()

        XCTAssertFalse(FileManager.default.fileExists(atPath: threeDays.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: twoHours.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: today.url.appendingPathComponent("output").path))
        XCTAssertEqual(model.snapshot.artifacts.map(\.id), [today.id])
        XCTAssertEqual(model.run?.failures, [])
    }

    func testAFolderThatABuildWroteToAfterTheScanIsLeftAlone() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        // The saved list says both folders are a month old. A build has written to one since.
        let idle = try target(in: fixture, project: "idle", megabytes: 1, usedDaysAgo: 30)
        let building = try target(in: fixture, project: "building", megabytes: 1, usedDaysAgo: 30)
        let deep = building.url.appendingPathComponent("debug/deps/a/b")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("object".utf8).write(to: deep.appendingPathComponent("unit.o"))
        try save([idle, building], in: fixture)
        let model = fixture.model(volume: disk(freeBytes: 100_000_000_000))
        model.refreshVolume()

        await model.freeSpaceNow()

        XCTAssertFalse(FileManager.default.fileExists(atPath: idle.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: deep.appendingPathComponent("unit.o").path))
        XCTAssertEqual(model.run?.leftInUse, 1)
        XCTAssertEqual(model.run?.failures, [])
        XCTAssertEqual(model.snapshot.artifacts.map(\.id), [building.id])
        XCTAssertTrue(model.immediateCleanup.isEmpty, "The list has the new date, so the folder is not offered again")
    }

    func testChoosingAnAgeUnchecksFoldersTheListNoLongerShows() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let old = try target(in: fixture, project: "old", megabytes: 1, usedDaysAgo: 30)
        let today = try target(in: fixture, project: "today", megabytes: 1, usedDaysAgo: 0.1)
        try save([old, today], in: fixture)
        let model = fixture.model(volume: disk(freeBytes: 100_000_000_000))
        model.minimumAge = 0
        model.select([old, today])
        XCTAssertEqual(model.selectedArtifactIDs, [old.id, today.id])

        model.minimumAge = 24 * 60 * 60

        XCTAssertEqual(model.selectedArtifactIDs, [old.id])
        XCTAssertEqual(model.minimumAge, 24 * 60 * 60)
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

    func testOpeningTheWindowOnAFullDiskStillScansAnOutdatedList() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let unused = try target(in: fixture, project: "unused", megabytes: 1, usedDaysAgo: 30)
        try save([unused], in: fixture)
        let model = fixture.model(volume: disk(freeBytes: 1_000_000_000))
        model.refreshVolume()
        XCTAssertEqual(model.pressure, .critical)

        model.scanIfOutdated()
        defer { model.cancelScan() }

        XCTAssertTrue(model.isScanning, "On a full disk the list must be true, or the delete works from folders that are gone")
    }

    func testAFolderBuiltAgainSinceTheScanIsDeleted() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let scanned = try target(in: fixture, project: "rebuilt", megabytes: 1, usedDaysAgo: 30)
        // Something deleted the folder after the scan, and a build created it again.
        let rebuilt = scanned.projectURL.appendingPathComponent("rebuilt")
        try FileManager.default.createDirectory(at: rebuilt, withIntermediateDirectories: true)
        try Data(repeating: 7, count: megabyte).write(to: rebuilt.appendingPathComponent("output"))
        try FileManager.default.removeItem(at: scanned.url)
        try FileManager.default.moveItem(at: rebuilt, to: scanned.url)
        try save([scanned], in: fixture)
        let model = fixture.model(volume: disk(freeBytes: 100_000_000_000))
        model.refreshVolume()

        await model.delete([scanned], worktrees: [])

        XCTAssertFalse(FileManager.default.fileExists(atPath: scanned.path))
        XCTAssertEqual(model.run?.failures, [])
        XCTAssertEqual(model.run?.removedCount, 1)
    }

    func testAFolderThatIsAlreadyGoneCountsAsDeleted() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let gone = try target(in: fixture, project: "gone", megabytes: 1, usedDaysAgo: 30)
        try FileManager.default.removeItem(at: gone.url)
        try save([gone], in: fixture)
        let model = fixture.model(volume: disk(freeBytes: 100_000_000_000))
        model.refreshVolume()

        await model.freeSpaceNow()

        XCTAssertEqual(model.run?.failures, [])
        XCTAssertTrue(model.snapshot.artifacts.isEmpty)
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

/// What exited programs left in the temp folder: listed in the app, and deleted by it.
@MainActor
final class LeftoverCleanupTests: XCTestCase {
    private let megabyte = 1 << 20

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    /// A model that reads the fixture's temp folder. `running` says which programs run.
    private func model(_ fixture: ModelFixture, running: RunningPrograms = RunningPrograms()) -> AppModel {
        fixture.model(tempLeftovers: TempLeftovers(folder: fixture.tempFolder, isRunning: { running.contains($0) }))
    }

    /// A model that reads the fixture's temp folder, where no program runs and `question`
    /// can hold a read or a delete.
    private func model(_ fixture: ModelFixture, holding question: HeldQuestion) -> AppModel {
        fixture.model(tempLeftovers: TempLeftovers(folder: fixture.tempFolder, isRunning: { _ in
            question.ask()
            return false
        }))
    }

    private func unusedTarget(in fixture: ModelFixture) throws -> Artifact {
        let target = fixture.url.appendingPathComponent("unused/target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("[workspace]".utf8).write(to: target.deletingLastPathComponent().appendingPathComponent("Cargo.toml"))
        try Data(repeating: 7, count: megabyte).write(to: target.appendingPathComponent("output"))
        let written = Date().addingTimeInterval(-30 * 24 * 60 * 60)
        for path in [target.appendingPathComponent("output").path, target.path] {
            try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: path)
        }
        let artifact = Artifact(
            kind: .rustTarget, path: target.path, projectPath: target.deletingLastPathComponent().path,
            allocatedBytes: Int64(megabyte), createdAt: nil, modifiedAt: written,
            fileIdentity: try ArtifactFileIdentity.capture(at: target))
        var snapshot = DiskSnapshot.empty
        snapshot.artifacts = [artifact]
        try fixture.store.save(snapshot)
        return artifact
    }

    func testTheLeftoversOfExitedProgramsAreListedWithTheirSize() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        try fixture.onnxLeftovers(ofProcess: 4001)
        try fixture.onnxLeftovers(ofProcess: 4002)
        try Data("notes".utf8).write(to: fixture.tempFolder.appendingPathComponent("notes.txt"))
        let model = model(fixture, running: RunningPrograms([4002]))
        XCTAssertEqual(model.freeableBytes(.leftovers), 0)

        await model.refreshLeftovers()

        XCTAssertEqual(model.leftovers.map(\.kind), [.onnxRuntimeModel])
        XCTAssertEqual(model.leftovers.items, 2, "The file and the folder of the program that exited")
        XCTAssertGreaterThanOrEqual(model.leftovers.bytes, 2 * 8192)
        XCTAssertEqual(model.freeableBytes(.leftovers), model.leftovers.bytes)
        XCTAssertEqual(model.freeableBytes, model.leftovers.bytes)
        XCTAssertEqual(model.immediateCleanup.expectedBytes, model.leftovers.bytes)
        XCTAssertFalse(model.immediateCleanup.isEmpty)
    }

    func testOpeningTheWindowReadsTheTempFolder() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        try fixture.onnxLeftovers(ofProcess: 4001)
        let model = model(fixture)

        model.scanIfOutdated()
        let deadline = Date().addingTimeInterval(30)
        while (model.leftovers.isEmpty || model.isScanning) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(model.leftovers.items, 2)
    }

    func testLeftoversAreOneCardWithARowForEachKind() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        try fixture.onnxLeftovers(ofProcess: 4001)
        let model = model(fixture)
        await model.refreshLeftovers()
        let leftovers = model.leftovers

        let all = CleanupList.groups(artifacts: [], worktrees: [], leftovers: leftovers, category: nil, search: "")
        XCTAssertEqual(all.map(\.title), ["Leftovers in the temp folder"])
        XCTAssertEqual(all.first?.leftovers, leftovers)
        XCTAssertEqual(all.first?.bytes, leftovers.bytes)
        XCTAssertEqual(all.first?.count, 1)

        func cards(_ category: CleanupCategory?, _ search: String) -> Int {
            CleanupList.groups(artifacts: [], worktrees: [], leftovers: leftovers, category: category, search: search).count
        }
        XCTAssertEqual(cards(.leftovers, ""), 1)
        XCTAssertEqual(cards(.caches, ""), 0)
        XCTAssertEqual(cards(nil, "onnx"), 1)
        XCTAssertEqual(cards(nil, "temp folder"), 1)
        XCTAssertEqual(cards(nil, "node_modules"), 0)

        let lines = CleanupList.lines(for: all, collapsed: [], showingKept: [])
        XCTAssertEqual(lines.map(\.id), ["header:leftovers", "leftover:onnxRuntimeModel"])
        XCTAssertEqual(lines.last?.endsCard, true)
    }

    func testFreeNowDeletesLeftoversAndKeepsTheFilesOfAProgramThatRuns() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let gone = try fixture.onnxLeftovers(ofProcess: 4001)
        let inUse = try fixture.onnxLeftovers(ofProcess: 4002)
        let other = fixture.tempFolder.appendingPathComponent("notes.txt").path
        try Data("notes".utf8).write(to: URL(fileURLWithPath: other))
        let model = model(fixture, running: RunningPrograms([4002]))
        await model.refreshLeftovers()

        await model.freeSpaceNow()

        XCTAssertEqual(gone.filter(exists), [])
        XCTAssertEqual(inUse.filter(exists), inUse)
        XCTAssertTrue(exists(other))
        let run = try XCTUnwrap(model.run)
        XCTAssertEqual(run.phase, .finished)
        XCTAssertEqual(run.itemCount, 2)
        XCTAssertEqual(run.removedCount, 2)
        XCTAssertGreaterThanOrEqual(run.removedBytes, 2 * 8192)
        XCTAssertEqual(run.failures, [])
        XCTAssertFalse(run.wasStopped)
        XCTAssertEqual(model.leftovers, [])
        XCTAssertEqual(model.freeableBytes(.leftovers), 0)
        XCTAssertFalse(model.isDeleting)
    }

    func testFreeNowDeletesFoldersAndLeftoversInOneRun() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let target = try unusedTarget(in: fixture)
        let leftovers = try fixture.onnxLeftovers(ofProcess: 4001)
        let model = model(fixture)
        await model.refreshLeftovers()
        XCTAssertEqual(model.immediateCleanup.expectedBytes, Int64(megabyte) + model.leftovers.bytes)

        await model.freeSpaceNow()

        XCTAssertFalse(exists(target.path))
        XCTAssertEqual(leftovers.filter(exists), [])
        let run = try XCTUnwrap(model.run)
        XCTAssertEqual(run.itemCount, 3)
        XCTAssertEqual(run.removedCount, 3)
        XCTAssertGreaterThanOrEqual(run.removedBytes, Int64(megabyte) + 2 * 8192)
        XCTAssertEqual(run.failures, [])
    }

    func testALeftoverWhoseProgramRunsAgainIsKept() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let leftovers = try fixture.onnxLeftovers(ofProcess: 4001)
        let running = RunningPrograms()
        let model = model(fixture, running: running)
        await model.refreshLeftovers()
        XCTAssertEqual(model.leftovers.items, 2)
        // A new program received the process ID after the list was read.
        running.set([4001])

        await model.freeSpaceNow()

        XCTAssertEqual(leftovers.filter(exists), leftovers)
        let run = try XCTUnwrap(model.run)
        XCTAssertEqual(run.removedCount, 0)
        XCTAssertEqual(run.removedBytes, 0)
        XCTAssertEqual(run.failures, [])
        XCTAssertEqual(model.leftovers, [], "The files of a program that runs are no leftovers")
    }

    func testALeftoverThatAppearedAfterTheListWasReadStaysUntilItIsListed() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let first = try fixture.onnxLeftovers(ofProcess: 4001)
        let model = model(fixture)
        await model.refreshLeftovers()
        let later = try fixture.onnxLeftovers(ofProcess: 4003)

        await model.freeSpaceNow()

        XCTAssertEqual(first.filter(exists), [])
        XCTAssertEqual(later.filter(exists), later, "The button counted two leftovers, so two are deleted")
        XCTAssertEqual(model.run?.itemCount, 2)
        XCTAssertEqual(model.run?.removedCount, 2)
        XCTAssertEqual(model.leftovers.items, 2, "After the delete the list shows the two that appeared")
    }

    func testAReadThatStartedBeforeADeleteDoesNotBringTheDeletedLeftoversBack() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let leftovers = try fixture.onnxLeftovers(ofProcess: 4001)
        let question = HeldQuestion()
        let model = model(fixture, holding: question)
        await model.refreshLeftovers()
        XCTAssertEqual(model.leftovers.items, 2)

        // This read has listed the folder and waits. It holds the two leftovers.
        question.holdNext()
        let earlyRead = Task { await model.refreshLeftovers() }
        try await question.waitUntilHeld()
        await model.freeSpaceNow()
        XCTAssertEqual(leftovers.filter(exists), [])
        question.release()
        await earlyRead.value

        XCTAssertEqual(model.leftovers, [], "The list shows what is in the folder after the delete")
        XCTAssertEqual(model.freeableBytes(.leftovers), 0)
    }

    func testAfterStopTheListShowsTheLeftoversThatRemain() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let leftovers = try fixture.onnxLeftovers(ofProcess: 4001)
        let question = HeldQuestion()
        let model = model(fixture, holding: question)
        // The folder is read again after a cleanup, also when the list is not kept up to date.
        model.scansAutomatically = false
        await model.refreshLeftovers()

        // The delete waits before its first leftover, and Stop is pressed there.
        question.holdNext()
        let cleanup = Task { await model.freeSpaceNow() }
        try await question.waitUntilHeld()
        model.stopCleanup()
        question.release()
        await cleanup.value

        XCTAssertEqual(leftovers.filter(exists), leftovers)
        let run = try XCTUnwrap(model.run)
        XCTAssertEqual(run.phase, .finished)
        XCTAssertTrue(run.wasStopped)
        XCTAssertEqual(run.removedCount, 0)
        let deadline = Date().addingTimeInterval(30)
        while model.leftovers.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.leftovers.items, 2)
    }

    func testTryAgainAsksAboutTheKindOfALeftoverThatCouldNotBeDeleted() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let file = URL(fileURLWithPath: try fixture.onnxLeftovers(ofProcess: 4001)[0])
        let model = model(fixture)
        await model.refreshLeftovers()
        // Another file received the name of the model file after the list was read.
        let other = fixture.url.appendingPathComponent("other")
        try Data(repeating: 5, count: 8192).write(to: other)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: other, to: file)

        await model.freeSpaceNow()

        XCTAssertTrue(exists(file.path), "A file that the button did not count is not deleted")
        let run = try XCTUnwrap(model.run)
        XCTAssertEqual(run.removedCount, 1)
        XCTAssertEqual(run.failures.map(\.name), [file.lastPathComponent])
        XCTAssertEqual(model.leftovers.items, 1, "The other file is a leftover too, and is now listed")

        model.retryFailures()
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.leftovers, model.leftovers)
        XCTAssertEqual(review.leftoverItems.map(\.name), [file.lastPathComponent])
        await model.delete(review)

        XCTAssertFalse(exists(file.path))
        XCTAssertEqual(model.run?.failures, [])
    }

    func testLeftoversThatHoldNoDataAreNotListed() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.tempFolder, withIntermediateDirectories: true)
        let name = "onnxruntime-\(UUID().uuidString)-4001-1A2B3C4D.model.mlmodel"
        try Data().write(to: fixture.tempFolder.appendingPathComponent(name))
        let model = model(fixture)

        await model.refreshLeftovers()

        XCTAssertEqual(model.leftovers, [])
        XCTAssertTrue(model.immediateCleanup.isEmpty, "Deleting an empty file frees nothing")
    }

    func testACheckedKindOfLeftoverIsDeletedAfterTheQuestion() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let target = try unusedTarget(in: fixture)
        let leftovers = try fixture.onnxLeftovers(ofProcess: 4001)
        let model = model(fixture)
        await model.refreshLeftovers()
        let kind = try XCTUnwrap(model.leftovers.first)

        model.toggleSelection(kind)
        XCTAssertEqual(model.selectedCount, 1)
        XCTAssertEqual(model.selectedBytes, kind.allocatedBytes)
        model.requestCleanupOfSelection()
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.leftovers, [kind])
        XCTAssertEqual(review.leftoverItems.count, 2)
        XCTAssertEqual(review.artifacts, [])
        XCTAssertEqual(review.bytes, kind.allocatedBytes)
        XCTAssertEqual(leftovers.filter(exists), leftovers, "Nothing is deleted before the answer")

        await model.delete(review)

        XCTAssertEqual(leftovers.filter(exists), [])
        XCTAssertTrue(exists(target.path), "The folder was not checked")
        XCTAssertEqual(model.run?.removedCount, 2)
        XCTAssertEqual(model.selectedLeftoverKinds, [])
        XCTAssertEqual(model.selectedCount, 0)
    }

    func testFreeNowWithoutLeftoversSaysNothingAboutTheTempFolder() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.tempFolder, withIntermediateDirectories: true)
        let keep = fixture.tempFolder.appendingPathComponent("notes.txt").path
        try Data("notes".utf8).write(to: URL(fileURLWithPath: keep))
        let target = try unusedTarget(in: fixture)
        let model = model(fixture)
        await model.refreshLeftovers()
        XCTAssertEqual(model.immediateCleanup.leftovers, [])

        await model.freeSpaceNow()

        XCTAssertFalse(exists(target.path))
        XCTAssertTrue(exists(keep))
        XCTAssertEqual(model.run?.itemCount, 1)
    }
}
