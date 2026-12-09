import Foundation

/// One card in the Clean Up list: a project, a set of caches, or the worktrees of a repository.
struct CleanupGroup: Identifiable, Equatable {
    let id: String
    let title: String
    /// The line under the title. A path for a project, a short description otherwise.
    let detail: String
    var artifacts: [Artifact] = []
    /// Worktrees that are safe to remove.
    var worktrees: [Worktree] = []
    /// Worktrees that stay, each with the reason. They are shown but cannot be checked.
    var keptWorktrees: [Worktree] = []

    var bytes: Int64 {
        artifacts.reduce(0) { $0 + $1.allocatedBytes } + worktrees.reduce(0) { $0 + $1.allocatedBytes }
    }

    var count: Int { artifacts.count + worktrees.count }
}

enum CleanupList {
    /// The cards for the Clean Up list, largest first.
    /// `category` nil shows everything. `search` matches any part of a path.
    static func groups(
        artifacts: [Artifact],
        worktrees: [Worktree],
        category: CleanupCategory?,
        search: String,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [CleanupGroup] {
        var groups: [String: CleanupGroup] = [:]
        let containers = Dictionary(
            ArtifactContainers.all(in: home).map { ($0.url.path, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for artifact in artifacts
        where (category == nil || artifact.kind.category == category) && matches(artifact.path, search) {
            let id: String
            if artifact.kind.isKnownContainerArtifact {
                // One card per tool: "Xcode DerivedData", "Cargo registry", "App caches".
                let parent = artifact.url.deletingLastPathComponent().standardizedFileURL.path
                let label = containers[parent]?.label ?? artifact.kind.title
                id = "tool:" + label
                if groups[id] == nil {
                    groups[id] = CleanupGroup(id: id, title: label, detail: parent.abbreviatingHome)
                }
            } else {
                id = "project:" + (artifact.repositoryCommonPath ?? artifact.projectPath)
                if groups[id] == nil { groups[id] = CleanupGroup(id: id, title: "", detail: "") }
            }
            groups[id]?.artifacts.append(artifact)
        }

        if category == nil || category == .worktrees {
            for worktree in worktrees where matches(worktree.path, search) {
                let id = "worktrees:" + worktree.repositoryPath
                if groups[id] == nil {
                    groups[id] = CleanupGroup(
                        id: id,
                        title: worktree.repositoryName,
                        detail: "Git worktrees of " + worktree.repositoryPath.abbreviatingHome
                    )
                }
                if worktree.isRemovable {
                    groups[id]?.worktrees.append(worktree)
                } else {
                    groups[id]?.keptWorktrees.append(worktree)
                }
            }
        }

        return groups.values
            .filter { $0.count > 0 || category == .worktrees }
            .map(finished)
            .sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }

    private static func matches(_ path: String, _ search: String) -> Bool {
        search.isEmpty || path.localizedStandardContains(search)
    }

    /// Sorts the rows and gives a project card its name and path.
    private static func finished(_ group: CleanupGroup) -> CleanupGroup {
        var sorted = CleanupGroup(
            id: group.id,
            title: group.title,
            detail: group.detail,
            artifacts: group.artifacts.sorted { $0.allocatedBytes > $1.allocatedBytes },
            worktrees: group.worktrees.sorted { $0.allocatedBytes > $1.allocatedBytes },
            keptWorktrees: group.keptWorktrees.sorted { $0.allocatedBytes > $1.allocatedBytes }
        )
        guard group.id.hasPrefix("project:") else { return sorted }
        let root = projectRoot(group.artifacts)
        sorted = CleanupGroup(
            id: group.id,
            title: URL(fileURLWithPath: root).lastPathComponent,
            detail: root.abbreviatingHome,
            artifacts: sorted.artifacts
        )
        return sorted
    }

    /// The folder a project card stands for. With several worktrees, this is the main checkout.
    static func projectRoot(_ artifacts: [Artifact]) -> String {
        GitRepository.preferredRootPath(artifacts.compactMap(\.repositoryRootPath))
            ?? artifacts.map(\.projectPath).min()
            ?? ""
    }
}

extension Worktree {
    var isRemovable: Bool { verdict.isRemovable }
}

extension Artifact {
    /// The last time something wrote to the folder. Build tools do that on every build.
    var lastUsedAt: Date? { modifiedAt ?? createdAt }

    /// The folder as the user knows it: its path inside the checkout it belongs to.
    var displayName: String {
        guard !kind.isKnownContainerArtifact else { return URL(fileURLWithPath: path).lastPathComponent }
        let root = repositoryRootPath ?? projectPath
        guard path.hasPrefix(root + "/") else { return kind.folderName }
        return String(path.dropFirst(root.count + 1))
    }
}

extension String {
    var abbreviatingHome: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard hasPrefix(home) else { return self }
        return "~" + dropFirst(home.count)
    }
}
