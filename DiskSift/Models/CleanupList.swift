import Foundation

/// One card in the Clean Up list: a project, a set of caches, the worktrees of a repository,
/// or the leftovers in the temp folder.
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
    /// Leftovers in the temp folder, one entry for each kind.
    var leftovers: [LeftoverGroup] = []

    var bytes: Int64 {
        artifacts.reduce(0) { $0 + $1.allocatedBytes } + worktrees.reduce(0) { $0 + $1.allocatedBytes }
            + leftovers.bytes
    }

    /// The rows that can be checked.
    var count: Int { artifacts.count + worktrees.count + leftovers.count }
}

/// One line of the Clean Up list: the head of a card, or one row inside it.
///
/// The list is drawn line by line. A card with hundreds of folders then only builds
/// the rows that are on screen.
struct CleanupLine: Identifiable, Equatable {
    enum Content: Equatable {
        /// The head of a card: the title, the size and the check box for all of its rows.
        case header(CleanupGroup)
        case artifact(Artifact)
        case worktree(Worktree)
        case leftover(LeftoverGroup)
        /// The button that shows or hides the worktrees that stay.
        case keptToggle(groupID: String, count: Int, isShowing: Bool)
    }

    let id: String
    let content: Content
    /// A thin line is drawn above this line, to set it apart from the row before it.
    var hasDivider = false
    /// This is the bottom line of its card.
    var endsCard = false

    var isHeader: Bool {
        if case .header = content { return true }
        return false
    }
}

enum CleanupList {
    /// The cards as lines, in the order they are drawn.
    /// `collapsed` holds the cards that only show their head. `showingKept` holds the cards
    /// that list the worktrees that stay. A card with nothing to remove always lists them.
    static func lines(
        for groups: [CleanupGroup],
        collapsed: Set<CleanupGroup.ID>,
        showingKept: Set<CleanupGroup.ID>
    ) -> [CleanupLine] {
        var lines: [CleanupLine] = []
        for group in groups {
            lines.append(CleanupLine(id: "header:" + group.id, content: .header(group)))
            if !collapsed.contains(group.id) {
                for artifact in group.artifacts {
                    lines.append(CleanupLine(id: "artifact:" + artifact.id, content: .artifact(artifact), hasDivider: true))
                }
                for worktree in group.worktrees {
                    lines.append(CleanupLine(id: "worktree:" + worktree.id, content: .worktree(worktree), hasDivider: true))
                }
                for leftover in group.leftovers {
                    lines.append(CleanupLine(
                        id: "leftover:" + leftover.kind.rawValue, content: .leftover(leftover), hasDivider: true))
                }
                if !group.keptWorktrees.isEmpty {
                    let firstKept = lines.count
                    let isShowing = showingKept.contains(group.id) || group.count == 0
                    if isShowing {
                        for worktree in group.keptWorktrees {
                            lines.append(CleanupLine(id: "worktree:" + worktree.id, content: .worktree(worktree)))
                        }
                    }
                    if group.count > 0 {
                        lines.append(CleanupLine(
                            id: "kept:" + group.id,
                            content: .keptToggle(groupID: group.id, count: group.keptWorktrees.count, isShowing: isShowing)
                        ))
                    }
                    lines[firstKept].hasDivider = true
                }
            }
            lines[lines.count - 1].endsCard = true
        }
        return lines
    }

    /// The cards for the Clean Up list, largest first.
    /// `category` nil shows everything. `search` matches any part of a path, and the title
    /// of a kind of leftover.
    static func groups(
        artifacts: [Artifact],
        worktrees: [Worktree],
        leftovers: [LeftoverGroup] = [],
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

        if category == nil || category == .leftovers {
            let title = "Leftovers in the temp folder"
            let matching = leftovers.filter { matches(title + " " + $0.title, search) }
            if !matching.isEmpty {
                groups["leftovers"] = CleanupGroup(
                    id: "leftovers", title: title, detail: "Temp files of programs that have exited",
                    leftovers: matching)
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
            keptWorktrees: group.keptWorktrees.sorted { $0.allocatedBytes > $1.allocatedBytes },
            leftovers: group.leftovers.sorted { $0.allocatedBytes > $1.allocatedBytes }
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
