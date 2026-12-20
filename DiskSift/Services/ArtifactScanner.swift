import Darwin
import Foundation
import HemdiffCore

/// A cancel request that every thread can read: Swift tasks, GCD workers and the threads
/// of the C directory walkers. `Task.isCancelled` is only true inside the cancelled task,
/// so work that runs on threads of its own needs this.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        let value = cancelled
        lock.unlock()
        return value
    }
}

struct ArtifactScanner: Sendable {
    var locator = ProjectLocator()
    /// Where a scan writes its file index.
    var indexDirectory = AppPaths.indexes
    var folderOpenCheck = FolderOpenCheck.shared

    private final class EarlyMeasurementCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (identity: ArtifactFileIdentity, measurement: FastDirectoryMeasurement)] = [:]

        func store(path: String, identity: ArtifactFileIdentity, measurement: FastDirectoryMeasurement) {
            lock.lock()
            entries[path] = (identity, measurement)
            lock.unlock()
        }

        func lookup(path: String, identity: ArtifactFileIdentity) -> FastDirectoryMeasurement? {
            lock.lock()
            let cached = entries[path]
            lock.unlock()
            guard let cached, cached.identity == identity else { return nil }
            return cached.measurement
        }
    }

    /// `priority` is the priority of every thread the scan uses. A scan that nobody waits
    /// for passes `.utility`, so it does not take the processor from a build.
    ///
    /// With `indexesFiles`, the scan also writes the file index: one row for every file
    /// under the scan locations, which the Large Files screen pages through. Without it
    /// the result still has the totals and the largest files of each kind.
    func scan(
        configuration: ScanConfiguration,
        priority: TaskPriority = .userInitiated,
        indexesFiles: Bool = true,
        progress: @escaping @Sendable (ScanProgress) -> Void = { _ in },
        onArtifactsUpdated: (@Sendable ([Artifact], [ScannedCategory]) -> Void)? = nil
    ) async throws -> DiskSnapshot {
        let cancelFlag = CancelFlag()
        if Task.isCancelled { cancelFlag.cancel() }
        let locator = self.locator
        let indexDirectory = self.indexDirectory
        let folderOpenCheck = self.folderOpenCheck

        let work = Task.detached(priority: priority) {
            try Self.performScan(
                locator: locator,
                indexDirectory: indexesFiles ? indexDirectory : nil,
                folderOpenCheck: folderOpenCheck,
                configuration: configuration,
                cancelFlag: cancelFlag,
                progress: progress,
                onArtifactsUpdated: onArtifactsUpdated
            )
        }

        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            cancelFlag.cancel()
            work.cancel()
        }
    }

    private static func performScan(
        locator: ProjectLocator,
        indexDirectory: URL?,
        folderOpenCheck: FolderOpenCheck,
        configuration: ScanConfiguration,
        cancelFlag: CancelFlag,
        progress: @escaping @Sendable (ScanProgress) -> Void,
        onArtifactsUpdated: (@Sendable ([Artifact], [ScannedCategory]) -> Void)?
    ) throws -> DiskSnapshot {
        let startedAt = Date()
        let reporter = ScanProgressReporter(progress)
        let isCancelled: @Sendable () -> Bool = { cancelFlag.isCancelled || Task.isCancelled }
        // The index is the first thing a scan writes. With a full disk it cannot be
        // created, and that is exactly when the scan is needed, so the scan continues
        // without one: build output is still found, and Files shows the largest files only.
        // A scan that was not asked for the index has no folder for it.
        let index = indexDirectory.flatMap { try? ContentIndex.temporary(in: $0) }
        var published = false
        defer { if !published { index?.discard() } }

        let earlyCache = EarlyMeasurementCache()
        let earlyGroup = DispatchGroup()
        let onEarlyMarkers: (@Sendable ([ProjectMarker]) -> Void)?
        if let publish = onArtifactsUpdated {
            onEarlyMarkers = { @Sendable earlyMarkers in
                earlyGroup.enter()
                DispatchQueue.globalAtCallerPriority.async {
                    defer { earlyGroup.leave() }
                    guard !isCancelled() else { return }
                    if let partial = try? Self.measureMarkers(
                        earlyMarkers,
                        folderOpenCheck: folderOpenCheck,
                        isCancelled: isCancelled,
                        progress: { reporter.send($0) },
                        cache: earlyCache,
                        recordToCache: true
                    ), !partial.artifacts.isEmpty, !isCancelled() {
                        publish(partial.artifacts, partial.categories)
                    }
                }
            }
        } else {
            onEarlyMarkers = nil
        }

        let discovery = try locator.locate(
            configuration: configuration,
            contentIndex: index,
            isCancelled: isCancelled,
            progress: { reporter.send($0) },
            onEarlyMarkers: onEarlyMarkers
        )
        earlyGroup.wait()
        if isCancelled() { throw CancellationError() }

        var result = try Self.measure(
            discovery: discovery,
            configuration: configuration,
            folderOpenCheck: folderOpenCheck,
            isCancelled: isCancelled,
            progress: { reporter.send($0) },
            cache: earlyCache,
            startedAt: startedAt
        )
        if let onArtifactsUpdated, !result.artifacts.isEmpty, !isCancelled() {
            onArtifactsUpdated(result.artifacts, result.categories)
        }
        if isCancelled() { throw CancellationError() }
        if let index, !discovery.contentIndexFailed, (try? index.finish()) != nil {
            result.content.indexPath = index.path
            published = true
        }
        return result
    }

    func scan(
        roots: [URL],
        progress: @escaping @Sendable (ScanProgress) -> Void = { _ in }
    ) async throws -> DiskSnapshot {
        try await scan(
            configuration: ScanConfiguration(
                automaticDiscoveryRoot: nil,
                explicitRoots: roots
            ),
            progress: progress
        )
    }

    static func normalizedRoots(_ roots: [URL]) -> [URL] {
        let unique = Dictionary(
            roots.map { ($0.standardizedFileURL.path, $0.standardizedFileURL) },
            uniquingKeysWith: { first, _ in first }
        ).values.sorted { $0.path.count < $1.path.count }

        var result: [URL] = []
        for candidate in unique {
            let candidatePath = candidate.path.hasSuffix("/") ? candidate.path : candidate.path + "/"
            let isNested = result.contains { root in
                let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
                return candidatePath.hasPrefix(rootPath)
            }
            if !isNested {
                result.append(candidate)
            }
        }
        return result
    }

    private struct Candidate: Sendable {
        let marker: ProjectMarker
        let artifactURL: URL
        let fileIdentity: ArtifactFileIdentity
        let createdAt: Date?
        let modifiedAt: Date?
    }

    private enum MeasurementOutcome: Sendable {
        case measured(Candidate, FastDirectoryMeasurement)
        case skippedError
        case cancelled
    }

    private struct MeasuredBatch: Sendable {
        let artifacts: [Artifact]
        let categories: [ScannedCategory]
        let filesVisited: Int
        let directoriesVisited: Int
        let errorsSkipped: Int
    }

    private static func measure(
        discovery: ProjectDiscovery,
        configuration: ScanConfiguration,
        folderOpenCheck: FolderOpenCheck,
        isCancelled: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (ScanProgress) -> Void,
        cache: EarlyMeasurementCache? = nil,
        startedAt: Date
    ) throws -> DiskSnapshot {
        let batch = try measureMarkers(
            discovery.markers,
            folderOpenCheck: folderOpenCheck,
            isCancelled: isCancelled,
            progress: progress,
            cache: cache,
            recordToCache: false
        )
        let roots = (
            configuration.automaticDiscoveryRoot.map { [$0] } ?? []
        ) + normalizedRoots(configuration.explicitRoots)

        return DiskSnapshot(
            schemaVersion: DiskSnapshot.currentSchemaVersion,
            roots: roots.map(\.path),
            startedAt: startedAt,
            finishedAt: Date(),
            filesVisited: batch.filesVisited,
            directoriesVisited: batch.directoriesVisited,
            errorsSkipped: discovery.errorsSkipped + batch.errorsSkipped,
            categories: batch.categories,
            artifacts: batch.artifacts,
            content: discovery.content
        )
    }

    private static func measureMarkers(
        _ markers: [ProjectMarker],
        folderOpenCheck: FolderOpenCheck,
        isCancelled: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (ScanProgress) -> Void,
        cache: EarlyMeasurementCache?,
        recordToCache: Bool
    ) throws -> MeasuredBatch {
        var errorsSkipped = 0
        var measuredPaths = Set<String>()
        var acceptedContainers: [String] = []
        var candidates: [Candidate] = []

        let orderedMarkers = markers.sorted {
            let left = $0.artifactURL ?? $0.projectURL.appendingPathComponent($0.kind.folderName)
            let right = $1.artifactURL ?? $1.projectURL.appendingPathComponent($1.kind.folderName)
            return left.path.count == right.path.count ? left.path < right.path : left.path.count < right.path.count
        }
        candidates.reserveCapacity(orderedMarkers.count)

        for marker in orderedMarkers {
            if isCancelled() { throw CancellationError() }
            let artifactURL = (
                marker.artifactURL
                    ?? marker.projectURL.appendingPathComponent(
                        marker.kind.folderName,
                        isDirectory: true
                    )
            ).standardizedFileURL
            let artifactPath = artifactURL.path
            guard measuredPaths.insert(artifactPath).inserted else { continue }
            guard !acceptedContainers.contains(where: { PathSafety.contains(path: artifactPath, in: $0) }) else { continue }

            var info = stat()
            guard artifactPath.withCString({ lstat($0, &info) }) == 0 else { continue }
            guard (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            guard !PathSafety.hasSymbolicLink(atStandardizedPath: artifactPath) else { continue }

            let fileIdentity = ArtifactFileIdentity(
                volume: UInt64(bitPattern: Int64(info.st_dev)),
                file: UInt64(info.st_ino)
            )
            let createdAt: Date? = info.st_birthtimespec.tv_sec > 0
                ? Date(timeIntervalSince1970: Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000.0)
                : nil
            let modifiedAt = Date(
                timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000.0
            )
            acceptedContainers.append(artifactPath)
            candidates.append(
                Candidate(
                    marker: marker,
                    artifactURL: artifactURL,
                    fileIdentity: fileIdentity,
                    createdAt: createdAt,
                    modifiedAt: modifiedAt
                )
            )
        }

        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let outerWorkers = min(candidates.count, cores)
        let innerThreads = max(1, min(4, cores / max(1, outerWorkers)))

        let outcomes = UnsafeMutableBufferPointer<MeasurementOutcome?>.allocate(capacity: candidates.count)
        outcomes.initialize(repeating: nil)
        defer {
            outcomes.deinitialize()
            outcomes.deallocate()
        }

        let stateLock = NSLock()
        var nextIndex = 0
        var runningFiles = 0
        var runningDirectories = 0
        var runningArtifacts = 0
        var runningBytes: Int64 = 0

        @Sendable func resolveCandidate(_ candidate: Candidate) -> MeasurementOutcome {
            if !recordToCache, let cached = cache?.lookup(path: candidate.artifactURL.path, identity: candidate.fileIdentity) {
                return .measured(candidate, cached)
            }
            let outcome = measureCandidate(
                candidate,
                folderOpenCheck: folderOpenCheck,
                maxThreads: innerThreads,
                isCancelled: isCancelled
            )
            if recordToCache, case let .measured(_, measured) = outcome {
                cache?.store(path: candidate.artifactURL.path, identity: candidate.fileIdentity, measurement: measured)
            }
            return outcome
        }

        if outerWorkers <= 1 {
            for idx in candidates.indices {
                if isCancelled() { throw CancellationError() }
                let candidate = candidates[idx]
                let outcome = resolveCandidate(candidate)
                if case .cancelled = outcome { throw CancellationError() }
                outcomes[idx] = outcome
                if case let .measured(_, measured) = outcome {
                    runningFiles += measured.files
                    runningDirectories += measured.directories
                    runningArtifacts += 1
                    runningBytes += measured.bytes
                    progress(
                        ScanProgress(
                            currentPath: candidate.artifactURL.path,
                            entriesVisited: runningFiles + runningDirectories,
                            artifactsFound: runningArtifacts,
                            bytesMeasured: runningBytes
                        )
                    )
                }
            }
        } else {
            DispatchQueue.concurrentPerform(iterations: outerWorkers) { _ in
                while true {
                    if isCancelled() { return }
                    stateLock.lock()
                    let idx = nextIndex
                    if idx >= candidates.count {
                        stateLock.unlock()
                        return
                    }
                    nextIndex += 1
                    stateLock.unlock()

                    let candidate = candidates[idx]
                    let outcome = resolveCandidate(candidate)
                    outcomes[idx] = outcome

                    if case let .measured(_, measured) = outcome {
                        stateLock.lock()
                        runningFiles += measured.files
                        runningDirectories += measured.directories
                        runningArtifacts += 1
                        runningBytes += measured.bytes
                        let snapshotProgress = ScanProgress(
                            currentPath: candidate.artifactURL.path,
                            entriesVisited: runningFiles + runningDirectories,
                            artifactsFound: runningArtifacts,
                            bytesMeasured: runningBytes
                        )
                        stateLock.unlock()
                        progress(snapshotProgress)
                    } else if case .cancelled = outcome {
                        return
                    }
                }
            }
            if isCancelled() { throw CancellationError() }
        }

        var artifacts: [Artifact] = []
        artifacts.reserveCapacity(candidates.count)
        var categoryBytes: [String: Int64] = [:]
        var categoryMetadata: [String: (name: String, path: String)] = [:]
        var filesVisited = 0
        var directoriesVisited = 0
        var enclosingRepoCache: [String: GitRepository?] = [:]
        var scopedRepoCache: [String: GitRepository?] = [:]

        for idx in candidates.indices {
            guard let outcome = outcomes[idx] else { continue }
            switch outcome {
            case .cancelled:
                throw CancellationError()
            case .skippedError:
                errorsSkipped += 1
            case let .measured(candidate, measured):
                filesVisited += measured.files
                directoriesVisited += measured.directories
                errorsSkipped += measured.errors
                guard isListed(candidate.marker.kind, allocatedBytes: measured.bytes) else { continue }

                let projectPath = candidate.marker.projectURL.path
                let repository: GitRepository?
                if let cached = enclosingRepoCache[projectPath] {
                    repository = cached
                } else {
                    let resolved = GitRepository.enclosing(candidate.marker.projectURL)
                    enclosingRepoCache[projectPath] = resolved
                    repository = resolved
                }

                let scopeKey = "\(projectPath)\0\(candidate.marker.scopeRoot.path)"
                let scopedRepository: GitRepository?
                if let cached = scopedRepoCache[scopeKey] {
                    scopedRepository = cached
                } else {
                    let resolved = GitRepository.enclosing(
                        candidate.marker.projectURL,
                        stoppingAt: candidate.marker.scopeRoot
                    )
                    scopedRepoCache[scopeKey] = resolved
                    scopedRepository = resolved
                }
                let worktreeName = (scopedRepository?.isLinkedWorktree == true)
                    ? scopedRepository?.root.lastPathComponent
                    : nil

                let category = categoryIdentity(
                    for: candidate.marker.projectURL,
                    root: candidate.marker.scopeRoot
                )
                categoryBytes[category.id, default: 0] += measured.bytes
                categoryMetadata[category.id] = (category.name, category.path)
                artifacts.append(
                    Artifact(
                        kind: candidate.marker.kind,
                        path: candidate.artifactURL.path,
                        projectPath: projectPath,
                        repositoryRootPath: repository?.root.path,
                        repositoryCommonPath: repository?.commonDirectory.path,
                        allocatedBytes: measured.bytes,
                        createdAt: candidate.createdAt,
                        modifiedAt: [candidate.modifiedAt, measured.newestModification].compactMap { $0 }.max(),
                        worktreeName: worktreeName,
                        fileIdentity: candidate.fileIdentity
                    )
                )
            }
        }

        let categories = categoryBytes.map { key, bytes in
            let metadata = categoryMetadata[key] ?? (name: key, path: key)
            return ScannedCategory(
                id: key,
                name: metadata.name,
                path: metadata.path,
                allocatedBytes: bytes
            )
        }.sorted { $0.allocatedBytes > $1.allocatedBytes }

        return MeasuredBatch(
            artifacts: artifacts.sorted { $0.allocatedBytes > $1.allocatedBytes },
            categories: categories,
            filesVisited: filesVisited,
            directoriesVisited: directoriesVisited,
            errorsSkipped: errorsSkipped
        )
    }

    /// Tool caches such as ~/Library/Caches hold hundreds of tiny folders, so
    /// only cache folders of at least this size are listed.
    static let smallestListedCacheBytes: Int64 = 16 * 1024 * 1024

    /// Build output and Xcode DerivedData are always listed. Other tool cache
    /// folders are listed only from `smallestListedCacheBytes` up.
    static func isListed(_ kind: ArtifactKind, allocatedBytes: Int64) -> Bool {
        guard kind.isKnownContainerArtifact, kind != .xcodeDerivedData else { return true }
        return allocatedBytes >= smallestListedCacheBytes
    }

    private static func measureCandidate(
        _ candidate: Candidate,
        folderOpenCheck: FolderOpenCheck,
        maxThreads: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> MeasurementOutcome {
        // Tool caches sit next to folders that macOS protects with a consent
        // prompt. Measuring one of those would wait for the user's reply.
        if candidate.marker.kind.isKnownContainerArtifact,
           folderOpenCheck.check(candidate.artifactURL.path) != .opens {
            return .skippedError
        }
        do {
            let measured = try FastFilesystem.measureDirectory(
                atPath: candidate.artifactURL.path,
                maxThreads: maxThreads,
                cancelled: isCancelled
            )
            guard try ArtifactFileIdentity.capture(at: candidate.artifactURL) == candidate.fileIdentity else {
                return .skippedError
            }
            return .measured(candidate, measured)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .skippedError
        }
    }

    static func measureDirectory(
        _ url: URL,
        maxThreads: Int = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)),
        cancelled: @escaping () -> Bool = { Task.isCancelled }
    ) throws -> (
        bytes: Int64,
        files: Int,
        directories: Int,
        errors: Int
    ) {
        let measured = try FastFilesystem.measureDirectory(
            atPath: url.standardizedFileURL.path,
            maxThreads: maxThreads,
            cancelled: cancelled
        )
        return (measured.bytes, measured.files, measured.directories, measured.errors)
    }

    private static func categoryIdentity(for url: URL, root: URL) -> (
        id: String,
        name: String,
        path: String
    ) {
        let rootComponents = root.standardizedFileURL.pathComponents
        let urlComponents = url.standardizedFileURL.pathComponents
        if rootComponents == urlComponents {
            return (root.path, root.lastPathComponent, root.path)
        }
        let relative = urlComponents.dropFirst(rootComponents.count)
        let first = relative.first ?? root.lastPathComponent
        let categoryURL = root.appendingPathComponent(first)
        return (categoryURL.path, first, categoryURL.path)
    }
}

extension DispatchQueue {
    /// A global queue at the priority of the calling thread. Work that a scan hands to
    /// another thread then runs at the priority of the scan: fast for a scan that a
    /// person waits for, and out of the way of a build for a scan in the background.
    static var globalAtCallerPriority: DispatchQueue {
        .global(qos: DispatchQoS.QoSClass(rawValue: qos_class_self()) ?? .default)
    }
}

/// One publication budget across discovery, scan roots, and artifact measurement.
private final class ScanProgressReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPublication = -Double.infinity
    private let receive: @Sendable (ScanProgress) -> Void

    init(_ receive: @escaping @Sendable (ScanProgress) -> Void) { self.receive = receive }

    func send(_ progress: ScanProgress) {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPublication >= 0.25 else { lock.unlock(); return }
        lastPublication = now
        lock.unlock()
        receive(progress)
    }
}
