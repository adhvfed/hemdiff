import Foundation
import HemdiffCore

struct ScanConfiguration: Sendable {
    let automaticDiscoveryRoot: URL?
    let explicitRoots: [URL]

    static var macDefault: ScanConfiguration {
        ScanConfiguration(
            automaticDiscoveryRoot: FileManager.default.homeDirectoryForCurrentUser,
            explicitRoots: []
        )
    }
}

struct ProjectMarker: Hashable, Sendable {
    let projectURL: URL
    let kind: ArtifactKind
    let scopeRoot: URL
    let artifactURL: URL?

    init(
        projectURL: URL,
        kind: ArtifactKind,
        scopeRoot: URL,
        artifactURL: URL? = nil
    ) {
        self.projectURL = projectURL
        self.kind = kind
        self.scopeRoot = scopeRoot
        self.artifactURL = artifactURL
    }
}

struct ProjectDiscovery: Sendable {
    let markers: [ProjectMarker]
    let errorsSkipped: Int
    var repositoryRoots: [URL] = []
    var content = ContentInventory()
    /// A write to the file index failed, so the index is missing files and must not be used.
    var contentIndexFailed = false
}

struct ProjectLocator: Sendable {
    var indexedPaths: @Sendable (URL) throws -> [String] = { try Self.spotlightPaths(in: $0) }

    private static let query =
        #"kMDItemFSName == "Cargo.toml"c || kMDItemFSName == "package.json"c || kMDItemFSName == "Package.swift"c || kMDItemFSName == "target"c || kMDItemFSName == "node_modules"c || kMDItemFSName == ".next"c || kMDItemFSName == ".build"c || kMDItemFSName == ".git"c || kMDItemFSName == "HEAD"c || kMDItemFSName == "turbo.json"c || kMDItemFSName == "turbo.jsonc"c || kMDItemFSName == ".terraform.lock.hcl"c || kMDItemFSName == "pyproject.toml"c || kMDItemFSName == "pytest.ini"c || kMDItemFSName == "setup.cfg"c || kMDItemFSName == "ruff.toml"c || kMDItemFSName == "mypy.ini"c || kMDItemFSName == "pom.xml"c || kMDItemFSName == "build.gradle"c || kMDItemFSName == "build.gradle.kts"c"#

    private static let protectedHomeFolders: Set<String> = [
        "Desktop",
        "Documents",
        "Downloads",
        "Library",
        "Movies",
        "Music",
        "Pictures",
    ]

    private static let excludedComponents: Set<String> = [
        ".Trash",
        ".cache",
        ".cargo",
        ".docker",
        ".build",
        ".git",
        ".local",
        ".npm",
        ".next",
        ".orbstack",
        ".rustup",
        "DerivedData",
        "Library",
        "node_modules",
        "target",
    ]

    private static let buildComponents: Set<String> = [
        "target", "node_modules", ".next", ".build", "DerivedData", ".git",
    ]

    private static let singleFolderArtifactKinds: [String: [ArtifactKind]] = {
        var map: [String: [ArtifactKind]] = [:]
        for kind in ArtifactKind.allCases where !kind.isKnownContainerArtifact && !kind.folderName.contains("/") {
            map[kind.folderName, default: []].append(kind)
        }
        return map
    }()

    private static let markerFileArtifactKinds: [String: [ArtifactKind]] = {
        var map: [String: [ArtifactKind]] = [:]
        for kind in ArtifactKind.allCases where !kind.isKnownContainerArtifact {
            for marker in kind.markerNames {
                map[marker, default: []].append(kind)
            }
        }
        return map
    }()

    private static let spotlightFolderArtifactKind: [String: ArtifactKind] = {
        var map: [String: ArtifactKind] = [:]
        for kind in ArtifactKind.allCases where !kind.isKnownContainerArtifact && !kind.folderName.contains("/") {
            if map[kind.folderName] == nil {
                map[kind.folderName] = kind
            }
        }
        return map
    }()

    private static let markerOrFolderArtifactKinds: [String: [ArtifactKind]] = {
        var map: [String: [ArtifactKind]] = [:]
        for kind in ArtifactKind.allCases where !kind.isKnownContainerArtifact {
            for marker in kind.markerNames {
                if !map[marker, default: []].contains(kind) {
                    map[marker, default: []].append(kind)
                }
            }
            if !kind.folderName.contains("/") {
                if !map[kind.folderName, default: []].contains(kind) {
                    map[kind.folderName, default: []].append(kind)
                }
            }
        }
        return map
    }()

    static func xcodeDerivedDataRoot(in home: URL) -> URL {
        ArtifactContainers.xcodeDerivedDataRoot(in: home)
    }

    private struct AutomaticDiscoveryResult: Sendable {
        var markers = Set<ProjectMarker>()
        var repositories = Set<URL>()
        var errorsSkipped = 0
        var cancelled = false
    }

    func locate(
        configuration: ScanConfiguration,
        contentIndex: ContentIndex? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled },
        progress: @escaping @Sendable (ScanProgress) -> Void = { _ in },
        onEarlyMarkers: (@Sendable ([ProjectMarker]) -> Void)? = nil
    ) throws -> ProjectDiscovery {
        var markers = Set<ProjectMarker>()
        var errorsSkipped = 0
        var repositories = Set<URL>()
        let explicitRoots = ArtifactScanner.normalizedRoots(configuration.explicitRoots)
        let sink = WalkSink(content: ContentInventoryBuilder(index: contentIndex), progress: progress)

        let explicitLock = NSLock()
        var explicitMarkers = Set<ProjectMarker>()
        var explicitRepositories = Set<URL>()
        var explicitErrors = 0
        var explicitError: Error?
        let explicitGroup = DispatchGroup()

        if !explicitRoots.isEmpty && configuration.automaticDiscoveryRoot != nil {
            let locatorCopy = self
            explicitGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { explicitGroup.leave() }
                var localMarkers = Set<ProjectMarker>()
                var localRepositories = Set<URL>()
                var localErrors = 0
                var caughtError: Error?
                do {
                    for root in explicitRoots {
                        if isCancelled() { throw CancellationError() }
                        let classifiesContent = !root.standardizedFileURL.pathComponents.contains { Self.buildComponents.contains($0) }
                            && !ArtifactRules.containsArtifact(root)
                        let fallback = try locatorCopy.walkMarkers(
                            in: root,
                            sink: sink,
                            classifiesContent: classifiesContent,
                            isCancelled: isCancelled
                        )
                        localMarkers.formUnion(fallback.markers)
                        localRepositories.formUnion(fallback.repositoryRoots)
                        localErrors += fallback.errorsSkipped
                        sink.addErrors(fallback.errorsSkipped)
                    }
                } catch {
                    caughtError = error
                }
                explicitLock.lock()
                explicitMarkers = localMarkers
                explicitRepositories = localRepositories
                explicitErrors = localErrors
                explicitError = caughtError
                explicitLock.unlock()
            }
        }

        var autoResult = AutomaticDiscoveryResult()
        if let automaticRoot = configuration.automaticDiscoveryRoot {
            autoResult = discoverAutomatic(in: automaticRoot, isCancelled: isCancelled)
            if let onEarlyMarkers, !autoResult.cancelled, !isCancelled(), !autoResult.markers.isEmpty {
                onEarlyMarkers(Array(autoResult.markers))
            }
        } else {
            for root in explicitRoots {
                if isCancelled() { throw CancellationError() }

                // Explicit roots inside build output must not count those bytes again as personal files.
                let classifiesContent = !root.standardizedFileURL.pathComponents.contains { Self.buildComponents.contains($0) }
                    && !ArtifactRules.containsArtifact(root)
                let fallback = try walkMarkers(
                    in: root,
                    sink: sink,
                    classifiesContent: classifiesContent,
                    isCancelled: isCancelled
                )
                markers.formUnion(fallback.markers)
                repositories.formUnion(fallback.repositoryRoots)
                errorsSkipped += fallback.errorsSkipped
                sink.addErrors(fallback.errorsSkipped)
            }
        }

        explicitGroup.wait()
        if let explicitError { throw explicitError }
        if autoResult.cancelled || isCancelled() { throw CancellationError() }

        markers.formUnion(explicitMarkers)
        repositories.formUnion(explicitRepositories)
        errorsSkipped += explicitErrors
        markers.formUnion(autoResult.markers)
        repositories.formUnion(autoResult.repositories)
        errorsSkipped += autoResult.errorsSkipped

        var enclosingCache: [String: GitRepository?] = [:]
        for marker in markers {
            if isCancelled() { throw CancellationError() }
            let cacheKey = "\(marker.projectURL.path)\0\(marker.scopeRoot.path)"
            let repository: GitRepository?
            if let cached = enclosingCache[cacheKey] {
                repository = cached
            } else {
                let resolved = GitRepository.enclosing(marker.projectURL, stoppingAt: marker.scopeRoot)
                enclosingCache[cacheKey] = resolved
                repository = resolved
            }
            if let repository {
                repositories.insert(repository.root)
            }
        }

        var pending = Array(repositories)
        var visitedRepositories = Set<String>()
        var walkedWorktrees = Set<String>()
        let explicitRootPaths = configuration.explicitRoots.map { $0.standardizedFileURL.path }

        while !pending.isEmpty {
            if isCancelled() { throw CancellationError() }
            var wave: [(worktree: URL, scope: URL)] = []

            while let root = pending.popLast() {
                if isCancelled() { throw CancellationError() }
                guard let repository = GitRepository.at(root),
                      visitedRepositories.insert(repository.commonDirectory.path).inserted else { continue }
                do {
                    for worktree in try repository.registeredWorktrees() {
                        if isCancelled() { throw CancellationError() }
                        guard let scope = Self.worktreeScope(for: worktree, configuration: configuration),
                              let linked = GitRepository.at(worktree),
                              linked.commonDirectory.path == repository.commonDirectory.path else { continue }
                        guard walkedWorktrees.insert(worktree.path).inserted else { continue }
                        if explicitRootPaths.contains(where: { rootPath in
                            PathSafety.contains(path: worktree.path, in: rootPath)
                                && !Self.containsDependencyOrCacheComponent(worktree.path, relativeTo: rootPath)
                        }) { continue } // Already covered by the complete explicit walk.
                        wave.append((worktree, scope))
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    errorsSkipped += 1
                }
            }

            if wave.isEmpty { break }

            if wave.count == 1 {
                let item = wave[0]
                let ignoredSink = WalkSink(content: ContentInventoryBuilder(), progress: { _ in })
                let discovery = try walkMarkers(
                    in: item.worktree,
                    scopeRoot: item.scope,
                    sink: ignoredSink,
                    classifiesContent: false,
                    isCancelled: isCancelled
                )
                markers.formUnion(discovery.markers)
                pending.append(contentsOf: discovery.repositoryRoots)
                errorsSkipped += discovery.errorsSkipped
            } else {
                let results = UnsafeMutableBufferPointer<Result<ProjectDiscovery, Error>?>.allocate(capacity: wave.count)
                results.initialize(repeating: nil)
                defer {
                    results.deinitialize()
                    results.deallocate()
                }
                let locatorCopy = self
                DispatchQueue.concurrentPerform(iterations: wave.count) { idx in
                    if isCancelled() {
                        results[idx] = .failure(CancellationError())
                        return
                    }
                    let item = wave[idx]
                    let ignoredSink = WalkSink(content: ContentInventoryBuilder(), progress: { _ in })
                    do {
                        let discovery = try locatorCopy.walkMarkers(
                            in: item.worktree,
                            scopeRoot: item.scope,
                            sink: ignoredSink,
                            classifiesContent: false,
                            isCancelled: isCancelled
                        )
                        results[idx] = .success(discovery)
                    } catch {
                        results[idx] = .failure(error)
                    }
                }
                for idx in wave.indices {
                    guard let outcome = results[idx] else { continue }
                    switch outcome {
                    case let .success(discovery):
                        markers.formUnion(discovery.markers)
                        pending.append(contentsOf: discovery.repositoryRoots)
                        errorsSkipped += discovery.errorsSkipped
                    case let .failure(error):
                        if error is CancellationError { throw CancellationError() }
                        errorsSkipped += 1
                    }
                }
            }
        }

        return ProjectDiscovery(
            markers: markers.sorted {
                if $0.projectURL.path == $1.projectURL.path {
                    if $0.kind == $1.kind {
                        return ($0.artifactURL?.path ?? "") < ($1.artifactURL?.path ?? "")
                    }
                    return $0.kind.rawValue < $1.kind.rawValue
                }
                return $0.projectURL.path < $1.projectURL.path
            },
            errorsSkipped: errorsSkipped,
            content: sink.finishInventory(),
            contentIndexFailed: sink.indexFailed
        )
    }

    private func discoverAutomatic(
        in automaticRoot: URL,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> AutomaticDiscoveryResult {
        var result = AutomaticDiscoveryResult()
        let homePath = automaticRoot.standardizedFileURL.path

        let containerLock = NSLock()
        var containerMarkers = Set<ProjectMarker>()
        var containerErrors = 0
        var containerCancelled = false
        let containerGroup = DispatchGroup()

        containerGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { containerGroup.leave() }
            do {
                let found = try Self.knownContainerMarkers(in: automaticRoot, isCancelled: isCancelled)
                containerLock.lock()
                containerMarkers = found.markers
                containerErrors = found.errorsSkipped
                containerLock.unlock()
            } catch {
                containerLock.lock()
                containerCancelled = true
                containerLock.unlock()
            }
        }

        do {
            let paths = try indexedPaths(automaticRoot)
            for path in paths {
                if isCancelled() {
                    result.cancelled = true
                    break
                }
                let name = Self.lastPathComponent(of: path)
                let artifactKind = Self.spotlightFolderArtifactKind[name]
                let isGitMarker = name == ".git" || name == "HEAD"
                let checkPath = isGitMarker ? Self.parentPath(of: path) : path
                guard !Self.isAutomaticallyExcluded(
                    path: checkPath,
                    homePath: homePath,
                    allowingArtifactKind: artifactKind
                ) else {
                    continue
                }
                if isGitMarker {
                    result.repositories.insert(URL(fileURLWithPath: checkPath))
                } else {
                    result.markers.formUnion(
                        projectMarkers(for: URL(fileURLWithPath: path), scopeRoot: automaticRoot)
                    )
                }
            }
        } catch is CancellationError {
            result.cancelled = true
        } catch {
            result.errorsSkipped += 1
        }

        containerGroup.wait()
        if containerCancelled {
            result.cancelled = true
        } else {
            result.markers.formUnion(containerMarkers)
            result.errorsSkipped += containerErrors
        }
        return result
    }

    static func worktreeScope(for url: URL, configuration: ScanConfiguration) -> URL? {
        let urlPath = url.standardizedFileURL.path
        if let root = configuration.explicitRoots.first(where: { PathSafety.contains(path: urlPath, in: $0.standardizedFileURL.path) }),
           !containsDependencyOrCacheComponent(urlPath, relativeTo: root.standardizedFileURL.path) { return root }
        if let home = configuration.automaticDiscoveryRoot {
            let homePath = home.standardizedFileURL.path
            if urlPath != homePath, !isAutomaticallyExcluded(path: urlPath, homePath: homePath) { return home }
        }
        return nil
    }

    /// True when the path runs through a `go/pkg/mod` folder, the Go module
    /// cache. Its folders are downloaded dependencies, not projects, and Go makes
    /// them read-only, so build folders found there cannot be cleaned.
    static func isInGoModuleCache(_ path: Substring) -> Bool {
        let components = path.split(separator: "/")
        guard components.count >= 3 else { return false }
        for index in 2..<components.count
        where components[index - 2] == "go" && components[index - 1] == "pkg" && components[index] == "mod" {
            return true
        }
        return false
    }

    static func isAutomaticallyExcluded(
        _ url: URL,
        home: URL,
        allowingArtifactKind: ArtifactKind? = nil
    ) -> Bool {
        isAutomaticallyExcluded(
            path: url.standardizedFileURL.path,
            homePath: home.standardizedFileURL.path,
            allowingArtifactKind: allowingArtifactKind
        )
    }

    static func isAutomaticallyExcluded(
        path: String,
        homePath: String,
        allowingArtifactKind: ArtifactKind? = nil
    ) -> Bool {
        let normalizedHome = homePath.count > 1 && homePath.hasSuffix("/") ? String(homePath.dropLast()) : homePath
        let normalizedPath = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path

        let relativeSlice: Substring
        if normalizedHome == "/" {
            guard normalizedPath.hasPrefix("/") else { return true }
            relativeSlice = normalizedPath.dropFirst()
        } else if normalizedPath == normalizedHome {
            relativeSlice = ""
        } else {
            guard normalizedPath.count > normalizedHome.count,
                  normalizedPath.hasPrefix(normalizedHome)
            else { return true }
            let boundary = normalizedPath.index(normalizedPath.startIndex, offsetBy: normalizedHome.count)
            guard normalizedPath[boundary] == "/" else { return true }
            relativeSlice = normalizedPath[normalizedPath.index(after: boundary)...]
        }

        if relativeSlice.isEmpty {
            return allowingArtifactKind != nil
        }
        if isInGoModuleCache(relativeSlice) { return true }

        var isFirst = true
        var lastComponent: Substring = ""
        var prevExcluded = false
        var cursor = relativeSlice.startIndex
        while cursor < relativeSlice.endIndex {
            let nextSlash = relativeSlice[cursor...].firstIndex(of: "/") ?? relativeSlice.endIndex
            let component = relativeSlice[cursor..<nextSlash]
            if !component.isEmpty {
                if isFirst {
                    isFirst = false
                    if protectedHomeFolders.contains(String(component)) { return true }
                }
                if !lastComponent.isEmpty && excludedComponents.contains(String(lastComponent)) {
                    prevExcluded = true
                }
                lastComponent = component
            }
            cursor = nextSlash < relativeSlice.endIndex ? relativeSlice.index(after: nextSlash) : relativeSlice.endIndex
        }

        if let allowingArtifactKind {
            guard lastComponent == allowingArtifactKind.folderName else { return true }
            return prevExcluded
        }
        return prevExcluded || (!lastComponent.isEmpty && excludedComponents.contains(String(lastComponent)))
    }

    private static func containsDependencyOrCacheComponent(
        _ path: String,
        relativeTo rootPath: String,
        allowingArtifactKind: ArtifactKind? = nil
    ) -> Bool {
        let normalizedRoot = rootPath.count > 1 && rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        let normalizedPath = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path

        let relativeSlice: Substring
        if normalizedRoot == "/" {
            relativeSlice = normalizedPath.hasPrefix("/") ? normalizedPath.dropFirst() : normalizedPath[...]
        } else if normalizedPath == normalizedRoot {
            relativeSlice = ""
        } else if normalizedPath.count > normalizedRoot.count, normalizedPath.hasPrefix(normalizedRoot) {
            let boundary = normalizedPath.index(normalizedPath.startIndex, offsetBy: normalizedRoot.count)
            relativeSlice = normalizedPath[boundary] == "/" ? normalizedPath[normalizedPath.index(after: boundary)...] : normalizedPath[...]
        } else {
            relativeSlice = normalizedPath[...]
        }

        if relativeSlice.isEmpty {
            return allowingArtifactKind != nil
        }
        if isInGoModuleCache(relativeSlice) { return true }

        var lastComponent: Substring = ""
        var prevExcluded = false
        var cursor = relativeSlice.startIndex
        while cursor < relativeSlice.endIndex {
            let nextSlash = relativeSlice[cursor...].firstIndex(of: "/") ?? relativeSlice.endIndex
            let component = relativeSlice[cursor..<nextSlash]
            if !component.isEmpty {
                if !lastComponent.isEmpty && excludedComponents.contains(String(lastComponent)) {
                    prevExcluded = true
                }
                lastComponent = component
            }
            cursor = nextSlash < relativeSlice.endIndex ? relativeSlice.index(after: nextSlash) : relativeSlice.endIndex
        }

        if let allowingArtifactKind {
            guard lastComponent == allowingArtifactKind.folderName else { return true }
            return prevExcluded
        }
        return prevExcluded || (!lastComponent.isEmpty && excludedComponents.contains(String(lastComponent)))
    }

    private static func spotlightPaths(in root: URL) throws -> [String] {
        let data = try ScanProcess.output(executable: "/usr/bin/mdfind", arguments: ["-0", "-onlyin", root.path, Self.query])

        return data.split(separator: 0).compactMap {
            String(data: Data($0), encoding: .utf8)
        }
    }

    private struct WorkDir: Sendable {
        let path: String
        let name: String
        let parentPath: String
        let isSubdir: Bool
        let parentMatchedTurboCache: Bool
        let parentMatchedTerraformProviders: Bool
    }

    private final class WalkWorkQueue: @unchecked Sendable {
        private let condition = NSCondition()
        private var pending: [WorkDir]
        private var activeWorkers = 0

        init(initial: WorkDir) {
            self.pending = [initial]
        }

        func pop(isCancelled: () -> Bool) -> WorkDir? {
            condition.lock()
            defer { condition.unlock() }
            while pending.isEmpty && activeWorkers > 0 && !isCancelled() {
                condition.wait(until: Date(timeIntervalSinceNow: 0.05))
            }
            if isCancelled() { return nil }
            guard let next = pending.popLast() else { return nil }
            activeWorkers += 1
            return next
        }

        func complete(adding subdirs: [WorkDir]) {
            condition.lock()
            if !subdirs.isEmpty {
                pending.append(contentsOf: subdirs)
            }
            activeWorkers -= 1
            if !subdirs.isEmpty || (pending.isEmpty && activeWorkers == 0) {
                condition.broadcast()
            }
            condition.unlock()
        }

        func wakeAll() {
            condition.lock()
            condition.broadcast()
            condition.unlock()
        }
    }

    private final class WalkSink: @unchecked Sendable {
        private let lock = NSLock()
        private var content: ContentInventoryBuilder
        private let progress: @Sendable (ScanProgress) -> Void
        private var totalVisited = 0
        private var lastProgressUptime = -Double.infinity
        private var didIndexFail = false

        init(content: ContentInventoryBuilder, progress: @escaping @Sendable (ScanProgress) -> Void) {
            self.content = content
            self.progress = progress
        }

        func addErrors(_ count: Int) {
            guard count > 0 else { return }
            lock.lock()
            content.errorsSkipped += count
            lock.unlock()
        }

        func flush(
            items: [ContentItem],
            visitedDelta: Int,
            currentPath: String,
            contentErrors: Int,
            classifiesContent: Bool
        ) {
            var pendingProgress: ScanProgress?
            lock.lock()
            totalVisited += visitedDelta
            content.errorsSkipped += contentErrors
            if !items.isEmpty {
                if let index = content.index, (try? index.appendBatch(items)) == nil {
                    // A failed write (a full disk) leaves the index without these files.
                    // Stop writing to it and keep counting in memory.
                    content.index = nil
                    didIndexFail = true
                }
                for item in items {
                    content.record(item)
                }
            }
            if classifiesContent && content.totalCount > 0 {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastProgressUptime >= 0.25 {
                    lastProgressUptime = now
                    pendingProgress = ScanProgress(
                        currentPath: currentPath,
                        entriesVisited: totalVisited,
                        artifactsFound: 0,
                        bytesMeasured: content.totalAllocatedBytes,
                        filesClassified: content.totalCount
                    )
                }
            }
            lock.unlock()
            if let pendingProgress {
                progress(pendingProgress)
            }
        }

        func recordSingleContent(_ item: ContentItem) throws {
            lock.lock()
            defer { lock.unlock() }
            if let index = content.index, (try? index.append(item)) == nil {
                content.index = nil
                didIndexFail = true
            }
            content.record(item)
        }

        var indexFailed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return didIndexFail
        }

        func finishInventory() -> ContentInventory {
            lock.lock()
            defer { lock.unlock() }
            return content.inventory
        }
    }

    private func walkMarkers(
        in root: URL,
        scopeRoot: URL? = nil,
        sink: WalkSink,
        classifiesContent: Bool = true,
        isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) throws -> ProjectDiscovery {
        if isCancelled() { throw CancellationError() }
        let standardizedRoot = root.standardizedFileURL
        guard PathSafety.isDirectory(standardizedRoot) else {
            return ProjectDiscovery(markers: [], errorsSkipped: 1)
        }
        let standardizedScope = (scopeRoot ?? standardizedRoot).standardizedFileURL

        if let repository = GitRepository.at(standardizedRoot),
           repository.directory.path == standardizedRoot.path {
            return ProjectDiscovery(markers: [], errorsSkipped: 0, repositoryRoots: [standardizedRoot])
        }

        if classifiesContent {
            do {
                let values = try standardizedRoot.resourceValues(
                    forKeys: [.isDirectoryKey, .isPackageKey, .contentModificationDateKey]
                )
                if values.isPackage == true || ContentKind.classify(standardizedRoot, isDirectory: true) != .other {
                    guard !PathSafety.hasSymbolicLink(atStandardizedPath: standardizedRoot.path) else {
                        return ProjectDiscovery(markers: [], errorsSkipped: 0)
                    }
                    let measured = try FastFilesystem.measureDirectory(
                        atPath: standardizedRoot.path,
                        maxThreads: min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)),
                        cancelled: isCancelled
                    )
                    let item = ContentItem(
                        path: standardizedRoot.path,
                        kind: ContentKind.classify(standardizedRoot, isDirectory: true),
                        allocatedBytes: measured.bytes,
                        modifiedAt: values.contentModificationDate,
                        isPackage: true,
                        stamp: try FileStamp.capture(standardizedRoot)
                    )
                    try sink.recordSingleContent(item)
                    return ProjectDiscovery(markers: [], errorsSkipped: 0)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return ProjectDiscovery(markers: [], errorsSkipped: 1)
            }
        }

        let rootPath = standardizedRoot.path
        let queue = WalkWorkQueue(
            initial: WorkDir(
                path: rootPath,
                name: standardizedRoot.lastPathComponent,
                parentPath: Self.parentPath(of: rootPath),
                isSubdir: false,
                parentMatchedTurboCache: false,
                parentMatchedTerraformProviders: false
            )
        )

        let workerCount = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
        let mergeLock = NSLock()
        var allMarkers = Set<ProjectMarker>()
        var allRepositories: [URL] = [standardizedRoot]
        var totalErrors = 0
        var wasCancelled = false

        DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
            var localMarkers = Set<ProjectMarker>()
            var localRepositories: [URL] = []
            var localItems: [ContentItem] = []
            localItems.reserveCapacity(256)
            var localVisited = 0
            var localErrors = 0
            var localContentErrors = 0
            var lastPath = rootPath

            func flushItemsIfNeeded(force: Bool) {
                if !force && localItems.count < 256 && localVisited < 512 { return }
                if localItems.isEmpty && localVisited == 0 && localContentErrors == 0 { return }
                sink.flush(
                    items: localItems,
                    visitedDelta: localVisited,
                    currentPath: lastPath,
                    contentErrors: localContentErrors,
                    classifiesContent: classifiesContent
                )
                localItems.removeAll(keepingCapacity: true)
                localVisited = 0
                localContentErrors = 0
            }

            while let work = queue.pop(isCancelled: isCancelled) {
                if isCancelled() {
                    queue.complete(adding: [])
                    queue.wakeAll()
                    break
                }

                let listing: FastDirectoryListing
                do {
                    listing = try FastFilesystem.listDirectory(atPath: work.path)
                } catch {
                    localErrors += 1
                    queue.complete(adding: [])
                    continue
                }
                localErrors += listing.errors
                lastPath = work.path

                // Pass 1: inspect regular files & bare-git indicator in memory (zero extra syscalls).
                var hasHeadFile = false
                var hasObjectsDir = false
                var hasTerraformLock = false
                var hasTfOrTofu = false
                var matchedKinds = Set<ArtifactKind>()
                var hasGitFileOrHead = false

                for entry in listing.entries {
                    if entry.kind == .regularFile {
                        let name = entry.name
                        if name == "HEAD" {
                            hasHeadFile = true
                            hasGitFileOrHead = true
                        } else if name == ".git" {
                            hasGitFileOrHead = true
                        } else if name == ".terraform.lock.hcl" {
                            hasTerraformLock = true
                        }
                        if name.hasSuffix(".tf") || name.hasSuffix(".tofu") {
                            hasTfOrTofu = true
                        }
                        if let kinds = Self.markerFileArtifactKinds[name] {
                            for kind in kinds where kind != .terraformProviders {
                                matchedKinds.insert(kind)
                            }
                        }
                    } else if entry.kind == .directory && entry.name == "objects" {
                        hasObjectsDir = true
                    }
                }

                if hasTerraformLock && hasTfOrTofu {
                    matchedKinds.insert(.terraformProviders)
                }

                if work.isSubdir && hasHeadFile && hasObjectsDir {
                    let dirURL = URL(fileURLWithPath: work.path)
                    if let repository = GitRepository.at(dirURL), repository.directory.path == work.path {
                        localRepositories.append(dirURL)
                        queue.complete(adding: [])
                        continue
                    }
                }

                let dirURL = URL(fileURLWithPath: work.path)
                if hasGitFileOrHead {
                    localRepositories.append(dirURL)
                }
                if !matchedKinds.isEmpty {
                    for kind in matchedKinds {
                        localMarkers.insert(
                            ProjectMarker(projectURL: dirURL, kind: kind, scopeRoot: standardizedScope)
                        )
                    }
                }

                // Pass 2: classify files, measure packages, prune artifacts, enqueue subdirectories.
                var nextSubdirs: [WorkDir] = []
                let pathPrefix = work.path == "/" ? "/" : work.path + "/"

                for entry in listing.entries {
                    localVisited += 1
                    if localVisited & 255 == 0 && isCancelled() {
                        break
                    }

                    switch entry.kind {
                    case .symbolicLink, .other:
                        continue

                    case .directory:
                        let name = entry.name
                        let childPath = pathPrefix + name

                        if let folderKinds = Self.singleFolderArtifactKinds[name] {
                            var matchedAny = false
                            for kind in folderKinds where matchedKinds.contains(kind) {
                                matchedAny = true
                                localMarkers.insert(
                                    ProjectMarker(projectURL: dirURL, kind: kind, scopeRoot: standardizedScope)
                                )
                            }
                            if matchedAny {
                                continue
                            }
                        }

                        let childMatchedTurbo = (name == ".turbo" && matchedKinds.contains(.turboCache))
                        if childMatchedTurbo {
                            localMarkers.insert(
                                ProjectMarker(projectURL: dirURL, kind: .turboCache, scopeRoot: standardizedScope)
                            )
                        }

                        if name == "cache" && work.name == ".turbo" && work.parentMatchedTurboCache {
                            continue
                        }

                        if name == "providers" && work.name == ".terraform" && work.parentMatchedTerraformProviders {
                            localMarkers.insert(
                                ProjectMarker(
                                    projectURL: URL(fileURLWithPath: work.parentPath),
                                    kind: .terraformProviders,
                                    scopeRoot: standardizedScope
                                )
                            )
                            continue
                        }

                        if name == "mod" && work.name == "pkg"
                            && Self.lastPathComponent(of: work.parentPath) == "go" {
                            continue
                        }

                        if Self.excludedComponents.contains(name) {
                            if name == ".git" {
                                localRepositories.append(dirURL)
                            }
                            continue
                        }

                        if classifiesContent {
                            let dirKind = ContentKind.classify(path: childPath, name: name, isDirectory: true)
                            let isPackage = dirKind != .other
                                || ContentKind.isPackageDirectory(name: name, hasBundleBit: entry.hasBundleBit)
                            if isPackage {
                                if name != ".git" {
                                    do {
                                        let measured = try FastFilesystem.measureDirectory(
                                            atPath: childPath,
                                            maxThreads: 1,
                                            cancelled: isCancelled
                                        )
                                        let stamp = try FileStamp.capture(URL(fileURLWithPath: childPath))
                                        let modifiedAt = Date(
                                            timeIntervalSince1970: Double(entry.modifiedSeconds)
                                                + Double(entry.modifiedNanos) / 1_000_000_000.0
                                        )
                                        localItems.append(
                                            ContentItem(
                                                path: childPath,
                                                kind: dirKind,
                                                allocatedBytes: measured.bytes,
                                                modifiedAt: modifiedAt,
                                                isPackage: true,
                                                stamp: stamp
                                            )
                                        )
                                        lastPath = childPath
                                    } catch is CancellationError {
                                        break
                                    } catch {
                                        localContentErrors += 1
                                    }
                                }
                                continue
                            }
                        }

                        let childMatchedTerraform = (name == ".terraform" && matchedKinds.contains(.terraformProviders))
                        nextSubdirs.append(
                            WorkDir(
                                path: childPath,
                                name: name,
                                parentPath: work.path,
                                isSubdir: true,
                                parentMatchedTurboCache: childMatchedTurbo,
                                parentMatchedTerraformProviders: childMatchedTerraform
                            )
                        )

                    case .regularFile:
                        if classifiesContent && entry.name != ".git" {
                            let childPath = pathPrefix + entry.name
                            let kind = ContentKind.classify(path: childPath, name: entry.name, isDirectory: false)
                            let modifiedAt = Date(
                                timeIntervalSince1970: Double(entry.modifiedSeconds)
                                    + Double(entry.modifiedNanos) / 1_000_000_000.0
                            )
                            let stamp = FileStamp(
                                device: entry.device,
                                inode: entry.inode,
                                size: entry.size,
                                modifiedSeconds: entry.modifiedSeconds,
                                modifiedNanos: entry.modifiedNanos,
                                changedSeconds: entry.changedSeconds,
                                changedNanos: entry.changedNanos
                            )
                            localItems.append(
                                ContentItem(
                                    path: childPath,
                                    kind: kind,
                                    allocatedBytes: max(0, entry.allocatedBytes),
                                    modifiedAt: modifiedAt,
                                    isPackage: false,
                                    stamp: stamp
                                )
                            )
                            lastPath = childPath
                        }
                    }
                }

                if isCancelled() {
                    queue.complete(adding: [])
                    queue.wakeAll()
                    break
                }

                queue.complete(adding: nextSubdirs)
                flushItemsIfNeeded(force: false)
            }

            flushItemsIfNeeded(force: true)

            mergeLock.lock()
            if isCancelled() { wasCancelled = true }
            allMarkers.formUnion(localMarkers)
            allRepositories.append(contentsOf: localRepositories)
            totalErrors += localErrors
            mergeLock.unlock()
        }

        if wasCancelled || isCancelled() {
            throw CancellationError()
        }

        return ProjectDiscovery(
            markers: Array(allMarkers),
            errorsSkipped: totalErrors,
            repositoryRoots: allRepositories
        )
    }

    private func projectMarkers(for url: URL, scopeRoot: URL) -> Set<ProjectMarker> {
        let name = url.lastPathComponent
        guard let candidates = Self.markerOrFolderArtifactKinds[name],
              !candidates.isEmpty,
              PathSafety.contains(url, in: scopeRoot),
              !PathSafety.hasSymbolicLink(in: url)
        else { return [] }
        let root = url.deletingLastPathComponent().standardizedFileURL
        let scope = scopeRoot.standardizedFileURL
        var result = Set<ProjectMarker>()
        for kind in candidates {
            guard ArtifactRules.matches(kind, project: root) else { continue }
            result.insert(ProjectMarker(projectURL: root, kind: kind, scopeRoot: scope))
        }
        return result
    }

    /// One marker per allowed child folder of each known tool cache in the home
    /// folder. Missing containers, files and links are skipped. A container that
    /// cannot be read counts as one skipped error and does not stop the others.
    /// Throws only `CancellationError`.
    static func knownContainerMarkers(
        in home: URL,
        isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) throws -> (markers: Set<ProjectMarker>, errorsSkipped: Int) {
        let scope = home.standardizedFileURL
        var markers = Set<ProjectMarker>()
        var errorsSkipped = 0
        for container in ArtifactContainers.all(in: home) {
            if isCancelled() { throw CancellationError() }
            let root = container.url
            guard PathSafety.isDirectory(root) else { continue }
            let listing: FastDirectoryListing
            do {
                listing = try FastFilesystem.listDirectory(atPath: root.path)
            } catch {
                errorsSkipped += 1
                continue
            }
            errorsSkipped += listing.errors
            let prefix = root.path == "/" ? "/" : root.path + "/"
            for entry in listing.entries {
                guard entry.kind == .directory, container.children.allows(entry.name) else { continue }
                markers.insert(
                    ProjectMarker(
                        projectURL: root,
                        kind: container.kind,
                        scopeRoot: scope,
                        artifactURL: URL(fileURLWithPath: prefix + entry.name)
                    )
                )
            }
        }
        return (markers, errorsSkipped)
    }

    private static func lastPathComponent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        let after = path.index(after: slash)
        return after < path.endIndex ? String(path[after...]) : ""
    }

    private static func parentPath(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash > path.startIndex else { return "/" }
        return String(path[..<slash])
    }
}
