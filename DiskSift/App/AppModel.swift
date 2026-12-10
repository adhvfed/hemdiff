import AppKit
import Combine
import Darwin
import Foundation

@MainActor
final class AppModel: ObservableObject {
    // MARK: Scan results

    @Published private(set) var snapshot: DiskSnapshot
    @Published private(set) var volume: VolumeSnapshot?
    @Published private(set) var isScanning = false
    @Published private(set) var scanProgress: ScanProgress?
    @Published private(set) var scanRoots: [URL]

    // MARK: Navigation and messages

    @Published var destination: AppDestination? = .cleanup
    @Published var errorMessage: String?
    @Published var noticeMessage: String?

    // MARK: Cleanup

    @Published var selectedArtifactIDs = Set<Artifact.ID>()
    @Published var selectedWorktreeIDs = Set<Worktree.ID>()
    /// The checked folders while the user is asked to confirm. Nothing is deleted yet.
    @Published private(set) var review: CleanupReview?
    /// True when the confirmation is shown in the menu bar panel instead of the main window.
    @Published private(set) var isMenuBarCleanupReview = false
    /// The cleanup in progress, or the result of the last one until it is dismissed.
    @Published private(set) var run: CleanupRun?
    @Published private(set) var reclaimingArtifactIDs = Set<Artifact.ID>()
    @Published private(set) var isPreparingCleanup = false
    @Published var isReviewingDeletion = false

    // MARK: Worktrees

    @Published private(set) var worktrees: [Worktree] = []
    @Published private(set) var isInspectingWorktrees = false

    // MARK: Files and Trash

    @Published private(set) var trashSnapshot = TrashSnapshot()
    @Published private(set) var isLoadingTrash = false
    @Published private(set) var isManagingFiles = false
    @Published private(set) var contentRevision = 0
    @Published private(set) var removedContentPaths = Set<String>()
    @Published private(set) var isUpdatingInventory = false

    // MARK: Setup

    @Published var isShowingSetup = false
    @Published var setupPage = 0 {
        didSet { defaults.set(setupPage, forKey: "setupPage") }
    }

    /// Background work of any kind. Use it for a spinner, never to refuse an action.
    var isBusy: Bool {
        isUpdatingInventory || isPreparingCleanup || isScanning || isManagingFiles || isLoadingTrash
            || isDeleting
    }

    /// Something is being deleted or moved right now, so a second delete has to wait.
    /// A scan does not count: a cleanup stops a running scan and starts it again afterwards.
    var isCleanupBlocked: Bool { isPreparingCleanup || isManagingFiles || isDeleting }

    var isDeleting: Bool { run?.phase == .deleting || !reclaimingArtifactIDs.isEmpty }

    private let fileOperations: FileOperations
    private let scanner: ArtifactScanner
    private let volumeMonitor: VolumeMonitor
    private let snapshotStore: SnapshotStore
    private let cleanup: InteractiveCleanup
    private let worktreeInspector: WorktreeInspector
    private let openApps: @MainActor () -> Set<String>
    private var isStopRequested = false
    private let homeDirectory: URL
    private let defaults: UserDefaults

    private var inventoryWaiters: [CheckedContinuation<Void, Never>] = []
    private var cleanupPreparationCount = 0
    private var scanTask: Task<Void, Never>?
    private var volumeTask: Task<Void, Never>?
    private var backgroundScanTask: Task<Void, Never>?
    private var gitAnswerTask: Task<Void, Never>?
    /// For build folders in a repository: the saved answer from Git that no file in the
    /// folder is tracked. Free Space Now deletes such a folder without starting Git.
    private var untrackedProofs: [Artifact.ID: GitIndexStamp] = [:]
    private var isAskingGit = false
    /// For the folder Free Now starts with: a recent read of every entry in it, which says
    /// when the folder was last written to. The click then reads only the top of the folder.
    private var writeChecks: [Artifact.ID: WriteCheck] = [:]
    private var cleanupWorker: Task<ReclaimResult, Never>?
    private var scanGeneration = UUID()
    private var maintainedContentIndex: String?
    /// A cleanup stopped a running scan. A new scan starts when the cleanup is done.
    private var owesScan = false
    private var worktreesInspectedAt = Date.distantPast

    /// The age at which the window says the results are old.
    static let freshnessInterval: TimeInterval = 6 * 60 * 60
    /// The age at which opening the window starts a scan on its own.
    static let automaticScanInterval: TimeInterval = 15 * 60
    /// The age at which Hemdiff scans on its own while it only sits in the menu bar.
    /// With a list that is never older, Free Space Now knows what to delete when it is needed.
    static let backgroundScanInterval: TimeInterval = 6 * 60 * 60
    private static let rootsDefaultsKey = "scanRootPaths"
    private static let automaticScanKey = "scansAutomatically"
    private static let minimumAgeKey = "freeNowMinimumAge"

    init(
        scanner: ArtifactScanner = ArtifactScanner(),
        volumeMonitor: VolumeMonitor = VolumeMonitor(),
        snapshotStore: SnapshotStore = SnapshotStore(),
        reclaimer: ArtifactReclaimer = ArtifactReclaimer(),
        cleanup: InteractiveCleanup? = nil,
        fileOperations: FileOperations = FileOperations(),
        worktreeInspector: WorktreeInspector = WorktreeInspector(),
        openApps: @escaping @MainActor () -> Set<String> = AppModel.openAppIdentifiers,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        defaults: UserDefaults = .standard,
        startsAutomatically: Bool = true
    ) {
        self.scanner = scanner
        self.volumeMonitor = volumeMonitor
        self.snapshotStore = snapshotStore
        self.cleanup = cleanup ?? InteractiveCleanup(validator: reclaimer)
        self.fileOperations = fileOperations
        self.worktreeInspector = worktreeInspector
        self.openApps = openApps
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.defaults = defaults
        snapshot = (try? snapshotStore.load()) ?? .empty

        let savedPaths = defaults.stringArray(forKey: Self.rootsDefaultsKey)
        if let savedPaths {
            scanRoots = savedPaths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        } else {
            let projects = homeDirectory
                .appendingPathComponent("Projects", isDirectory: true)
            var isDirectory: ObjCBool = false
            scanRoots = FileManager.default.fileExists(
                atPath: projects.path,
                isDirectory: &isDirectory
            ) && isDirectory.boolValue ? [projects] : []
        }

        setupPage = min(2, max(0, defaults.integer(forKey: "setupPage")))
        isShowingSetup = startsAutomatically && (!defaults.bool(forKey: "setupCompleted") || defaults.bool(forKey: "setupInProgress"))
        guard startsAutomatically else { return }
        refreshVolume()
        volumeTask = Task { [weak self] in
            while !Task.isCancelled {
                // A disk that is filling up can run out within seconds, so it is read more often.
                let seconds: Int = switch self?.pressure ?? .fine {
                case .fine: 20
                case .low: 5
                case .critical: 2
                }
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { break }
                self?.refreshVolume()
            }
        }

        backgroundScanTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30 * 60))
                guard !Task.isCancelled else { break }
                // A scan reads the whole home folder. On battery saving it can wait.
                guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { continue }
                self?.scanIfOutdated(olderThan: Self.backgroundScanInterval)
            }
        }

        gitAnswerTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.askGitAboutUnusedFolders()
                await self?.checkFirstFolderForWrites()
                // A commit or `git add` makes the saved answer of that repository unusable.
                // A round in which every answer still holds only reads file dates.
                try? await Task.sleep(for: .seconds(10))
            }
        }

        let referencedIndex = snapshot.content.indexPath
        Task.detached(priority: .utility) {
            AppPaths.removeOrphanedIndexes(keeping: referencedIndex)
        }

        Task { [weak self] in
            guard let self else { return }
            // A saved result is shown as it is. The window decides when it is old enough
            // to scan again, and Trash and Files do their own work when they open.
            if self.snapshot.finishedAt == .distantPast {
                self.startScan()
            }
        }
    }

    deinit {
        scanTask?.cancel()
        volumeTask?.cancel()
        backgroundScanTask?.cancel()
        gitAnswerTask?.cancel()
    }

    // MARK: - Setup

    func showSetup() {
        defaults.set(true, forKey: "setupInProgress")
        setupPage = 0
        isShowingSetup = true
    }

    func completeSetup(scanRoots: [URL]) {
        self.scanRoots = ArtifactScanner.normalizedRoots(scanRoots)
        persistRoots()
        finishSetup()
    }

    func finishSetup(startScan: Bool = true) {
        defaults.set(true, forKey: "setupCompleted")
        defaults.set(false, forKey: "setupInProgress")
        isShowingSetup = false
        setupPage = 0
        if startScan && isSnapshotStale { self.startScan() }
    }

    // MARK: - Scan

    var isSnapshotStale: Bool {
        !coversCurrentRoots || !snapshot.isFresh(maxAge: Self.freshnessInterval)
    }

    private var coversCurrentRoots: Bool {
        let expectedRoots = [homeDirectory.path]
            + ArtifactScanner.normalizedRoots(scanRoots).map(\.path)
        return Set(snapshot.roots) == Set(expectedRoots)
    }

    var scansAutomatically: Bool {
        get { defaults.object(forKey: Self.automaticScanKey) == nil || defaults.bool(forKey: Self.automaticScanKey) }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Self.automaticScanKey)
        }
    }

    /// Called when the window opens or the app comes to the front, and every half hour with
    /// a larger `maxAge`. The saved list stays on screen and usable while the new scan runs,
    /// so nobody waits for it.
    func scanIfOutdated(now: Date = Date(), olderThan maxAge: TimeInterval = AppModel.automaticScanInterval) {
        guard scansAutomatically, !isShowingSetup else { return }
        // With the disk almost full, the window is opened to delete. A scan would compete
        // with the delete for the disk, and the saved list is enough to start from.
        if pressure == .critical, !immediateCleanup.isEmpty { return }
        guard !coversCurrentRoots || !snapshot.isFresh(at: now, maxAge: maxAge) else {
            // The saved list has no worktrees in it. They are checked again on their own.
            if now.timeIntervalSince(worktreesInspectedAt) > Self.automaticScanInterval {
                Task { await refreshWorktrees() }
            }
            return
        }
        startScan()
    }

    func refreshVolume() {
        do {
            volume = try volumeMonitor.measure()
        } catch {
            errorMessage = "Disk capacity could not be refreshed: \(error.localizedDescription)"
        }
    }

    func startScan() {
        guard !isScanning, !isCleanupBlocked, !isReviewingDeletion, !isShowingSetup else { return }
        scanGeneration = UUID()
        isScanning = true
        owesScan = false
        scanProgress = ScanProgress(
            currentPath: "Finding projects…",
            entriesVisited: 0,
            artifactsFound: 0,
            bytesMeasured: 0
        )
        errorMessage = nil

        let configuration = ScanConfiguration(
            automaticDiscoveryRoot: homeDirectory,
            explicitRoots: scanRoots
        )
        let scanner = scanner
        let store = snapshotStore
        let progressRelay = ScanProgressRelay(model: self, generation: scanGeneration)
        scanTask = Task { [weak self] in
            defer {
                self?.isScanning = false
                self?.scanProgress = nil
            }
            do {
                let completed = try await scanner.scan(
                    configuration: configuration,
                    progress: { progress in
                        progressRelay.send(progress)
                    },
                    onArtifactsUpdated: { artifacts, categories in
                        progressRelay.sendArtifacts(artifacts, categories: categories)
                    }
                )
                guard let self, !Task.isCancelled else { return }
                let previousIndex = self.snapshot.content.indexPath
                self.snapshot = completed
                self.contentRevision += 1
                self.selectedArtifactIDs.formIntersection(Set(completed.artifacts.map(\.id)))
                self.refreshVolume()
                do {
                    try store.save(completed)
                    if let previousIndex, previousIndex != completed.content.indexPath {
                        Self.removeManagedIndex(previousIndex)
                    }
                } catch {
                    // With a full disk the result cannot be saved. It is still on screen,
                    // and cleaning up from it is what makes the next save possible.
                    self.noticeMessage = "The scan finished, but its result could not be saved to disk."
                }
                Task { await self.refreshWorktrees() }
            } catch is CancellationError {
                // Keep the previous result.
            } catch {
                self?.errorMessage = "Scan stopped: \(error.localizedDescription)"
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
        // The scan slot stays taken until discovery and its subprocess have exited.
        scanProgress = nil
    }

    // MARK: - Selection

    /// The checked folders, without the ones inside a checked worktree.
    /// Removing the worktree deletes those, so they must not be counted twice.
    var selectedArtifacts: [Artifact] {
        let removedRoots = selectedWorktrees.map(\.path)
        return snapshot.artifacts.filter { artifact in
            selectedArtifactIDs.contains(artifact.id)
                && !removedRoots.contains { PathSafety.contains(path: artifact.path, in: $0) }
        }
    }

    var pressure: DiskPressure { volume.map(DiskPressure.init) ?? .fine }

    /// How much each category of the Clean Up list can free.
    /// Build output inside a removable worktree counts as build output, not as worktree.
    func freeableBytes(_ category: CleanupCategory) -> Int64 {
        switch category {
        case .buildOutput, .caches:
            return snapshot.artifacts.lazy
                .filter { $0.kind.category == category }
                .reduce(0) { $0 + $1.allocatedBytes }
        case .worktrees:
            let removable = worktrees.filter(\.isRemovable)
            let inside = snapshot.artifacts.lazy
                .filter { artifact in removable.contains { PathSafety.contains(path: artifact.path, in: $0.path) } }
                .reduce(Int64(0)) { $0 + $1.allocatedBytes }
            return max(0, removable.reduce(0) { $0 + $1.allocatedBytes } - inside)
        }
    }

    var freeableBytes: Int64 {
        CleanupCategory.allCases.reduce(0) { $0 + freeableBytes($1) }
    }

    var selectedWorktrees: [Worktree] {
        worktrees.filter { selectedWorktreeIDs.contains($0.id) && $0.isRemovable }
    }

    var selectedBytes: Int64 {
        selectedArtifacts.reduce(0) { $0 + $1.allocatedBytes }
            + selectedWorktrees.reduce(0) { $0 + $1.allocatedBytes }
    }

    var selectedCount: Int { selectedArtifacts.count + selectedWorktrees.count }

    func toggleSelection(_ artifact: Artifact) {
        if selectedArtifactIDs.contains(artifact.id) {
            selectedArtifactIDs.remove(artifact.id)
        } else {
            selectedArtifactIDs.insert(artifact.id)
        }
    }

    func toggleSelection(_ worktree: Worktree) {
        guard worktree.isRemovable else { return }
        if selectedWorktreeIDs.contains(worktree.id) {
            selectedWorktreeIDs.remove(worktree.id)
        } else {
            selectedWorktreeIDs.insert(worktree.id)
        }
    }

    func select(_ artifacts: [Artifact]) {
        selectedArtifactIDs.formUnion(artifacts.map(\.id))
    }

    func select(_ worktrees: [Worktree]) {
        selectedWorktreeIDs.formUnion(worktrees.filter(\.isRemovable).map(\.id))
    }

    func deselect(_ artifacts: [Artifact]) {
        selectedArtifactIDs.subtract(artifacts.map(\.id))
    }

    func deselect(_ worktrees: [Worktree]) {
        selectedWorktreeIDs.subtract(worktrees.map(\.id))
    }

    func deselectAll() {
        selectedArtifactIDs.removeAll()
        selectedWorktreeIDs.removeAll()
    }

    // MARK: - Cleanup review

    func requestQuickCleanup(navigateToCleanup: Bool = true) {
        guard !isCleanupBlocked, !isReviewingDeletion, !isShowingSetup else { return }
        requestCleanup(snapshot.artifacts.sorted { $0.allocatedBytes > $1.allocatedBytes },
                       worktrees: worktrees.filter(\.isRemovable),
                       navigateToCleanup: navigateToCleanup)
    }

    func requestCleanup(_ artifacts: [Artifact], worktrees: [Worktree] = [], navigateToCleanup: Bool = true) {
        guard !isCleanupBlocked, !isReviewingDeletion, !isShowingSetup else {
            errorMessage = "Wait for the current cleanup to finish."
            return
        }
        let removable = worktrees.filter(\.isRemovable)
        // Removing a worktree deletes the build output inside it.
        let review = CleanupReview(
            artifacts: artifacts.filter { artifact in
                !removable.contains { PathSafety.contains(path: artifact.path, in: $0.path) }
            },
            worktrees: removable
        )
        guard !review.isEmpty else { return }
        if run?.phase == .finished { run = nil }
        isReviewingDeletion = true
        isMenuBarCleanupReview = !navigateToCleanup
        if navigateToCleanup { destination = .cleanup }
        self.review = review
    }

    /// Opens the confirmation for everything that is checked.
    func requestCleanupOfSelection() {
        requestCleanup(selectedArtifacts.sorted { $0.allocatedBytes > $1.allocatedBytes },
                       worktrees: selectedWorktrees.sorted { $0.allocatedBytes > $1.allocatedBytes })
    }

    func cancelCleanupReview() {
        review = nil
        isReviewingDeletion = false
        isMenuBarCleanupReview = false
    }

    // MARK: - Free Space Now

    /// The seconds since the last write from which Free Now deletes a folder, and from
    /// which the Clean Up list shows it. 0 stands for any age.
    var minimumAge: TimeInterval {
        get { defaults.object(forKey: Self.minimumAgeKey) as? Double ?? ImmediateCleanup.defaultAge }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Self.minimumAgeKey)
            // A checked folder that the list no longer shows must not be deleted by Free Space.
            let shown = Set(snapshot.artifacts.filter { ImmediateCleanup.isOldEnough($0, for: newValue) }.map(\.id))
            selectedArtifactIDs.formIntersection(shown)
        }
    }

    /// What the Free Now button deletes at this moment.
    var immediateCleanup: ImmediateCleanup {
        ImmediateCleanup(artifacts: snapshot.artifacts, minimumAge: minimumAge, appsRunning: openApps())
    }

    /// What Free Now would delete at each age the window offers.
    var ageAmounts: [AgeAmount] {
        ImmediateCleanup.amounts(artifacts: snapshot.artifacts, appsRunning: openApps())
    }

    /// Deletes what `immediateCleanup` lists, starting at once and without a review.
    /// Returns when the cleanup is done. `clickedAt` is the `ClickTime` of the click.
    func freeSpaceNow(clickedAt: TimeInterval? = nil) async {
        guard !isCleanupBlocked, !isShowingSetup else { return }
        let plan = immediateCleanup
        guard !plan.isEmpty else { return }
        let service = cleanup
        let proofs = untrackedProofs
        let checks = writeChecks
        let minimumAge: TimeInterval? = plan.minimumAge > 0 ? plan.minimumAge : nil
        let now = Date()
        let queue = plan.queue { folder in
            guard service.startsWithoutGit(folder, untracked: proofs) else { return false }
            guard minimumAge != nil else { return true }
            return checks[folder.id].map { now.timeIntervalSince($0.checkedAt) <= RecentWrites.checkLifetime } ?? false
        }
        await runCleanup(
            of: queue, shownAsWorking: queue, worktrees: [],
            expectedCount: queue.count, expectedBytes: plan.expectedBytes, clickedAt: clickedAt
        ) { progress in
            service.deleteNow(
                queue, untracked: proofs, minimumAge: minimumAge, writeChecks: checks,
                progress: progress, cancelled: { Task.isCancelled })
        }
    }

    /// Reads every entry of the folder Free Now would start with, to learn when it was last
    /// written to. The click then starts without that read. It runs only while the disk is
    /// short of room, because that is when the button is pressed in a hurry.
    func checkFirstFolderForWrites() async {
        let plan = immediateCleanup
        guard plan.minimumAge > 0, pressure != .fine, !isCleanupBlocked,
              !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            writeChecks = [:]
            return
        }
        let service = cleanup
        let proofs = untrackedProofs
        guard let first = plan.queue(startingWith: { service.startsWithoutGit($0, untracked: proofs) }).first else {
            writeChecks = [:]
            return
        }
        let check = await Task.detached(priority: .utility) { try? RecentWrites.check(first.url) }.value
        writeChecks = check.map { [first.id: $0] } ?? [:]
    }

    /// Asks Git ahead of time about the folders Free Space Now would delete, so the click
    /// itself starts no Git process. Folders whose saved answer still holds are skipped.
    func askGitAboutUnusedFolders() async {
        guard !isAskingGit, !isCleanupBlocked else { return }
        isAskingGit = true
        defer { isAskingGit = false }
        let service = cleanup
        let known = untrackedProofs
        let folders = immediateCleanup.folders
        let fresh = await Task.detached(priority: .utility) {
            service.untrackedProofs(for: folders.filter { !service.startsWithoutGit($0, untracked: known) })
        }.value
        let listed = Set(folders.map(\.id))
        untrackedProofs = known.filter { listed.contains($0.key) }.merging(fresh) { _, new in new }
    }

    nonisolated static func openAppIdentifiers() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    func prepareCleanup(_ artifacts: [Artifact], allowingActiveOutput: Bool = false) async throws -> InteractiveCleanupPlan {
        guard !isManagingFiles, !isDeleting else {
            throw AgentServiceError.refused("Wait for the current cleanup to finish.")
        }
        // The confirmation can restart its check before the cancelled one has exited.
        // Both only read, so the new one must not be refused because of the old one.
        cleanupPreparationCount += 1
        isPreparingCleanup = true
        defer {
            cleanupPreparationCount -= 1
            isPreparingCleanup = cleanupPreparationCount > 0
        }
        let service = cleanup
        let worker = Task.detached(priority: .userInitiated) {
            try service.prepare(artifacts, allowingActiveOutput: allowingActiveOutput, cancelled: { Task.isCancelled })
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }

    // MARK: - Cleanup run

    func reclaimReviewed(_ plan: InteractiveCleanupPlan) async {
        await delete(plan, worktrees: [])
    }

    /// Deletes the confirmed folders and removes the confirmed worktrees.
    func delete(
        _ plan: InteractiveCleanupPlan?, worktrees confirmedWorktrees: [Worktree], clickedAt: TimeInterval? = nil
    ) async {
        let artifacts = plan?.artifacts ?? []
        let service = cleanup
        var deleteFolders: (@Sendable (CleanupProgress) -> ReclaimResult)?
        if let plan {
            deleteFolders = { progress in
                service.execute(plan, progress: progress, cancelled: { Task.isCancelled })
            }
        }
        await runCleanup(
            of: artifacts, shownAsWorking: artifacts, worktrees: confirmedWorktrees,
            expectedCount: artifacts.count + confirmedWorktrees.count,
            expectedBytes: artifacts.reduce(0) { $0 + $1.allocatedBytes }
                + confirmedWorktrees.reduce(0) { $0 + $1.allocatedBytes },
            clickedAt: clickedAt,
            deleteFolders: deleteFolders)
    }

    /// One cleanup from start to result: `deleteFolders` deletes build folders off the main
    /// thread, then the worktrees are removed. `run` is published while this works, so the
    /// window shows the space freed so far.
    ///
    /// The delete starts at once. A running scan is told to stop and is not waited for,
    /// because its result is thrown away anyway.
    private func runCleanup(
        of artifacts: [Artifact],
        shownAsWorking working: [Artifact],
        worktrees confirmedWorktrees: [Worktree],
        expectedCount: Int,
        expectedBytes: Int64,
        clickedAt: TimeInterval?,
        deleteFolders: (@Sendable (CleanupProgress) -> ReclaimResult)?
    ) async {
        guard !isCleanupBlocked else {
            errorMessage = "Wait for the current cleanup to finish."
            return
        }
        guard deleteFolders != nil || !confirmedWorktrees.isEmpty else { return }
        let workingIDs = Set(working.map(\.id))
        reclaimingArtifactIDs.formUnion(workingIDs)
        cancelCleanupReview()
        errorMessage = nil
        noticeMessage = nil
        refreshVolume()
        var current = CleanupRun(itemCount: expectedCount, expectedBytes: expectedBytes)
        current.freeBytesBefore = volume?.availableBytes
        run = current
        isStopRequested = false
        if isScanning {
            owesScan = true
            cancelScan()
        }

        var removedPaths: [String] = []
        if let deleteFolders {
            let result = await execute(
                deleteFolders, clickedAt: clickedAt ?? ProcessInfo.processInfo.systemUptime, updating: &current)
            let removed = artifacts.filter { result.reclaimedIDs.contains($0.id) }
            removedPaths += removed.map(\.path)
            current.removedCount = removed.count
            current.removedBytes = result.reclaimedBytes
            current.keptRepositories = result.keptRepositories
            current.keptSpecialFiles = result.keptSpecialFiles
            current.failures = artifacts.compactMap { artifact in
                result.failures[artifact.id].map {
                    CleanupFailure(id: artifact.id, path: artifact.path, message: Self.plainReason($0, path: artifact.path))
                }
            }
            current.leftInUse = result.leftInUse.count
            // The list learns the new date, so the folder moves to where the age scale puts it.
            snapshot.artifacts = snapshot.artifacts.map { artifact in
                guard let written = result.leftInUse[artifact.id] else { return artifact }
                return Artifact(
                    kind: artifact.kind, path: artifact.path, projectPath: artifact.projectPath,
                    repositoryRootPath: artifact.repositoryRootPath,
                    repositoryCommonPath: artifact.repositoryCommonPath,
                    allocatedBytes: artifact.allocatedBytes, createdAt: artifact.createdAt,
                    modifiedAt: written, worktreeName: artifact.worktreeName,
                    fileIdentity: artifact.fileIdentity)
            }
            current.wasStopped = cleanupWorker?.isCancelled ?? false
            cleanupWorker = nil
            removeFromSnapshot(result.reclaimedIDs)
            reclaimingArtifactIDs.subtract(workingIDs)
            run = current
        }

        if !current.wasStopped {
            for worktree in confirmedWorktrees {
                if isStopRequested {
                    current.wasStopped = true
                    break
                }
                current.currentPath = worktree.path
                run = current
                switch await worktreeInspector.remove(worktree) {
                case .success(let bytes):
                    current.removedCount += 1
                    current.removedBytes += bytes
                    removedPaths.append(worktree.path)
                    worktrees.removeAll { $0.id == worktree.id }
                    selectedWorktreeIDs.remove(worktree.id)
                    removeFromSnapshot(Set(
                        snapshot.artifacts
                            .filter { PathSafety.contains(path: $0.path, in: worktree.path) }
                            .map(\.id)
                    ))
                case .failure(let error):
                    current.failures.append(
                        CleanupFailure(id: worktree.id, path: worktree.path, message: error.summary)
                    )
                }
                refreshVolume()
                run = current
            }
        }

        // The file index is written next. A scan or an index update must be over by then.
        await pauseInventoryWork()
        await reconcileRemovedPaths(removedPaths)
        refreshVolume()
        current.currentPath = nil
        current.freeBytesAfter = volume?.availableBytes
        current.phase = .finished
        run = current
        if owesScan { startScan() } else { scanIfOutdated() }
    }

    /// Runs the delete off the main thread and copies its progress into `run` twenty times a second.
    private func execute(
        _ deleteFolders: @escaping @Sendable (CleanupProgress) -> ReclaimResult,
        clickedAt: TimeInterval,
        updating current: inout CleanupRun
    ) async -> ReclaimResult {
        let progress = CleanupProgress()
        let worker = Task.detached(priority: .userInitiated) { deleteFolders(progress) }
        cleanupWorker = worker
        // Looks every millisecond until the first byte is gone, to time the start.
        let firstByte = Task.detached(priority: .userInitiated) { () -> TimeInterval? in
            while !Task.isCancelled {
                if progress.removedBytes > 0 { return ProcessInfo.processInfo.systemUptime - clickedAt }
                try? await Task.sleep(for: .milliseconds(1))
            }
            return nil
        }
        defer { firstByte.cancel() }
        var published = Set<Artifact.ID>()
        var tick = 0
        while !(await Self.finished(worker, within: .milliseconds(50))) {
            let state = progress.state
            current.removedBytes = state.removedBytes
            current.currentPath = state.currentPath
            current.removedCount = state.removedIDs.count
            let newlyRemoved = state.removedIDs.subtracting(published)
            if !newlyRemoved.isEmpty {
                published.formUnion(newlyRemoved)
                removeFromSnapshot(newlyRemoved)
            }
            tick += 1
            if tick % 10 == 0 { refreshVolume() }
            run = current
        }
        let result = await worker.value
        if progress.removedBytes > 0 { current.startDelay = await firstByte.value }
        return result
    }

    /// True when the task ended before the time ran out.
    private static func finished<T: Sendable>(_ task: Task<T, Never>, within duration: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { _ = await task.value; return true }
            group.addTask { try? await Task.sleep(for: duration); return false }
            let first = await group.next() ?? true
            group.cancelAll()
            return first
        }
    }

    /// Stops the cleanup at the next file, and before the next worktree. A worktree
    /// that Git is already removing is removed to the end. What is gone stays gone.
    func stopCleanup() {
        isStopRequested = true
        cleanupWorker?.cancel()
    }

    func dismissRun() {
        guard run?.phase == .finished else { return }
        run = nil
    }

    /// Opens the confirmation again for the folders the last cleanup could not delete.
    func retryFailures() {
        guard let finished = run, finished.phase == .finished else { return }
        let ids = Set(finished.failures.map(\.id))
        let artifacts = snapshot.artifacts.filter { ids.contains($0.id) }
        let failedWorktrees = worktrees.filter { ids.contains($0.id) }
        run = nil
        requestCleanup(artifacts, worktrees: failedWorktrees)
    }

    private func removeFromSnapshot(_ ids: Set<Artifact.ID>) {
        guard !ids.isEmpty else { return }
        snapshot = snapshot.removingArtifacts(withIDs: ids)
        selectedArtifactIDs.subtract(ids)
    }

    /// The remover's messages can start with the folder path, which the row already shows.
    private static func plainReason(_ message: String, path: String) -> String {
        var text = message
        if text.hasPrefix(path + ": ") { text.removeFirst(path.count + 2) }
        return text
    }

    /// Stops a running scan and waits for index writes, so a file move or an index write
    /// never runs beside them.
    private func pauseInventoryWork() async {
        if isScanning {
            owesScan = true
            cancelScan()
        }
        await scanTask?.value
        if isUpdatingInventory {
            await withCheckedContinuation { inventoryWaiters.append($0) }
        }
    }

    // MARK: - Worktrees

    /// Folders to look in for Git worktrees: the scan locations, every repository the scan
    /// found build output in, and the folders coding agents create their worktrees in.
    private var worktreeSeeds: [URL] {
        var seeds = scanRoots
        seeds += Set(snapshot.artifacts.compactMap(\.repositoryRootPath))
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        for folder in [".t3/worktrees", ".claude-worktrees", ".codex/worktrees", ".cursor/worktrees"] {
            seeds.append(homeDirectory.appendingPathComponent(folder, isDirectory: true))
        }
        return seeds
    }

    /// The folders an AI tool is given to clean when Hemdiff is first added to one: the scan
    /// locations, and the folders AI tools create their worktrees in.
    var agentFolders: [URL] {
        scanRoots + [".t3/worktrees", ".claude-worktrees", ".codex/worktrees", ".cursor/worktrees"]
            .map { homeDirectory.appendingPathComponent($0, isDirectory: true) }
    }

    func refreshWorktrees() async {
        guard !isInspectingWorktrees, !isDeleting else { return }
        isInspectingWorktrees = true
        worktreesInspectedAt = Date()
        defer { isInspectingWorktrees = false }
        let found = await worktreeInspector.worktrees(seeds: worktreeSeeds)
        guard !isDeleting else { return }
        worktrees = found.sorted { $0.allocatedBytes > $1.allocatedBytes }
        selectedWorktreeIDs.formIntersection(Set(worktrees.filter(\.isRemovable).map(\.id)))
    }

    // MARK: - Trash and files

    func refreshTrash() async {
        guard !isLoadingTrash, !isManagingFiles else { return }
        isLoadingTrash = true
        defer { isLoadingTrash = false }
        trashSnapshot = await fileOperations.measureTrash()
    }

    func trashFiles(_ items: [ContentItem]) async -> Set<String> {
        guard !items.isEmpty else { return [] }
        guard !isCleanupBlocked else {
            errorMessage = "Wait for the current cleanup to finish."
            return []
        }
        isManagingFiles = true
        errorMessage = nil
        noticeMessage = nil
        await pauseInventoryWork()
        let result = await fileOperations.moveToTrash(items, allowedRoots: scanRoots)
        if !result.succeeded.isEmpty {
            await reconcileRemovedPaths(result.succeeded.map(\.path))
            let count = result.succeeded.count
            noticeMessage = "Moved \(count) \(count == 1 ? "item" : "items") to Trash. Empty Trash to get the space back."
        }
        reportFileFailures(result)
        trashSnapshot = await fileOperations.measureTrash()
        refreshVolume()
        isManagingFiles = false
        if owesScan { startScan() }
        return Set(result.succeeded.map(\.path))
    }

    func deleteTrashItems(_ items: [ContentItem]) async -> Set<String> {
        guard !items.isEmpty else { return [] }
        guard !isCleanupBlocked else {
            errorMessage = "Wait for the current cleanup to finish."
            return []
        }
        isManagingFiles = true
        defer { isManagingFiles = false }
        errorMessage = nil
        noticeMessage = nil
        let result = await fileOperations.deleteFromTrash(items, roots: trashSnapshot.roots)
        if !result.succeeded.isEmpty {
            let count = result.succeeded.count
            noticeMessage = "Deleted \(count) \(count == 1 ? "item" : "items") from Trash."
        }
        reportFileFailures(result)
        let removed = Set(result.succeeded.map(\.path))
        trashSnapshot.items.removeAll { removed.contains($0.path) }
        trashSnapshot = await fileOperations.measureTrash()
        refreshVolume()
        return removed
    }

    /// Updates the saved results for paths that are gone, without scanning again.
    private func reconcileRemovedPaths(_ paths: [String]) async {
        guard !paths.isEmpty else { return }
        removedContentPaths.formUnion(paths)
        let previousContent = snapshot.content
        let coverageErrors = snapshot.content.errorsSkipped
        snapshot.content = snapshot.content.removing(paths: paths)
        contentRevision += 1
        if let path = snapshot.content.indexPath {
            do {
                let inventory = try await Task.detached(priority: .userInitiated) { () throws -> ContentInventory? in
                    let index = try ContentIndex(path: path)
                    guard try index.remove(paths: paths) else { return nil }
                    return try index.inventory()
                }.value
                snapshot.content = inventory ?? previousContent
                snapshot.content.errorsSkipped = coverageErrors
                contentRevision += 1
            } catch {
                // The removed paths stay recorded in the snapshot. They are applied to the
                // saved file list the next time Large Files opens.
            }
        }
        // A failed save costs nothing: the list on screen is right, and the next launch
        // drops the folders that no longer exist.
        try? snapshotStore.save(snapshot)
    }

    func upgradeClassification() async {
        guard !isBusy, let path = snapshot.content.indexPath else { return }
        let pendingRemovals = snapshot.content.removedPaths ?? []
        guard path != maintainedContentIndex || !pendingRemovals.isEmpty else { return }
        isUpdatingInventory = true
        defer { finishInventoryUpdate() }
        let coverageErrors = snapshot.content.errorsSkipped
        do {
            let inventory = try await Task.detached(priority: .userInitiated) {
                let index = try ContentIndex(path: path)
                if !pendingRemovals.isEmpty { try index.remove(paths: pendingRemovals) }
                _ = try index.reclassifyIfNeeded()
                return try index.inventory()
            }.value
            snapshot.content = inventory
            snapshot.content.errorsSkipped = coverageErrors
            contentRevision += 1
            try snapshotStore.save(snapshot)
            maintainedContentIndex = path
        } catch { errorMessage = "Couldn’t update saved file classifications." }
    }

    /// Notices folders that the CLI, an agent or Finder removed while the app was in the
    /// background, plus the files on the visible page. Only "no such file" counts as gone.
    /// A permission failure never removes an entry.
    func reconcileKnownRemovals(visiblePaths: [String] = []) async {
        guard !isBusy, !isReviewingDeletion else { return }
        isUpdatingInventory = true
        defer { finishInventoryUpdate() }
        let paths = Set(snapshot.artifacts.map(\.path) + visiblePaths)
        let missing = await Task.detached(priority: .userInitiated) {
            paths.filter { path in
                var info = stat()
                return lstat(path, &info) != 0 && errno == ENOENT
            }
        }.value
        guard !missing.isEmpty else { refreshVolume(); return }
        let ids = Set(snapshot.artifacts.filter { missing.contains($0.path) }.map(\.id))
        snapshot = snapshot.removingArtifacts(withIDs: ids)
        selectedArtifactIDs.subtract(ids)
        await reconcileRemovedPaths(Array(missing))
        refreshVolume()
    }

    private func finishInventoryUpdate() {
        isUpdatingInventory = false
        let waiters = inventoryWaiters
        inventoryWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func reportFileFailures(_ result: FileOperationResult) {
        guard !result.failures.isEmpty else { return }
        let count = result.failures.count
        errorMessage = "\(count) \(count == 1 ? "item" : "items") couldn’t be changed. "
            + result.failures.values.prefix(2).joined(separator: " ")
    }

    private static func removeManagedIndex(_ path: String) {
        let directory = AppPaths.indexes.standardizedFileURL
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard url.deletingLastPathComponent() == directory, url.pathExtension == "sqlite" else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Scan locations

    func addScanRoot(_ url: URL) {
        let updated = ArtifactScanner.normalizedRoots(scanRoots + [url])
        scanRoots = updated
        persistRoots()
    }

    func removeScanRoot(_ url: URL) {
        scanRoots.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        persistRoots()
    }

    private func persistRoots() {
        defaults.set(scanRoots.map(\.path), forKey: Self.rootsDefaultsKey)
    }

    // MARK: - Scan progress

    fileprivate func receiveScanProgress(_ progress: ScanProgress, generation: UUID) {
        guard generation == scanGeneration, isScanning, scanTask?.isCancelled != true else { return }
        scanProgress = progress
    }

    fileprivate func receivePartialArtifacts(
        _ artifacts: [Artifact],
        categories: [ScannedCategory],
        generation: UUID
    ) {
        guard generation == scanGeneration,
              isScanning,
              scanTask?.isCancelled != true,
              !isReviewingDeletion,
              !isDeleting,
              !artifacts.isEmpty else { return }
        if snapshot.artifacts.isEmpty {
            snapshot.artifacts = artifacts
            snapshot.categories = categories
        } else {
            var byID = Dictionary(uniqueKeysWithValues: snapshot.artifacts.map { ($0.id, $0) })
            for artifact in artifacts {
                byID[artifact.id] = artifact
            }
            snapshot.artifacts = byID.values.sorted { $0.allocatedBytes > $1.allocatedBytes }
            if !categories.isEmpty {
                var catByID = Dictionary(uniqueKeysWithValues: snapshot.categories.map { ($0.id, $0) })
                for category in categories {
                    catByID[category.id] = category
                }
                snapshot.categories = catByID.values.sorted { $0.allocatedBytes > $1.allocatedBytes }
            }
        }
    }
}

private final class ScanProgressRelay: @unchecked Sendable {
    weak var model: AppModel?
    let generation: UUID

    init(model: AppModel, generation: UUID) {
        self.model = model
        self.generation = generation
    }

    func send(_ progress: ScanProgress) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.model?.receiveScanProgress(progress, generation: self.generation)
        }
    }

    func sendArtifacts(_ artifacts: [Artifact], categories: [ScannedCategory]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.model?.receivePartialArtifacts(artifacts, categories: categories, generation: self.generation)
        }
    }
}
