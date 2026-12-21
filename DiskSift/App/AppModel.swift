import AppKit
import Combine
import Darwin
import Foundation

@MainActor
final class AppModel: ObservableObject {
    // MARK: Scan results

    @Published private(set) var snapshot: DiskSnapshot {
        didSet { freeableByCategory = nil }
    }
    /// The free space of the startup disk. It has an object of its own, so a new reading
    /// draws only the views that show the free space again.
    let disk = DiskSpace()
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
    @Published var isReviewingDeletion = false

    // MARK: Worktrees

    @Published private(set) var worktrees: [Worktree] = [] {
        didSet { freeableByCategory = nil }
    }
    @Published private(set) var isInspectingWorktrees = false

    // MARK: Leftovers

    /// What exited programs left in the temp folder, one entry for each kind.
    @Published private(set) var leftovers: [LeftoverGroup] = [] {
        didSet { freeableByCategory = nil }
    }
    @Published var selectedLeftoverKinds = Set<LeftoverKind>()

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
        isUpdatingInventory || isScanning || isManagingFiles || isLoadingTrash || isDeleting
    }

    /// Something is being deleted or moved right now, so a second delete has to wait.
    /// A scan does not count: a cleanup stops a running scan and starts it again afterwards.
    var isCleanupBlocked: Bool { isManagingFiles || isDeleting }

    var isDeleting: Bool { run?.phase == .deleting || !reclaimingArtifactIDs.isEmpty }

    private let fileOperations: FileOperations
    private let scanner: ArtifactScanner
    private let volumeMonitor: VolumeMonitor
    private let snapshotStore: SnapshotStore
    private let cleanup: InteractiveCleanup
    private let worktreeInspector: WorktreeInspector
    /// The temp folder of the user. Nil when Hemdiff does not look for leftovers.
    private let tempLeftovers: TempLeftovers?
    /// The files and folders that `leftovers` counts, from the same read of the temp folder.
    private var leftoverItems: [Leftover] = []
    private var isReadingLeftovers = false
    /// When the temp folder was last read, in seconds since the Mac started. Minus infinity
    /// when the list is known to be out of date.
    private var leftoversReadAt = -TimeInterval.infinity
    /// Counts the cleanups that deleted leftovers. A read of the temp folder that started
    /// before such a cleanup still holds what the cleanup deleted.
    private var leftoverDeletes = 0
    private let openApps: @MainActor () -> Set<String>
    /// The last answer of `openApps`, with the uptime at which it was read.
    private var recentOpenApps: (identifiers: Set<String>, readAt: TimeInterval)?
    /// The answer of `freeableBytes(_:)` for the current list. Every part of the window asks for it.
    private var freeableByCategory: [CleanupCategory: Int64]?
    private var isStopRequested = false
    /// Set by Stop. The delete reads it from its own threads.
    private var cleanupStop = CancelFlag()
    private let homeDirectory: URL
    private let defaults: UserDefaults

    private var inventoryWaiters: [CheckedContinuation<Void, Never>] = []
    private var scanTask: Task<Void, Never>?
    private var volumeTask: Task<Void, Never>?
    private var backgroundScanTask: Task<Void, Never>?
    private var gitAnswerTask: Task<Void, Never>?
    /// For build folders in a repository: the saved answer from Git that no file in the
    /// folder is tracked. Free Space Now deletes such a folder without starting Git.
    private var untrackedProofs: [Artifact.ID: GitIndexStamp] = [:]
    /// For each build folder Git was asked about: the index it was asked for, and when.
    private var gitQuestions: [Artifact.ID: GitQuestion] = [:]
    private var isAskingGit = false
    private var cleanupWorker: Task<ReclaimResult, Never>?
    private var scanGeneration = UUID()
    private var maintainedContentIndex: String?
    /// A cleanup stopped a running scan. A new scan starts when the cleanup is done,
    /// at the priority of the scan that was stopped.
    private var owedScan: TaskPriority?
    private var scanPriority = TaskPriority.userInitiated
    private var worktreesInspectedAt = Date.distantPast
    private var largeFilesIsOpen = false
    private var largeFilesClosedAt = Date.distantPast
    /// The scan that runs, or the last one that ran, was asked for the file index.
    private var scanIndexesFiles = false

    /// The age at which the window says the results are old.
    static let freshnessInterval: TimeInterval = 6 * 60 * 60
    /// The age at which opening the window starts a scan on its own.
    static let automaticScanInterval: TimeInterval = 15 * 60
    /// The age at which Hemdiff scans on its own while it only sits in the menu bar.
    /// With a list that is never older, Free Space Now knows what to delete when it is needed.
    static let backgroundScanInterval: TimeInterval = 6 * 60 * 60
    /// How long the views use one answer about the open apps. Asking macOS takes one
    /// message per open app, and the views ask on every redraw.
    static let openAppsLifetime: TimeInterval = 15
    /// The age from which opening the window reads the temp folder again.
    static let leftoverInterval: TimeInterval = 60
    /// The age from which the temp folder is read again while the disk is getting full,
    /// also with the window closed.
    static let leftoverIntervalOnAFullDisk: TimeInterval = 5 * 60
    /// The leftovers that are deleted in one go. The window shows the freed space after each
    /// batch, and Stop takes effect between two.
    static let leftoverBatch = 256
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
        tempLeftovers: TempLeftovers? = TempLeftovers.userTempFolder.map { TempLeftovers(folder: $0) },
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
        self.tempLeftovers = tempLeftovers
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
                self?.refreshLeftoversOnAFullDisk()
            }
        }

        backgroundScanTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30 * 60))
                guard !Task.isCancelled else { break }
                // A scan reads the whole home folder. On battery saving it can wait.
                guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { continue }
                self?.scanInBackgroundIfOutdated()
            }
        }

        gitAnswerTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.askGitAboutUnusedFolders()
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
        // The saved result has no leftovers in it, and reading the temp folder is cheap.
        Task(priority: .utility) { [weak self] in await self?.refreshLeftovers() }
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

    /// Called when the window or the menu bar panel opens, and when the app comes to the
    /// front. The saved list stays on screen and usable while the new scan runs. Nobody
    /// waits for it, so it runs at a low priority and leaves the processor to a build.
    func scanIfOutdated(now: Date = Date()) {
        guard scansAutomatically, !isShowingSetup else { return }
        refreshLeftovers(ifOlderThan: Self.leftoverInterval)
        guard !coversCurrentRoots || !snapshot.isFresh(at: now, maxAge: Self.automaticScanInterval) else {
            // The saved list has no worktrees in it. They are checked again on their own.
            if now.timeIntervalSince(worktreesInspectedAt) > Self.automaticScanInterval {
                Task(priority: .utility) { await refreshWorktrees() }
            }
            return
        }
        startScan(priority: .utility)
    }

    /// Called every half hour while Hemdiff runs. It scans when the list is six hours old.
    ///
    /// The worktrees are not checked from here. A check reads every file of every worktree
    /// and runs Git in each, and nobody sees the answer before the window or the panel
    /// opens. Opening one of them checks the worktrees again.
    func scanInBackgroundIfOutdated(now: Date = Date()) {
        guard scansAutomatically, !isShowingSetup else { return }
        guard !coversCurrentRoots || !snapshot.isFresh(at: now, maxAge: Self.backgroundScanInterval) else { return }
        startScan(priority: .utility)
    }

    func refreshVolume() {
        do {
            disk.record(try volumeMonitor.measure())
        } catch {
            errorMessage = "Disk capacity could not be refreshed: \(error.localizedDescription)"
        }
    }

    /// Starts a scan. A scan that a person asked for runs at the priority of the click.
    /// A scan that Hemdiff starts on its own passes `.utility`.
    func startScan(priority: TaskPriority = .userInitiated) {
        guard !isScanning, !isCleanupBlocked, !isReviewingDeletion, !isShowingSetup else { return }
        scanGeneration = UUID()
        isScanning = true
        owedScan = nil
        scanPriority = priority
        let indexesFiles = needsFileIndex()
        scanIndexesFiles = indexesFiles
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
        // A task that waits for a slower task lends it its own priority. This task waits
        // for the scan, so it runs at the priority of the scan.
        scanTask = Task(priority: priority) { [weak self] in
            var finished = false
            defer {
                self?.isScanning = false
                self?.scanProgress = nil
                if finished { self?.scanForFileIndexIfMissing() }
            }
            do {
                let completed = try await scanner.scan(
                    configuration: configuration,
                    priority: priority,
                    indexesFiles: indexesFiles,
                    progress: { progress in
                        progressRelay.send(progress)
                    },
                    onArtifactsUpdated: { artifacts, categories in
                        progressRelay.sendArtifacts(artifacts, categories: categories)
                    }
                )
                guard let self, !Task.isCancelled else { return }
                finished = true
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
                Task(priority: priority) {
                    await self.refreshLeftovers()
                    await self.refreshWorktrees()
                }
            } catch is CancellationError {
                // Keep the previous result.
            } catch {
                self?.errorMessage = "Scan stopped: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - The file index

    /// How long after the Large Files screen was closed a scan still writes the file index.
    static let fileIndexLifetime: TimeInterval = 30 * 60

    /// The file index has one row for every file under the scan locations. The Large Files
    /// screen pages through it. On a disk with many files it is hundreds of megabytes, and
    /// every scan writes it again, so a scan writes it only for somebody who uses that
    /// screen. Without the index the screen shows the largest files of each kind.
    func needsFileIndex(at now: Date = Date()) -> Bool {
        largeFilesIsOpen || now.timeIntervalSince(largeFilesClosedAt) < Self.fileIndexLifetime
    }

    /// Called when the Large Files screen opens. A scan that writes the file index starts
    /// when the list on screen has none.
    func largeFilesOpened() {
        largeFilesIsOpen = true
        // Opening the screen again is a new request, also after a scan that could not
        // write the index.
        if !isScanning { scanIndexesFiles = false }
        scanForFileIndexIfMissing()
    }

    func largeFilesClosed(at now: Date = Date()) {
        largeFilesIsOpen = false
        largeFilesClosedAt = now
    }

    /// A scan that was asked for the index and ended without one could not write it,
    /// which happens on a full disk. That scan is not repeated.
    private func scanForFileIndexIfMissing() {
        guard largeFilesIsOpen, snapshot.content.indexPath == nil, !scanIndexesFiles,
              scansAutomatically, !scanRoots.isEmpty
        else { return }
        startScan()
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

    var volume: VolumeSnapshot? { disk.volume }

    var pressure: DiskPressure { disk.pressure }

    /// How much each category of the Clean Up list can free.
    /// Build output inside a removable worktree counts as build output, not as worktree.
    func freeableBytes(_ category: CleanupCategory) -> Int64 {
        if let known = freeableByCategory { return known[category] ?? 0 }
        var bytes: [CleanupCategory: Int64] = [:]
        let removable = worktrees.filter(\.isRemovable)
        var insideWorktrees: Int64 = 0
        for artifact in snapshot.artifacts {
            bytes[artifact.kind.category, default: 0] += artifact.allocatedBytes
            if removable.contains(where: { PathSafety.contains(path: artifact.path, in: $0.path) }) {
                insideWorktrees += artifact.allocatedBytes
            }
        }
        bytes[.worktrees] = max(0, removable.reduce(0) { $0 + $1.allocatedBytes } - insideWorktrees)
        bytes[.leftovers] = leftovers.bytes
        freeableByCategory = bytes
        return bytes[category] ?? 0
    }

    var freeableBytes: Int64 {
        CleanupCategory.allCases.reduce(0) { $0 + freeableBytes($1) }
    }

    var selectedWorktrees: [Worktree] {
        worktrees.filter { selectedWorktreeIDs.contains($0.id) && $0.isRemovable }
    }

    var selectedLeftovers: [LeftoverGroup] {
        leftovers.filter { selectedLeftoverKinds.contains($0.kind) }
    }

    var selectedBytes: Int64 {
        selectedArtifacts.reduce(0) { $0 + $1.allocatedBytes }
            + selectedWorktrees.reduce(0) { $0 + $1.allocatedBytes }
            + selectedLeftovers.bytes
    }

    /// The checked rows of the list.
    var selectedCount: Int { selectedArtifacts.count + selectedWorktrees.count + selectedLeftovers.count }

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

    func toggleSelection(_ leftover: LeftoverGroup) {
        selectedLeftoverKinds.formSymmetricDifference([leftover.kind])
    }

    func select(_ artifacts: [Artifact]) {
        selectedArtifactIDs.formUnion(artifacts.map(\.id))
    }

    func select(_ leftovers: [LeftoverGroup]) {
        selectedLeftoverKinds.formUnion(leftovers.map(\.kind))
    }

    func deselect(_ leftovers: [LeftoverGroup]) {
        selectedLeftoverKinds.subtract(leftovers.map(\.kind))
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
        selectedLeftoverKinds.removeAll()
    }

    // MARK: - Cleanup review

    func requestQuickCleanup(navigateToCleanup: Bool = true) {
        guard !isCleanupBlocked, !isReviewingDeletion, !isShowingSetup else { return }
        requestCleanup(snapshot.artifacts.sorted { $0.allocatedBytes > $1.allocatedBytes },
                       worktrees: worktrees.filter(\.isRemovable),
                       leftovers: leftovers,
                       navigateToCleanup: navigateToCleanup)
    }

    func requestCleanup(
        _ artifacts: [Artifact], worktrees: [Worktree] = [], leftovers: [LeftoverGroup] = [],
        navigateToCleanup: Bool = true
    ) {
        guard !isCleanupBlocked, !isReviewingDeletion, !isShowingSetup else {
            errorMessage = "Wait for the current cleanup to finish."
            return
        }
        let removable = worktrees.filter(\.isRemovable)
        // The lines and the files behind them come from the same read of the temp folder, so
        // the question counts exactly what the delete removes.
        let kinds = Set(leftovers.map(\.kind))
        // Removing a worktree deletes the build output inside it.
        let review = CleanupReview(
            artifacts: artifacts.filter { artifact in
                !removable.contains { PathSafety.contains(path: artifact.path, in: $0.path) }
            },
            worktrees: removable,
            leftovers: self.leftovers.filter { kinds.contains($0.kind) },
            leftoverItems: leftoverItems.filter { kinds.contains($0.kind) }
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
                       worktrees: selectedWorktrees.sorted { $0.allocatedBytes > $1.allocatedBytes },
                       leftovers: selectedLeftovers)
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
    var immediateCleanup: ImmediateCleanup { immediateCleanup(at: Date()) }

    /// What the Free Now button deletes at `now`. A view that is drawn for one moment
    /// passes that moment, so the button and the list next to it agree.
    func immediateCleanup(at now: Date) -> ImmediateCleanup {
        ImmediateCleanup(
            artifacts: snapshot.artifacts, leftovers: leftovers, leftoverItems: leftoverItems,
            minimumAge: minimumAge, appsRunning: openAppsForDisplay(), now: now)
    }

    /// What Free Now would delete at each age the window offers.
    var ageAmounts: [AgeAmount] { ageAmounts(at: Date()) }

    func ageAmounts(at now: Date) -> [AgeAmount] {
        ImmediateCleanup.amounts(artifacts: snapshot.artifacts, appsRunning: openAppsForDisplay(), now: now)
    }

    /// The open apps, from an answer that is at most `openAppsLifetime` old.
    private func openAppsForDisplay() -> Set<String> {
        let now = ProcessInfo.processInfo.systemUptime
        if let recent = recentOpenApps, now - recent.readAt < Self.openAppsLifetime { return recent.identifiers }
        return readOpenApps()
    }

    private func readOpenApps() -> Set<String> {
        let identifiers = openApps()
        recentOpenApps = (identifiers, ProcessInfo.processInfo.systemUptime)
        return identifiers
    }

    /// Deletes what `immediateCleanup` lists, starting at once and without a review.
    /// Returns when the cleanup is done. `clickedAt` is the `ClickTime` of the click.
    func freeSpaceNow(clickedAt: TimeInterval? = nil) async {
        guard !isCleanupBlocked, !isShowingSetup else { return }
        // The cache of an app that opened a moment ago must stay, so the apps are read now.
        let plan = ImmediateCleanup(
            artifacts: snapshot.artifacts, leftovers: leftovers, leftoverItems: leftoverItems,
            minimumAge: minimumAge, appsRunning: readOpenApps())
        guard !plan.isEmpty else { return }
        let service = cleanup
        let proofs = untrackedProofs
        let minimumAge: TimeInterval? = plan.minimumAge > 0 ? plan.minimumAge : nil
        let queue = plan.queue { service.startsWithoutGit($0, untracked: proofs) }
        let stop = CancelFlag()
        var deleteFolders: (@Sendable (CleanupProgress) -> ReclaimResult)?
        if !queue.isEmpty {
            deleteFolders = { progress in
                service.deleteNow(
                    queue, untracked: proofs, minimumAge: minimumAge,
                    progress: progress, cancelled: { stop.isCancelled })
            }
        }
        await runCleanup(
            of: queue, shownAsWorking: queue, worktrees: [], leftovers: plan.leftoverItems,
            expectedCount: queue.count + plan.leftoverItems.count, expectedBytes: plan.expectedBytes,
            clickedAt: clickedAt, stop: stop, deleteFolders: deleteFolders)
    }

    /// Asks Git ahead of time about the folders Free Space Now would delete, so the click
    /// itself starts no Git process. Folders whose saved answer still holds are skipped.
    ///
    /// Git is asked once for each state of a repository's index. An answer that gives no
    /// proof, because a file in the folder is tracked or because Git failed, is not asked
    /// for again until the index changes or `GitQuestion.pause` has passed. Without that
    /// rule such a folder would start one Git process on every round.
    func askGitAboutUnusedFolders(now: Date = Date()) async {
        guard !isAskingGit, !isCleanupBlocked else { return }
        isAskingGit = true
        defer { isAskingGit = false }
        let service = cleanup
        let known = untrackedProofs
        let asked = gitQuestions
        let folders = immediateCleanup.folders
        let (fresh, questions) = await Task.detached(priority: .utility) {
            var questions: [Artifact.ID: GitQuestion] = [:]
            let unanswered = folders.filter { folder in
                guard !service.startsWithoutGit(folder, untracked: known) else { return false }
                let question = GitQuestion(index: GitIndexStamp.current(forFolderAt: folder.projectURL), askedAt: now)
                if let earlier = asked[folder.id], earlier.stillStands(for: question.index, at: now) {
                    questions[folder.id] = earlier
                    return false
                }
                questions[folder.id] = question
                return true
            }
            return (service.untrackedProofs(for: unanswered), questions)
        }.value
        let listed = Set(folders.map(\.id))
        untrackedProofs = known.filter { listed.contains($0.key) }.merging(fresh) { _, new in new }
        gitQuestions = questions
    }

    nonisolated static func openAppIdentifiers() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    // MARK: - Cleanup run

    /// Deletes the confirmed folders and removes the confirmed worktrees. The folders were
    /// chosen one by one, so their age is not looked at.
    func delete(
        _ artifacts: [Artifact], worktrees confirmedWorktrees: [Worktree], clickedAt: TimeInterval? = nil
    ) async {
        await delete(CleanupReview(artifacts: artifacts, worktrees: confirmedWorktrees), clickedAt: clickedAt)
    }

    /// Deletes what the question listed: its folders and its leftovers. Removes its worktrees.
    func delete(_ confirmed: CleanupReview, clickedAt: TimeInterval? = nil) async {
        let artifacts = confirmed.artifacts
        let service = cleanup
        let proofs = untrackedProofs
        let stop = CancelFlag()
        var deleteFolders: (@Sendable (CleanupProgress) -> ReclaimResult)?
        if !artifacts.isEmpty {
            deleteFolders = { progress in
                service.deleteNow(artifacts, untracked: proofs, progress: progress, cancelled: { stop.isCancelled })
            }
        }
        await runCleanup(
            of: artifacts, shownAsWorking: artifacts, worktrees: confirmed.worktrees,
            leftovers: confirmed.leftoverItems,
            expectedCount: artifacts.count + confirmed.worktrees.count + confirmed.leftoverItems.count,
            expectedBytes: confirmed.bytes,
            clickedAt: clickedAt,
            stop: stop,
            deleteFolders: deleteFolders)
    }

    /// One cleanup from start to result: `deleteFolders` deletes build folders off the main
    /// thread, then the leftovers in the temp folder are deleted, then the worktrees are
    /// removed. `run` is published while this works, so the window shows the space freed so far.
    ///
    /// `expectedCount` counts each folder, each worktree and each single leftover.
    ///
    /// The delete starts at once. A running scan is told to stop and is not waited for,
    /// because its result is thrown away anyway.
    ///
    /// `deleteFolders` must stop when `stop` is set. The delete works on threads of its own,
    /// and those cannot see that a Swift task was cancelled.
    private func runCleanup(
        of artifacts: [Artifact],
        shownAsWorking working: [Artifact],
        worktrees confirmedWorktrees: [Worktree],
        leftovers confirmedLeftovers: [Leftover],
        expectedCount: Int,
        expectedBytes: Int64,
        clickedAt: TimeInterval?,
        stop: CancelFlag,
        deleteFolders: (@Sendable (CleanupProgress) -> ReclaimResult)?
    ) async {
        guard !isCleanupBlocked else {
            errorMessage = "Wait for the current cleanup to finish."
            return
        }
        guard deleteFolders != nil || !confirmedWorktrees.isEmpty || !confirmedLeftovers.isEmpty else { return }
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
        cleanupStop = stop
        if isScanning {
            owedScan = scanPriority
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
            current.leftChanged = result.leftChanged
            current.leftLocked = result.leftLocked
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
            current.wasStopped = stop.isCancelled
            cleanupWorker = nil
            removeFromSnapshot(result.reclaimedIDs)
            reclaimingArtifactIDs.subtract(workingIDs)
            run = current
        }

        if !current.wasStopped, !confirmedLeftovers.isEmpty, let tempLeftovers {
            current.currentPath = tempLeftovers.folder.path
            run = current
            await deleteLeftovers(confirmedLeftovers, in: tempLeftovers, stop: stop, updating: &current)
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
        refreshLeftovers(ifOlderThan: Self.leftoverInterval)
        if let owedScan { startScan(priority: owedScan) } else { scanIfOutdated() }
    }

    /// Deletes `leftovers`, the files and folders that a question or the Free Now button
    /// counted. One whose program runs again stays. One that appeared after the list was
    /// read is not in `leftovers`, so it stays until the user has seen it in the list.
    private func deleteLeftovers(
        _ leftovers: [Leftover], in temp: TempLeftovers, stop: CancelFlag, updating current: inout CleanupRun
    ) async {
        leftoverDeletes += 1
        var next = 0
        while next < leftovers.count, !current.wasStopped {
            let batch = Array(leftovers[next..<min(next + Self.leftoverBatch, leftovers.count)])
            next += batch.count
            let removal = await Task.detached(priority: .userInitiated) {
                temp.remove(batch, cancelled: { stop.isCancelled })
            }.value
            current.removedCount += removal.removedItems
            current.removedBytes += removal.removedBytes
            current.leftoversInUse += removal.inUseItems
            current.failures += removal.failures.sorted { $0.key < $1.key }.map { name, reason in
                CleanupFailure(
                    id: Self.leftoverFailurePrefix + name,
                    path: temp.folder.appendingPathComponent(name).path, message: reason)
            }
            current.wasStopped = removal.cancelled || stop.isCancelled
            refreshVolume()
            run = current
        }
        // The folder is read again here, so the list is right when the result shows. After
        // Stop nobody waits for that, because measuring the folders that remain can take
        // long. The list is emptied, and `runCleanup` has the folder read in the background.
        let found = current.wasStopped
            ? nil
            : await Self.leftoversFound(in: temp, priority: .userInitiated, cancelled: { stop.isCancelled })
        if let found, !stop.isCancelled {
            leftoversReadAt = ProcessInfo.processInfo.systemUptime
            showLeftovers(found)
        } else {
            leftoversReadAt = -.infinity
            showLeftovers(([], []))
        }
    }

    /// The start of the `id` of a `CleanupFailure` that stands for a leftover.
    private static let leftoverFailurePrefix = "leftover:"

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
        cleanupStop.cancel()
        cleanupWorker?.cancel()
    }

    func dismissRun() {
        guard run?.phase == .finished else { return }
        run = nil
    }

    /// Opens the confirmation again for what the last cleanup could not delete.
    func retryFailures() {
        guard let finished = run, finished.phase == .finished else { return }
        let ids = Set(finished.failures.map(\.id))
        let artifacts = snapshot.artifacts.filter { ids.contains($0.id) }
        let failedWorktrees = worktrees.filter { ids.contains($0.id) }
        // A leftover is deleted with the others of its kind, so the question lists each kind
        // that has a leftover the cleanup could not delete.
        let names = Set(ids.filter { $0.hasPrefix(Self.leftoverFailurePrefix) }
            .map { String($0.dropFirst(Self.leftoverFailurePrefix.count)) })
        let kinds = Set(leftoverItems.filter { names.contains($0.name) }.map(\.kind))
        run = nil
        requestCleanup(
            artifacts, worktrees: failedWorktrees, leftovers: leftovers.filter { kinds.contains($0.kind) })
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
            owedScan = scanPriority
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

    /// Measures every worktree and asks Git which ones are safe to remove. The work runs at
    /// the priority of the task that calls this. Call it from a `.utility` task when nobody
    /// asked for it.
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

    // MARK: - Leftovers in the temp folder

    /// Reads the temp folder and measures what exited programs left in it. The work runs off
    /// the main thread, at the priority of the task that calls this. Call it from a
    /// `.utility` task when nobody asked for it.
    func refreshLeftovers() async {
        guard let tempLeftovers, !isReadingLeftovers, !isDeleting else { return }
        isReadingLeftovers = true
        defer { isReadingLeftovers = false }
        while true {
            let deletesBefore = leftoverDeletes
            leftoversReadAt = ProcessInfo.processInfo.systemUptime
            let found = await Self.leftoversFound(in: tempLeftovers, priority: Task.currentPriority)
            guard !isDeleting else {
                // A cleanup started during the read and can delete what was read. When it is
                // done, `runCleanup` has the folder read again.
                leftoversReadAt = -.infinity
                return
            }
            // A cleanup deleted leftovers during the read, so the folder is read once more.
            guard deletesBefore == leftoverDeletes else { continue }
            showLeftovers(found)
            return
        }
    }

    /// Reads the temp folder again when the list of leftovers is older than `age` seconds.
    private func refreshLeftovers(ifOlderThan age: TimeInterval) {
        guard tempLeftovers != nil, ProcessInfo.processInfo.systemUptime - leftoversReadAt > age else { return }
        Task(priority: .utility) { await refreshLeftovers() }
    }

    /// Called with every reading of the disk. A program that leaves files on every run can
    /// fill the disk while the window is closed, and Free Now and the disk alert can only
    /// delete the leftovers they know about.
    private func refreshLeftoversOnAFullDisk() {
        guard pressure != .fine else { return }
        refreshLeftovers(ifOlderThan: Self.leftoverIntervalOnAFullDisk)
    }

    /// The temp folder that the leftovers are in.
    var tempFolderPath: String? { tempLeftovers?.folder.path }

    private func showLeftovers(_ found: (groups: [LeftoverGroup], items: [Leftover])) {
        leftovers = found.groups
        leftoverItems = found.items
        selectedLeftoverKinds.formIntersection(Set(found.groups.map(\.kind)))
    }

    /// What exited programs left in the folder: one entry for each kind, with its size, and
    /// the files and folders the entries count. A kind whose leftovers hold no data is left
    /// out, because deleting them frees nothing. A folder that cannot be read has none.
    ///
    /// When `cancelled` returns true, the sizes are too small and the result must not be shown.
    private nonisolated static func leftoversFound(
        in temp: TempLeftovers, priority: TaskPriority, cancelled: @escaping @Sendable () -> Bool = { false }
    ) async -> (groups: [LeftoverGroup], items: [Leftover]) {
        await Task.detached(priority: priority) {
            guard let scan = try? temp.find() else { return ([], []) }
            let groups = temp.groups(of: scan.leftovers, cancelled: cancelled).filter { $0.allocatedBytes > 0 }
            let listed = Set(groups.map(\.kind))
            return (groups, scan.leftovers.filter { listed.contains($0.kind) })
        }.value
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
        // Measuring reads every file in the Trash. Until the Trash view was opened,
        // nothing shows its size, so there is nothing to bring up to date.
        if trashSnapshot.measuredAt != .distantPast { trashSnapshot = await fileOperations.measureTrash() }
        refreshVolume()
        isManagingFiles = false
        if let owedScan { startScan(priority: owedScan) }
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

/// One question to Git about a build folder: the state of the index it was asked for.
/// `index` is nil when the repository could not be read.
struct GitQuestion: Equatable, Sendable {
    /// The pause before Git is asked again about a folder whose index did not change.
    static let pause: TimeInterval = 10 * 60

    let index: GitIndexStamp?
    let askedAt: Date

    /// True while Git would give the same answer again: the index is still `index`, and
    /// the question is younger than `pause`.
    func stillStands(for index: GitIndexStamp?, at now: Date) -> Bool {
        self.index == index && now.timeIntervalSince(askedAt) < Self.pause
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
