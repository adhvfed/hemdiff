import AppKit
import Foundation
import XCTest
@testable import DiskSift

@MainActor
final class AppModelTests: XCTestCase {
    func testScanReviewCleanupAndReloadPreserveProjectSources() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let project = fixture.url.appendingPathComponent("project")
        let target = project.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let manifest = project.appendingPathComponent("Cargo.toml")
        let source = project.appendingPathComponent("main.rs")
        let sourceBytes = Data("fn main() {}\n".utf8)
        try Data("[workspace]\n".utf8).write(to: manifest)
        try sourceBytes.write(to: source)
        try Data(repeating: 42, count: 8192).write(to: target.appendingPathComponent("build-output"))

        let model = fixture.model()
        model.addScanRoot(project)
        model.startScan()
        try await waitForScan(model)
        defer {
            if let path = model.snapshot.content.indexPath {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        let artifact = try XCTUnwrap(model.snapshot.artifacts.first { $0.path == target.path })
        XCTAssertGreaterThan(artifact.allocatedBytes, 0)
        model.requestCleanup([artifact])
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path), "Review must not delete")

        await model.delete([artifact], worktrees: [])

        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifest.path))
        XCTAssertNil(model.review)
        XCTAssertFalse(model.isReviewingDeletion)
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.snapshot.artifacts.contains { $0.id == artifact.id })
        let restored = fixture.model()
        XCTAssertFalse(restored.snapshot.artifacts.contains { $0.id == artifact.id })
        XCTAssertEqual(restored.snapshot.artifacts, model.snapshot.artifacts)
        XCTAssertEqual(restored.snapshot.content.indexPath, model.snapshot.content.indexPath)
        let restoredPaths = Set(restored.snapshot.content.summaries.flatMap(\.largestItems).map(\.path))
        XCTAssertTrue(restoredPaths.contains(source.path))
        XCTAssertTrue(restoredPaths.contains(manifest.path))
        XCTAssertFalse(restoredPaths.contains { $0 == target.path || $0.hasPrefix(target.path + "/") })
    }

    func testCancellationRetainsScanSlotUntilWorkerExitsAndAllowsRescan() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let model = fixture.model()
        model.startScan()
        model.cancelScan()
        XCTAssertTrue(model.isScanning)
        model.startScan() // Must not replace the cancelled worker.
        try await waitForScan(model)
        XCTAssertEqual(model.snapshot.finishedAt, .distantPast)
        model.startScan()
        try await waitForScan(model)
        XCTAssertNotEqual(model.snapshot.finishedAt, .distantPast)
        XCTAssertFalse(model.isSnapshotStale)
        model.addScanRoot(fixture.url.appendingPathComponent("new-root"))
        XCTAssertTrue(model.isSnapshotStale)
    }

    func testCleanupValidatesDuringScanAndCancelsScanBeforeDeleting() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let target = fixture.url.appendingPathComponent("project/target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("[workspace]".utf8).write(to: target.deletingLastPathComponent().appendingPathComponent("Cargo.toml"))
        var snapshot = DiskSnapshot.empty
        snapshot.artifacts = [Artifact(kind: .rustTarget, path: target.path,
            projectPath: target.deletingLastPathComponent().path, allocatedBytes: 0,
            createdAt: nil, modifiedAt: nil, fileIdentity: try ArtifactFileIdentity.capture(at: target))]
        try fixture.store.save(snapshot)
        let model = fixture.model(locator: ProjectLocator(indexedPaths: { _ in
            // Keep discovery active until cleanup cancels it.
            while !Task.isCancelled { Thread.sleep(forTimeInterval: 0.01) }
            throw CancellationError()
        }))
        defer { model.cancelScan() }
        model.startScan()
        model.requestCleanup(snapshot.artifacts)
        XCTAssertEqual(model.review?.artifacts, snapshot.artifacts)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isCleanupBlocked)
        XCTAssertTrue(model.isScanning, "The review must not wait for discovery")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        await model.delete(snapshot.artifacts, worktrees: [])
        XCTAssertTrue(model.isScanning, "The scan that the cleanup stopped must start again")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(model.snapshot.artifacts.isEmpty)
        XCTAssertTrue(try XCTUnwrap(fixture.store.load()).artifacts.isEmpty)
        XCTAssertEqual(model.snapshot.finishedAt, .distantPast, "Cancelled scan must not overwrite cleanup")
        XCTAssertNil(model.errorMessage)
    }

    func testQuickCleanupOpensFixedReviewWithoutDeletingAndBlocksScan() throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let target = fixture.url.appendingPathComponent("project/target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("[workspace]".utf8).write(to: target.deletingLastPathComponent().appendingPathComponent("Cargo.toml"))
        var snapshot = DiskSnapshot.empty
        snapshot.artifacts = [Artifact(kind: .rustTarget, path: target.path,
            projectPath: target.deletingLastPathComponent().path, allocatedBytes: 0,
            createdAt: nil, modifiedAt: nil, fileIdentity: try ArtifactFileIdentity.capture(at: target))]
        try fixture.store.save(snapshot)
        let model = fixture.model()
        model.isShowingSetup = true
        model.requestQuickCleanup()
        XCTAssertNil(model.review)
        model.isShowingSetup = false
        model.requestQuickCleanup()
        XCTAssertEqual(model.destination, .cleanup)
        XCTAssertEqual(model.review?.artifacts, snapshot.artifacts)
        XCTAssertTrue(model.isReviewingDeletion)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        model.deselectAll()
        XCTAssertEqual(model.review?.artifacts, snapshot.artifacts)
        model.startScan()
        XCTAssertFalse(model.isScanning)
    }

    func testQuickCleanupDoesNothingWithoutArtifacts() throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let model = fixture.model()
        model.requestQuickCleanup()
        XCTAssertNil(model.review)
        XCTAssertFalse(model.isReviewingDeletion)
        XCTAssertEqual(model.destination, .cleanup)
    }

    func testMenuBarReviewStaysInPanelAndCancellingAllowsScan() throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let target = fixture.url.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        var snapshot = DiskSnapshot.empty
        snapshot.artifacts = [Artifact(kind: .rustTarget, path: target.path,
            projectPath: fixture.url.path, allocatedBytes: 100, createdAt: nil, modifiedAt: nil,
            fileIdentity: try ArtifactFileIdentity.capture(at: target))]
        try fixture.store.save(snapshot)
        let model = fixture.model()
        model.destination = .files
        model.requestQuickCleanup(navigateToCleanup: false)
        XCTAssertEqual(model.destination, .files)
        XCTAssertEqual(model.review?.artifacts, snapshot.artifacts)
        XCTAssertTrue(model.isMenuBarCleanupReview)
        XCTAssertTrue(model.isReviewingDeletion)
        XCTAssertFalse(model.isCleanupBlocked, "Opening the review must not block a delete")
        model.cancelCleanupReview()
        XCTAssertNil(model.review)
        XCTAssertFalse(model.isReviewingDeletion)
        model.startScan()
        XCTAssertTrue(model.isScanning)
        model.cancelScan()
    }

    func testLaunchUsesStaleCacheWithoutScanningOrMeasuringTrash() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let snapshot = DiskSnapshot(schemaVersion: DiskSnapshot.currentSchemaVersion,
            roots: [fixture.url.path], startedAt: .distantPast,
            finishedAt: Date().addingTimeInterval(-AppModel.freshnessInterval - 1),
            filesVisited: 0, directoriesVisited: 0, errorsSkipped: 0, categories: [], artifacts: [])
        try fixture.store.save(snapshot)
        fixture.defaults.set(true, forKey: "setupCompleted")
        let model = fixture.model(locator: ProjectLocator(indexedPaths: { _ in
            XCTFail("Cached launches must not start discovery")
            return []
        }), startsAutomatically: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(model.isSnapshotStale)
        XCTAssertFalse(model.isShowingSetup)
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(model.snapshot, try fixture.store.load())
        XCTAssertEqual(model.trashSnapshot.measuredAt, .distantPast)
    }

    func testClosingMenuPanelCancelsOnlyItsOwnReview() throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let target = fixture.url.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let artifact = Artifact(kind: .rustTarget, path: target.path,
            projectPath: fixture.url.path, allocatedBytes: 0, createdAt: nil, modifiedAt: nil,
            fileIdentity: try ArtifactFileIdentity.capture(at: target))
        let model = fixture.model()
        let controller = MenuBarController(defaults: fixture.defaults, autosaveName: fixture.suite)
        defer { controller.removeStatusItem() }
        controller.install(model: model, openMainWindow: { XCTFail("Cleanup must stay in the panel") })
        model.requestCleanup([artifact], navigateToCleanup: false)
        controller.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        XCTAssertNil(model.review)
        XCTAssertFalse(model.isReviewingDeletion)
        model.requestCleanup([artifact])
        controller.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        XCTAssertEqual(model.review?.artifacts, [artifact])
        XCTAssertTrue(model.isReviewingDeletion)
    }

    func testMenuBarIconHasStatusItemSizeAndTemplateRendering() {
        let image = MenuBarIcon.image
        XCTAssertEqual(image.size.width, 22)
        XCTAssertEqual(image.size.height, 22)
        XCTAssertTrue(image.isTemplate)
        XCTAssertNotNil(image.tiffRepresentation)
        let bitmaps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        XCTAssertEqual(Set(bitmaps.map(\.pixelsWide)), [22, 44])
        for bitmap in bitmaps {
            var visible = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    if (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 { visible += 1 }
                }
            }
            XCTAssertGreaterThan(visible, 20, "The menu glyph must contain visible pixels.")
            XCTAssertLessThan(visible, bitmap.pixelsWide * bitmap.pixelsHigh, "The template needs a transparent background.")
        }
    }

    func waitForScan(_ model: AppModel) async throws {
        let deadline = Date().addingTimeInterval(60)
        while model.isScanning && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isScanning)
    }
}

@MainActor
final class ModelFixture {
    let url: URL
    let suite = "DiskSiftModelTests-\(UUID().uuidString)"
    let defaults: UserDefaults
    let store: SnapshotStore

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("DiskSiftModelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: suite)!
        defaults.set([], forKey: "scanRootPaths")
        store = SnapshotStore(fileURL: url.appendingPathComponent("snapshot.json"))
    }

    func model(locator: ProjectLocator = ProjectLocator(indexedPaths: { _ in [] }),
               indexDirectory: URL? = nil,
               fileOperations: FileOperations = FileOperations(),
               worktreeInspector: WorktreeInspector = WorktreeInspector(),
               tempLeftovers: TempLeftovers? = nil,
               volume: VolumeSnapshot? = nil,
               openApps: Set<String> = [],
               startsAutomatically: Bool = false) -> AppModel {
        var scanner = ArtifactScanner(locator: locator)
        if let indexDirectory { scanner.indexDirectory = indexDirectory }
        return AppModel(scanner: scanner,
                 volumeMonitor: VolumeMonitor(fixed: volume),
                 snapshotStore: store, cleanup: InteractiveCleanup(coordinationDirectory: url.appendingPathComponent("coordination")),
                 fileOperations: fileOperations,
                 worktreeInspector: worktreeInspector,
                 tempLeftovers: tempLeftovers,
                 openApps: { openApps },
                 homeDirectory: url, defaults: defaults, startsAutomatically: startsAutomatically)
    }

    func remove() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: url)
    }

    /// A temp folder of the fixture's own. No test reads the temp folder of the user.
    var tempFolder: URL { url.appendingPathComponent("T") }

    /// A model file and a compiled model folder in `tempFolder`, with the names that ONNX
    /// Runtime gives them for the program with this process ID. Returns the two paths.
    @discardableResult
    func onnxLeftovers(ofProcess processID: Int32, bytes: Int = 8192) throws -> [String] {
        let stem = "onnxruntime-\(UUID().uuidString)-\(processID)-1A2B3C4D.model"
        let file = tempFolder.appendingPathComponent(stem + ".mlmodel")
        let folder = tempFolder.appendingPathComponent(stem + ".mlmodelc")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 3, count: bytes).write(to: file)
        try Data(repeating: 4, count: bytes).write(to: folder.appendingPathComponent("model.bin"))
        return [file.path, folder.path]
    }
}

/// The process IDs that a test says are running.
final class RunningPrograms: @unchecked Sendable {
    private let lock = NSLock()
    private var ids = Set<Int32>()

    init(_ ids: Set<Int32> = []) { self.ids = ids }

    func set(_ ids: Set<Int32>) { lock.withLock { self.ids = ids } }
    func contains(_ id: Int32) -> Bool { lock.withLock { ids.contains(id) } }
}

/// Makes the next question "does this program run?" wait until the test lets it go on.
///
/// A read of the temp folder asks the question after it has listed the folder. A delete asks
/// it before it deletes its first leftover. So a test can hold either one at a known place.
final class HeldQuestion: @unchecked Sendable {
    private let lock = NSLock()
    private var holdsNext = false
    private var held = false
    private let released = DispatchSemaphore(value: 0)

    func holdNext() { lock.withLock { holdsNext = true } }

    /// Called on the thread that asks.
    func ask() {
        let holds = lock.withLock { () -> Bool in
            defer { holdsNext = false }
            held = holdsNext
            return holdsNext
        }
        if holds { released.wait() }
    }

    var isHeld: Bool { lock.withLock { held } }

    func waitUntilHeld() async throws {
        let deadline = Date().addingTimeInterval(30)
        while !isHeld && Date() < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(isHeld, "Nothing asked whether a program runs")
    }

    func release() {
        lock.withLock { held = false }
        released.signal()
    }
}

extension AppModelTests {
    func testNativeStatusItemCanBeCreatedHiddenAndRestored() throws {
        let suite = "HemdiffStatusTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let controller = MenuBarController(defaults: defaults, autosaveName: suite)
        defer {
            controller.removeStatusItem()
            defaults.removePersistentDomain(forName: suite)
        }
        controller.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let initial = try XCTUnwrap(controller.statusItem)
        XCTAssertTrue(initial.isVisible)
        XCTAssertNotNil(initial.button?.window)
        XCTAssertGreaterThan(initial.button?.bounds.width ?? 0, 0)
        XCTAssertEqual(initial.button?.image?.size.width, 22)
        initial.isVisible = false
        controller.updateVisibility()
        XCTAssertTrue(initial.isVisible)
        defaults.set(false, forKey: "showsMenuBarExtra")
        controller.updateVisibility()
        XCTAssertNil(controller.statusItem)
        defaults.set(true, forKey: "showsMenuBarExtra")
        controller.updateVisibility()
        XCTAssertTrue(try XCTUnwrap(controller.statusItem).isVisible)
        XCTAssertFalse(controller.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }
}

extension AppModelTests {
    func testSetupSavesReviewedRootsAndStartsFirstScan() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let root = fixture.url.appendingPathComponent("Work")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = fixture.model()
        model.isShowingSetup = true
        model.completeSetup(scanRoots: [root, root.appendingPathComponent("child")])
        XCTAssertEqual(model.scanRoots.map(\.path), [root.path])
        XCTAssertEqual(fixture.defaults.stringArray(forKey: "scanRootPaths"), [root.path])
        XCTAssertTrue(fixture.defaults.bool(forKey: "setupCompleted"))
        XCTAssertFalse(model.isShowingSetup)
        XCTAssertTrue(model.isScanning)
        try await waitForScan(model)
        XCTAssertNotEqual(model.snapshot.finishedAt, .distantPast)
    }

    func testSetupLaterDoesNotImmediatelyStartScanOrChangeRoots() throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let model = fixture.model()
        let roots = model.scanRoots
        model.isShowingSetup = true
        model.finishSetup(startScan: false)
        XCTAssertFalse(model.isScanning)
        XCTAssertEqual(model.scanRoots, roots)
        XCTAssertFalse(model.isShowingSetup)
    }
}

extension AppModelTests {
    func testKnownExternalRemovalUpdatesPersistedIndexWithoutScanning() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let index = try ContentIndex(path: fixture.url.appendingPathComponent("files.sqlite").path, create: true)
        let missing = fixture.url.appendingPathComponent("already-deleted.log").path
        try index.append(ContentItem(path: missing, kind: .logs, allocatedBytes: 50, modifiedAt: nil, isPackage: false))
        try index.finish()
        var snapshot = DiskSnapshot.empty
        snapshot.content = try index.inventory()
        snapshot.content.errorsSkipped = 7
        try fixture.store.save(snapshot)
        let model = fixture.model()
        await model.reconcileKnownRemovals(visiblePaths: [missing])
        XCTAssertEqual(model.snapshot.content.count, 0)
        XCTAssertEqual(model.snapshot.content.errorsSkipped, 7)
        XCTAssertEqual(try index.inventory().count, 0)
        XCTAssertEqual(try fixture.store.load()?.content.count, 0)
        XCTAssertFalse(model.isScanning)
        XCTAssertTrue(model.removedContentPaths.contains(missing))
    }

    func testFileMaintenanceRepairsStaleSummaryOnceEvenWithCurrentIndex() async throws {
        let fixture = try ModelFixture()
        defer { fixture.remove() }
        let index = try ContentIndex(path: fixture.url.appendingPathComponent("files.sqlite").path, create: true)
        try index.append(ContentItem(path: "/fixture/lib.so", kind: .binaries, allocatedBytes: 50, modifiedAt: nil, isPackage: false))
        try index.finish()
        var snapshot = DiskSnapshot.empty
        snapshot.content.indexPath = index.path
        snapshot.content.errorsSkipped = 4
        try fixture.store.save(snapshot)
        let model = fixture.model()
        await model.upgradeClassification()
        XCTAssertEqual(model.snapshot.content.count, 1)
        XCTAssertEqual(model.snapshot.content.summaries.first?.kind, .binaries)
        XCTAssertEqual(model.snapshot.content.errorsSkipped, 4)
        XCTAssertEqual(try fixture.store.load()?.content.count, 1)
        let revision = model.contentRevision
        await model.upgradeClassification()
        XCTAssertEqual(model.contentRevision, revision, "Reopening Files must reuse the maintained index")
    }
}
