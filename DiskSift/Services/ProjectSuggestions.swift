import Foundation
import HemdiffCore

struct ProjectSuggestion: Identifiable, Sendable {
    var id: String { url.path }
    let url: URL
    let projectURLs: [URL]
    let worktreeURLs: [URL]
    var projects: Int { projectURLs.count }
    var worktrees: Int { worktreeURLs.count }
    var isWorkspace: Bool { !projectURLs.contains { $0.path == url.path } }
}

struct ProjectSuggestionResult: Sendable {
    let suggestions: [ProjectSuggestion]
    let indexUnavailable: Bool
    let foldersUnavailable: Bool
}

private enum ProjectSearchEvent: Sendable {
    case project(URL, repository: Bool, worktree: Bool)
    case container(URL, children: Set<String>, readable: Bool)
    case refresh
    case indexUnavailable
    case foldersUnavailable
}

struct ProjectSuggestions: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser
    var locator = ProjectLocator()
    static let commonNames = ["Projects", "Developer", "Development", "Code", "src", "Source", "Repos", "Repositories"]
    private static let containerNames: Set<String> = Set(commonNames.map { $0.lowercased() } + [
        "work", "workspace", "workspaces", "dev", "git", "ghq", "clones", "opensource",
        "learning", "research", "experiments", "testing", "clients", "playground", "sandbox",
    ])
    static func isContainerName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return containerNames.contains(lower) || lower.hasSuffix("projects") || lower.hasSuffix("research")
    }

    private static let pruned: Set<String> = [".git", "node_modules", "target", "build", "dist", ".next", ".build", ".turbo", ".terraform", ".venv", "venv", "vendor", ".cache", ".pytest_cache", ".ruff_cache", ".mypy_cache"]
    private static let manifests = Set(ArtifactKind.allCases.flatMap(\.markerNames) + ["go.mod", "requirements.txt", "Gemfile", "CMakeLists.txt", "composer.json"])

    /// Independent sources publish into one stream. Cancellation reaches both the
    /// directory walk and mdfind; all results delivered before stopping are retained.
    func find(onUpdate: @escaping @Sendable (ProjectSuggestionResult) async -> Void = { _ in }) async -> ProjectSuggestionResult {
        let cancelFlag = ScanCancelFlag()
        if Task.isCancelled { cancelFlag.cancel() }
        let isCancelled: @Sendable () -> Bool = { cancelFlag.isCancelled || Task.isCancelled }
        let (stream, continuation) = AsyncStream<ProjectSearchEvent>.makeStream()
        let worker = Task.detached(priority: .userInitiated) {
            let ticker = Task {
                do {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(100))
                        continuation.yield(.refresh)
                    }
                } catch {}
            }
            defer { ticker.cancel() }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? searchFolders(isCancelled: isCancelled) { continuation.yield($0) } }
                group.addTask { try? searchIndex(isCancelled: isCancelled) { continuation.yield($0) } }
            }
            continuation.finish()
        }
        return await withTaskCancellationHandler {
            var collected = CollectedProjects(home: home)
            var lastUpdate: ContinuousClock.Instant?
            var dirty = false
            for await event in stream {
                collected.accept(event)
                if case .refresh = event {} else { dirty = true }
                if dirty && (lastUpdate == nil || lastUpdate!.duration(to: .now) >= .milliseconds(100)) {
                    await onUpdate(collected.result)
                    lastUpdate = .now
                    dirty = false
                }
            }
            cancelFlag.cancel()
            worker.cancel()
            await worker.value
            await onUpdate(collected.result)
            return collected.result
        } onCancel: {
            cancelFlag.cancel()
            worker.cancel()
        }
    }

    // Synchronous entry point for deterministic discovery tests.
    func discover() throws -> ProjectSuggestionResult {
        var collected = CollectedProjects(home: home)
        try searchFolders(isCancelled: { Task.isCancelled }) { collected.accept($0) }
        try searchIndex(isCancelled: { Task.isCancelled }) { collected.accept($0) }
        return collected.result
    }

    func parentOption(for url: URL) -> URL? {
        let parent = url.deletingLastPathComponent().standardizedFileURL
        return allowed(parent) ? parent : nil
    }

    private func allowed(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        let path = standardized.path
        let homePath = home.standardizedFileURL.path
        guard path != homePath,
              !Self.isGoModuleCache(path: path),
              !ProjectLocator.isAutomaticallyExcluded(path: path, homePath: homePath),
              !Self.containsPrunedComponent(path: path),
              PathSafety.isDirectory(standardized)
        else { return false }
        return (try? standardized.resourceValues(forKeys: [.isPackageKey]).isPackage) != true
    }

    private static func isGoModuleCache(path: String) -> Bool {
        path.contains("/pkg/mod/") || path.hasSuffix("/pkg/mod")
    }

    private static func containsPrunedComponent(path: String) -> Bool {
        var cursor = path.startIndex
        while cursor < path.endIndex {
            let nextSlash = path[cursor...].firstIndex(of: "/") ?? path.endIndex
            let component = path[cursor..<nextSlash]
            if !component.isEmpty && pruned.contains(String(component)) {
                return true
            }
            cursor = nextSlash < path.endIndex ? path.index(after: nextSlash) : path.endIndex
        }
        return false
    }

    private func reportProject(
        _ url: URL,
        isCancelled: () -> Bool = { Task.isCancelled },
        report: (ProjectSearchEvent) -> Void
    ) throws -> Bool {
        guard allowed(url) else { return false }
        let repository = GitRepository.at(url)
        let hasMarker: Bool
        if repository != nil {
            hasMarker = true
        } else if let listing = try? FastFilesystem.listDirectory(atPath: url.standardizedFileURL.path) {
            hasMarker = listing.entries.contains { $0.kind == .regularFile && Self.manifests.contains($0.name) }
        } else {
            hasMarker = false
        }
        guard hasMarker else { return false }
        report(.project(url.standardizedFileURL, repository: repository != nil, worktree: repository?.isLinkedWorktree == true))
        if let repository {
            for checkout in (try? repository.registeredWorktrees()) ?? [] {
                if isCancelled() { throw CancellationError() }
                guard allowed(checkout), let linked = GitRepository.at(checkout),
                      linked.commonDirectory.path == repository.commonDirectory.path else { continue }
                report(.project(checkout.standardizedFileURL, repository: true, worktree: linked.isLinkedWorktree))
            }
        }
        return true
    }

    private struct FolderStepResult: Sendable {
        var events: [ProjectSearchEvent] = []
        var nextFolders: [URL] = []
        var cancelled = false
    }

    private func inspectFolder(
        _ folder: URL,
        homePath: String,
        isCancelled: () -> Bool
    ) -> FolderStepResult {
        var result = FolderStepResult()
        if isCancelled() {
            result.cancelled = true
            return result
        }
        let folderPath = folder.standardizedFileURL.path
        let listing: FastDirectoryListing
        do {
            listing = try FastFilesystem.listDirectory(atPath: folderPath)
        } catch {
            result.events.append(.foldersUnavailable)
            return result
        }

        var hasDotGit = false
        var hasHeadFile = false
        var hasObjectsDir = false
        var hasManifest = false
        for entry in listing.entries {
            if entry.name == ".git" && (entry.kind == .directory || entry.kind == .regularFile) {
                hasDotGit = true
            } else if entry.name == "HEAD" && entry.kind == .regularFile {
                hasHeadFile = true
            } else if entry.name == "objects" && entry.kind == .directory {
                hasObjectsDir = true
            }
            if entry.kind == .regularFile && Self.manifests.contains(entry.name) {
                hasManifest = true
            }
        }

        let repository: GitRepository? = (hasDotGit || (hasHeadFile && hasObjectsDir))
            ? GitRepository.at(folder)
            : nil
        if repository != nil || hasManifest {
            result.events.append(.project(folder.standardizedFileURL, repository: repository != nil, worktree: repository?.isLinkedWorktree == true))
            if let repository {
                for checkout in (try? repository.registeredWorktrees()) ?? [] {
                    if isCancelled() {
                        result.cancelled = true
                        return result
                    }
                    guard allowed(checkout), let linked = GitRepository.at(checkout),
                          linked.commonDirectory.path == repository.commonDirectory.path else { continue }
                    result.events.append(.project(checkout.standardizedFileURL, repository: true, worktree: linked.isLinkedWorktree))
                }
            }
            return result
        }

        let failed = listing.errors > 0
        var children = Set<String>()
        let prefix = folderPath == "/" ? "/" : folderPath + "/"

        for entry in listing.entries {
            if isCancelled() {
                result.cancelled = true
                return result
            }
            guard !entry.name.hasPrefix(".") else { continue }
            guard entry.kind == .directory || entry.kind == .symbolicLink else { continue }
            let childPath = prefix + entry.name
            children.insert(childPath)
            guard entry.kind == .directory else { continue }
            guard !Self.pruned.contains(entry.name),
                  !Self.isGoModuleCache(path: childPath),
                  !ProjectLocator.isAutomaticallyExcluded(path: childPath, homePath: homePath),
                  !ContentKind.isPackageDirectory(name: entry.name, hasBundleBit: entry.hasBundleBit)
            else { continue }
            result.nextFolders.append(URL(fileURLWithPath: childPath, isDirectory: true))
        }

        if failed { result.events.append(.foldersUnavailable) }
        result.events.append(.container(folder, children: children, readable: !failed))
        return result
    }

    private func searchFolders(
        isCancelled: @escaping @Sendable () -> Bool,
        report: (ProjectSearchEvent) -> Void
    ) throws {
        let homeStandardized = home.standardizedFileURL
        let homePath = homeStandardized.path
        let roots: [URL]
        do {
            guard PathSafety.isDirectory(homeStandardized) else {
                report(.foldersUnavailable)
                return
            }
            let listing = try FastFilesystem.listDirectory(atPath: homePath)
            let prefix = homePath == "/" ? "/" : homePath + "/"
            var found: [URL] = []
            for entry in listing.entries {
                guard !entry.name.hasPrefix("."), entry.kind == .directory else { continue }
                let childPath = prefix + entry.name
                guard !Self.pruned.contains(entry.name),
                      !Self.isGoModuleCache(path: childPath),
                      !ProjectLocator.isAutomaticallyExcluded(path: childPath, homePath: homePath),
                      !ContentKind.isPackageDirectory(name: entry.name, hasBundleBit: entry.hasBundleBit)
                else { continue }
                found.append(URL(fileURLWithPath: childPath, isDirectory: true))
            }
            roots = found.sorted {
                let left = Self.isContainerName($0.lastPathComponent)
                let right = Self.isContainerName($1.lastPathComponent)
                return left != right ? left : $0.path < $1.path
            }
        } catch {
            report(.foldersUnavailable)
            return
        }

        // Breadth first: inspect every shallow folder before exploring deeper.
        // A recognized project already covers everything below it in the real scan.
        let cores = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
        var level = roots
        while !level.isEmpty {
            if isCancelled() { throw CancellationError() }
            var next: [URL] = []

            if level.count <= 2 {
                for folder in level {
                    if isCancelled() { throw CancellationError() }
                    let step = inspectFolder(folder, homePath: homePath, isCancelled: isCancelled)
                    if step.cancelled { throw CancellationError() }
                    for event in step.events { report(event) }
                    next.append(contentsOf: step.nextFolders)
                }
            } else {
                let results = UnsafeMutableBufferPointer<FolderStepResult?>.allocate(capacity: level.count)
                results.initialize(repeating: nil)
                defer {
                    results.deinitialize()
                    results.deallocate()
                }
                let lock = NSLock()
                var nextIdx = 0
                let currentLevel = level
                let workers = min(cores, currentLevel.count)
                DispatchQueue.concurrentPerform(iterations: workers) { _ in
                    while true {
                        if isCancelled() { return }
                        lock.lock()
                        let idx = nextIdx
                        if idx >= currentLevel.count {
                            lock.unlock()
                            return
                        }
                        nextIdx += 1
                        lock.unlock()
                        results[idx] = inspectFolder(currentLevel[idx], homePath: homePath, isCancelled: isCancelled)
                    }
                }
                if isCancelled() { throw CancellationError() }
                for idx in currentLevel.indices {
                    guard let step = results[idx] else { continue }
                    if step.cancelled { throw CancellationError() }
                    for event in step.events { report(event) }
                    next.append(contentsOf: step.nextFolders)
                }
            }
            level = next
        }
    }

    private func searchIndex(
        isCancelled: @escaping @Sendable () -> Bool,
        report: (ProjectSearchEvent) -> Void
    ) throws {
        do {
            var seen = Set<URL>()
            for path in try locator.indexedPaths(home) {
                if isCancelled() { throw CancellationError() }
                var folder = URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL
                // Spotlight can return .git/HEAD as well as the .git directory.
                if folder.lastPathComponent == ".git" { folder.deleteLastPathComponent() }
                guard seen.insert(folder).inserted else { continue }
                _ = try reportProject(folder, isCancelled: isCancelled, report: report)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { report(.indexUnavailable) }
    }
}

private struct CollectedProjects {
    let home: URL
    var containers: [URL: (children: Set<String>, readable: Bool)] = [:]
    var projects = Set<URL>()
    var repositories = Set<URL>()
    var worktrees = Set<URL>()
    var indexUnavailable = false
    var foldersUnavailable = false

    mutating func accept(_ event: ProjectSearchEvent) {
        switch event {
        case let .project(url, repository, worktree):
            let directory = URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true)
            projects.insert(directory)
            if repository { repositories.insert(directory) }
            if worktree { worktrees.insert(directory) }
        case let .container(url, children, readable):
            containers[url.standardizedFileURL] = (children, readable)
        case .refresh: break
        case .indexUnavailable: indexUnavailable = true
        case .foldersUnavailable: foldersUnavailable = true
        }
    }

    /// Remove nested modules without repeated URL canonicalization or pairwise scans.
    private func outermost(_ urls: Set<URL>) -> [URL] {
        let paths = Set(urls.map(\.path))
        return urls.filter { url in
            var parent = (url.path as NSString).deletingLastPathComponent
            while parent != "/" && !parent.isEmpty {
                if paths.contains(parent) { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return true
        }
    }

    var result: ProjectSuggestionResult {
        // Build ancestor evidence once per snapshot, proportional to project depth.
        // Do not compare every discovered folder with every project.
        let homePath = home.standardizedFileURL.path
        let outerProjects = outermost(projects)
        var projectsByContainer: [String: [URL]] = [:]
        var branchesByContainer: [String: Set<String>] = [:]
        var repositoriesByContainer: [String: Int] = [:]
        func ancestors(of path: String, visit: (String, String) -> Void) {
            var branch = path
            var parent = (path as NSString).deletingLastPathComponent
            while parent.hasPrefix(homePath + "/") {
                visit(parent, branch)
                branch = parent
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        for project in outerProjects {
            ancestors(of: project.path) { parent, branch in
                projectsByContainer[parent, default: []].append(project)
                branchesByContainer[parent, default: []].insert(branch)
            }
        }
        for repository in outermost(repositories) {
            ancestors(of: repository.path) { parent, _ in
                repositoriesByContainer[parent, default: 0] += 1
            }
        }
        var workspaces: [String: URL] = [:]
        for (url, evidence) in containers {
            let path = url.path
            guard evidence.readable, let found = projectsByContainer[path], !found.isEmpty else { continue }
            let branches = branchesByContainer[path, default: []].intersection(evidence.children).count
            let coverage = Double(branches) / Double(max(1, evidence.children.count))
            let isHomeChild = (path as NSString).deletingLastPathComponent == homePath
            let namedWorkspace = ProjectSuggestions.isContainerName(url.lastPathComponent)
            let repositoryCluster = repositoriesByContainer[path, default: 0] >= 2
            let mostlyProjects = coverage >= 0.5 && (isHomeChild || found.count >= 2)
            if namedWorkspace || repositoryCluster || mostlyProjects { workspaces[path] = url }
        }
        var grouped: [URL: [URL]] = [:]
        for project in outerProjects {
            var root = project
            // Ancestors are visited nearest first; the shallowest supported root wins.
            ancestors(of: project.path) { parent, _ in
                if let workspace = workspaces[parent] { root = workspace }
            }
            grouped[root, default: []].append(project)
        }
        let suggestions = grouped.map { root, found in
            ProjectSuggestion(url: root, projectURLs: found.sorted { $0.path < $1.path },
                              worktreeURLs: worktrees.filter { $0.path == root.path || $0.path.hasPrefix(root.path + "/") })
        }.sorted { $0.url.path < $1.url.path }
        return ProjectSuggestionResult(suggestions: suggestions, indexUnavailable: indexUnavailable, foldersUnavailable: foldersUnavailable)
    }
}
