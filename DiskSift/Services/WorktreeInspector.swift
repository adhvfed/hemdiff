import Darwin
import Foundation

/// A linked Git worktree, its size, and whether it is safe to remove.
struct Worktree: Identifiable, Hashable, Codable, Sendable {
    var id: String { path }
    /// Root of the linked worktree.
    let path: String
    /// Root of the main checkout, or the bare repository.
    let repositoryPath: String
    let repositoryName: String
    /// The checked-out branch, or nil when HEAD is detached.
    let branch: String?
    let allocatedBytes: Int64
    let lastUsedAt: Date?
    let verdict: WorktreeVerdict
}

enum WorktreeVerdict: Hashable, Codable, Sendable {
    case removable(RemovableReason)
    case kept(KeptReason)

    var isRemovable: Bool {
        if case .removable = self { return true }
        return false
    }

    var summary: String {
        switch self {
        case .removable(let reason): reason.summary
        case .kept(let reason): reason.summary
        }
    }
}

enum RemovableReason: String, Codable, Sendable {
    /// HEAD is part of the default branch.
    case merged
    /// Every commit of HEAD is on a remote-tracking branch.
    case pushed

    var summary: String {
        switch self {
        case .merged: "Merged into the default branch"
        case .pushed: "All commits are pushed"
        }
    }
}

enum KeptReason: Hashable, Codable, Sendable {
    /// Changed, deleted or untracked files. Ignored files do not count.
    case uncommittedChanges(Int)
    /// Commits that are on no remote-tracking branch and not in the default branch.
    case unpushedCommits(Int)
    case usedRecently
    /// Someone ran `git worktree lock` on it.
    case locked
    /// A running program has its working folder inside the worktree.
    case inUse
    /// Files that Git ignores and that no build or install creates again, such as `.env`.
    /// Removing the worktree would delete the only copy. Paths are relative to the worktree.
    case ignoredFiles([String])
    /// Files marked assume-unchanged or skip-worktree. `git status` does not report their changes.
    case hiddenFromStatus
    /// Git failed or did not answer in time.
    case unreadable(String)

    var summary: String {
        switch self {
        case .uncommittedChanges(let count):
            count == 1 ? "1 file with uncommitted changes" : "\(count) files with uncommitted changes"
        case .unpushedCommits(let count):
            count == 1 ? "1 commit is not pushed" : "\(count) commits are not pushed"
        case .usedRecently: "Used in the last 2 days"
        case .locked: "Locked with git worktree lock"
        case .inUse: "A running program is working in it"
        case .ignoredFiles(let paths):
            "Has files Git ignores: " + paths.prefix(2).joined(separator: ", ")
                + (paths.count > 2 ? " and \(paths.count - 2) more" : "")
        case .hiddenFromStatus: "Has files that git status is told to skip"
        case .unreadable(let message): "Git could not read it: \(message)"
        }
    }
}

enum WorktreeRemovalError: Error, Hashable, Sendable {
    /// A fresh check right before removal says to keep it.
    case kept(KeptReason)
    /// The folder is no longer a linked worktree of the same repository.
    case notFound
    /// `git worktree remove` refused or failed. Carries Git's message.
    case gitFailed(String)

    var summary: String {
        switch self {
        case .kept(let reason): reason.summary
        case .notFound: "It is no longer a Git worktree"
        case .gitFailed(let message): message
        }
    }
}

/// Finds linked Git worktrees, decides which are safe to remove, and removes them with Git.
///
/// A worktree is removable only when it is clean, its commits are in the default
/// branch or on a remote, no running program works in it, and every ignored file
/// in it can be created again. Removal always goes through `git worktree remove`
/// without `--force`, so Git refuses a worktree that has changes or is locked.
struct WorktreeInspector: Sendable {
    static let defaultRecencyWindow: TimeInterval = 48 * 60 * 60

    /// A worktree used more recently than this is kept, because someone may be working in it.
    var recencyWindow: TimeInterval
    var now: @Sendable () -> Date
    var gitTimeout: Duration
    var concurrentInspections = 4
    /// The working folder of every running program, as real paths.
    var workingFolders: @Sendable () -> [String] = RunningPrograms.workingFolders

    init(
        recencyWindow: TimeInterval = WorktreeInspector.defaultRecencyWindow,
        now: @escaping @Sendable () -> Date = { Date() },
        gitTimeout: Duration = GitCommand.defaultTimeout
    ) {
        self.recencyWindow = recencyWindow
        self.now = now
        self.gitTimeout = gitTimeout
    }

    // MARK: Listing

    /// Lists the linked worktrees of every repository found from `seeds`, sorted by path.
    ///
    /// A seed is a checkout, or a folder whose children or grandchildren are checkouts.
    func worktrees(seeds: [URL]) async -> [Worktree] {
        let found = Self.linkedWorktrees(of: Self.repositories(in: seeds))
        let foldersInUse = workingFolders()
        return await withTaskGroup(of: Worktree?.self) { group in
            var results: [Worktree] = []
            var pending = found.makeIterator()
            for _ in 0..<concurrentInspections {
                guard let next = pending.next() else { break }
                group.addTask { await inspect(next, foldersInUse: foldersInUse) }
            }
            while let result = await group.next() {
                if let result { results.append(result) }
                if Task.isCancelled { group.cancelAll(); continue }
                if let next = pending.next() { group.addTask { await inspect(next, foldersInUse: foldersInUse) } }
            }
            return results.sorted { $0.path < $1.path }
        }
    }

    /// Inspects one folder. Returns nil when it is not a linked worktree.
    func worktree(at path: String) async -> Worktree? {
        guard let repository = GitRepository.at(URL(fileURLWithPath: path)), repository.isLinkedWorktree else { return nil }
        return await inspect(repository, foldersInUse: workingFolders())
    }

    static func repositories(in seeds: [URL]) -> [GitRepository] {
        var byCommonDirectory: [String: GitRepository] = [:]
        func add(_ repository: GitRepository) {
            byCommonDirectory[repository.commonDirectory.path] = byCommonDirectory[repository.commonDirectory.path] ?? repository
        }
        for seed in seeds {
            if Task.isCancelled { break }
            if let repository = GitRepository.at(seed) { add(repository); continue }
            for child in subfolders(of: seed) {
                if let repository = GitRepository.at(child) { add(repository); continue }
                for grandchild in subfolders(of: child) {
                    if let repository = GitRepository.at(grandchild) { add(repository) }
                }
            }
        }
        return byCommonDirectory.keys.sorted().compactMap { byCommonDirectory[$0] }
    }

    /// The linked worktrees registered in each repository. The main checkout and missing folders are left out.
    static func linkedWorktrees(of repositories: [GitRepository]) -> [GitRepository] {
        var seen = Set<String>()
        var result: [GitRepository] = []
        for repository in repositories {
            guard let registered = try? repository.registeredWorktrees() else { continue }
            for root in registered {
                guard let linked = GitRepository.at(root),
                      linked.isLinkedWorktree,
                      linked.commonDirectory.path == repository.commonDirectory.path,
                      seen.insert(linked.root.path).inserted else { continue }
                result.append(linked)
            }
        }
        return result
    }

    private static func subfolders(of folder: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let children = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return [] }
        return children.filter { child in
            guard let values = try? child.resourceValues(forKeys: Set(keys)) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true && child.lastPathComponent != ".git"
        }
    }

    // MARK: Inspection

    private func inspect(_ linked: GitRepository, foldersInUse: [String]) async -> Worktree {
        let repositoryRoot = linked.commonDirectory.lastPathComponent == ".git"
            ? linked.commonDirectory.deletingLastPathComponent()
            : linked.commonDirectory
        let lastUsedAt = Self.lastUsed(linked)
        let bytes = (try? FastFilesystem.measureDirectory(atPath: linked.root.path, maxThreads: 2, cancelled: { Task.isCancelled }))?.bytes ?? 0
        return Worktree(
            path: linked.root.path,
            repositoryPath: repositoryRoot.path,
            repositoryName: repositoryRoot.lastPathComponent,
            branch: Self.branch(linked),
            allocatedBytes: bytes,
            lastUsedAt: lastUsedAt,
            verdict: await verdict(
                linked,
                // A bare repository has no main checkout.
                mainCheckout: linked.commonDirectory.lastPathComponent == ".git" ? repositoryRoot : nil,
                lastUsedAt: lastUsedAt,
                foldersInUse: foldersInUse))
    }

    /// Applies the rules in order. Any Git failure keeps the worktree.
    private func verdict(
        _ linked: GitRepository,
        mainCheckout: URL?,
        lastUsedAt: Date?,
        foldersInUse: [String]
    ) async -> WorktreeVerdict {
        if FileManager.default.fileExists(atPath: linked.directory.appendingPathComponent("locked").path) {
            return .kept(.locked)
        }
        let realRoot = Self.realPath(linked.root.path)
        if foldersInUse.contains(where: { PathSafety.contains(path: $0, in: realRoot) }) {
            return .kept(.inUse)
        }
        if let lastUsedAt, now().timeIntervalSince(lastUsedAt) < recencyWindow {
            return .kept(.usedRecently)
        }
        let root = linked.root.path
        do {
            let status = try await git(
                ["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignored", "--no-renames"], in: root)
            let entries = status.standardOutput.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            let ignoredPrefix = "!! "
            let changes = entries.filter { !$0.hasPrefix(ignoredPrefix) }.count
            if changes > 0 { return .kept(.uncommittedChanges(changes)) }
            let onlyHere = entries
                .filter { $0.hasPrefix(ignoredPrefix) }
                .map { String($0.dropFirst(ignoredPrefix.count)) }
                .filter { !RecreatedFiles.includes($0) && !Self.isCopy($0, in: linked.root, of: mainCheckout) }
                .sorted()
            if !onlyHere.isEmpty { return .kept(.ignoredFiles(onlyHere)) }

            let defaultRefs = try await defaultBranchRefs(in: root)
            let containing = try await git(["for-each-ref", "--contains", "HEAD", "--format=%(refname)", "refs/remotes"] + defaultRefs, in: root)
            let refs = Set(containing.text.split(separator: "\n").map(String.init))
            let reason: RemovableReason? = !refs.isDisjoint(with: defaultRefs) ? .merged
                : refs.contains(where: { $0.hasPrefix("refs/remotes/") }) ? .pushed : nil
            if let reason {
                return try await hasFilesHiddenFromStatus(in: root) ? .kept(.hiddenFromStatus) : .removable(reason)
            }

            let unpushed = try await git(["rev-list", "--count", "HEAD", "--not", "--remotes"] + defaultRefs, in: root)
            guard let count = Int(unpushed.text.trimmingCharacters(in: .whitespacesAndNewlines)), count > 0 else {
                return .kept(.unreadable("Could not count unpushed commits"))
            }
            return .kept(.unpushedCommits(count))
        } catch let failure as GitFailure {
            return .kept(.unreadable(failure.message))
        } catch GitCommandError.timedOut {
            return .kept(.unreadable("Git did not answer within \(gitTimeout.components.seconds) seconds"))
        } catch is CancellationError {
            return .kept(.unreadable("Cancelled"))
        } catch {
            return .kept(.unreadable("\(error)"))
        }
    }

    /// The refs of the default branch that exist: `refs/remotes/origin/<name>` and `refs/heads/<name>`.
    ///
    /// The name comes from `refs/remotes/origin/HEAD`, then `main`, then `master`.
    private func defaultBranchRefs(in root: String) async throws -> [String] {
        var names: [String] = []
        let originHead = try await GitCommand.run(["symbolic-ref", "-q", "refs/remotes/origin/HEAD"], in: root, timeout: gitTimeout)
        let originPrefix = "refs/remotes/origin/"
        let target = originHead.text.trimmingCharacters(in: .newlines)
        if originHead.status == 0, target.hasPrefix(originPrefix) {
            names.append(String(target.dropFirst(originPrefix.count)))
        }
        names += ["main", "master"]
        let candidates = names.flatMap { [originPrefix + $0, "refs/heads/" + $0] }
        let listed = try await git(["for-each-ref", "--format=%(refname)"] + candidates, in: root)
        // for-each-ref also matches refs below a pattern, such as refs/heads/main/x. Keep exact names only.
        let existing = Set(listed.text.split(separator: "\n").map(String.init))
        for name in names {
            let refs = [originPrefix + name, "refs/heads/" + name].filter(existing.contains)
            if !refs.isEmpty { return refs }
        }
        return []
    }

    /// `git ls-files -v` marks assume-unchanged files with a lowercase letter and
    /// skip-worktree files with `S`.
    private func hasFilesHiddenFromStatus(in root: String) async throws -> Bool {
        let listed = try await git(["ls-files", "-v"], in: root)
        let lowercase = UInt8(ascii: "a")...UInt8(ascii: "z")
        return listed.standardOutput.split(separator: UInt8(ascii: "\n")).contains { line in
            guard let flag = line.first else { return false }
            return flag == UInt8(ascii: "S") || lowercase.contains(flag)
        }
    }

    /// True when the ignored file also sits in the main checkout with the same content,
    /// as a worktree setup script leaves it after copying `.env`.
    private static func isCopy(_ relativePath: String, in root: URL, of mainCheckout: URL?) -> Bool {
        guard let mainCheckout, !relativePath.hasSuffix("/") else { return false }
        let here = root.appendingPathComponent(relativePath).path
        let there = mainCheckout.appendingPathComponent(relativePath).path
        let manager = FileManager.default
        guard let attributes = try? manager.attributesOfItem(atPath: here),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int, size <= largestComparedFile else { return false }
        return manager.contentsEqual(atPath: here, andPath: there)
    }

    private static let largestComparedFile = 1_024 * 1_024

    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func git(_ arguments: [String], in directory: String) async throws -> GitOutput {
        let output = try await GitCommand.run(arguments, in: directory, timeout: gitTimeout)
        guard output.status == 0 else { throw GitFailure(message: output.errorMessage) }
        return output
    }

    /// The newest modification time of the files Git touches when someone works in the worktree.
    private static func lastUsed(_ linked: GitRepository) -> Date? {
        let files = [
            linked.directory.appendingPathComponent("index"),
            linked.directory.appendingPathComponent("HEAD"),
            linked.directory.appendingPathComponent("logs/HEAD"),
            linked.root,
        ]
        return files.compactMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }.max()
    }

    private static func branch(_ linked: GitRepository) -> String? {
        guard let head = PathSafety.textFile(linked.directory.appendingPathComponent("HEAD")) else { return nil }
        let prefix = "ref: refs/heads/"
        guard head.hasPrefix(prefix) else { return nil }
        return String(head.dropFirst(prefix.count)).trimmingCharacters(in: .newlines)
    }

    // MARK: Removal

    /// Checks the worktree again, then removes it with `git worktree remove`. Returns the bytes freed.
    ///
    /// The branch and the main checkout stay. Once Git starts, removal runs to the end even
    /// when the calling task is cancelled, so a worktree is never left half deleted.
    func remove(_ worktree: Worktree) async -> Result<Int64, WorktreeRemovalError> {
        guard let fresh = await self.worktree(at: worktree.path), fresh.repositoryPath == worktree.repositoryPath else {
            return .failure(.notFound)
        }
        if case .kept(let reason) = fresh.verdict { return .failure(.kept(reason)) }
        let repositoryPath = fresh.repositoryPath
        let path = fresh.path
        let removal = Task.detached {
            try await GitCommand.run(["worktree", "remove", path], in: repositoryPath, timeout: .seconds(30 * 60))
        }
        do {
            let output = try await removal.value
            guard output.status == 0 else { return .failure(.gitFailed(output.errorMessage)) }
            return .success(fresh.allocatedBytes)
        } catch GitCommandError.timedOut {
            return .failure(.gitFailed("git worktree remove did not finish within 30 minutes"))
        } catch {
            return .failure(.gitFailed("\(error)"))
        }
    }
}

private struct GitFailure: Error {
    let message: String
}

/// Ignored files and folders that a build, an install or a test run creates again.
enum RecreatedFiles {
    static let names: Set<String> = [
        "node_modules", "target", "dist", "build", "out", "coverage", "logs", "tmp",
        ".next", ".turbo", ".build", ".cache", ".gradle", ".terraform", ".venv", "venv",
        ".pytest_cache", ".ruff_cache", ".mypy_cache", "__pycache__", "DerivedData", "Pods",
        ".vite", ".parcel-cache", ".svelte-kit", ".nuxt", ".output", ".angular", ".expo", ".dart_tool",
        "test-results", "playwright-report", ".eslintcache", ".DS_Store", "next-env.d.ts",
    ]
    static let suffixes = [".tsbuildinfo", ".log", ".pyc"]

    /// `path` is relative, as `git status` prints it. A folder ends with a slash.
    static func includes(_ path: String) -> Bool {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let name = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        return names.contains(name) || suffixes.contains(where: name.hasSuffix)
    }
}

enum RunningPrograms {
    /// The working folder of every running program this user may inspect.
    static func workingFolders() -> [String] {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        var folders = Set<String>()
        for pid in pids.prefix(max(0, count)) where pid > 0 {
            var info = proc_vnodepathinfo()
            let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { continue }
            let folder = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            if !folder.isEmpty, folder != "/" { folders.insert(folder) }
        }
        return Array(folders)
    }
}
