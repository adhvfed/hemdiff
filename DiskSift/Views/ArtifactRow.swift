import AppKit
import SwiftUI

struct ArtifactIcon: View {
    let kind: ArtifactKind
    var size: CGFloat = 24

    var body: some View {
        Group {
            switch kind {
            case .rustTarget:
                Image("RustIcon")
                    .resizable()
                    .renderingMode(.template)
                    .scaledToFit()
            case .nodeModules, .nextBuild, .turboCache:
                Image("NodeIcon")
                    .resizable()
                    .renderingMode(.template)
                    .scaledToFit()
            case .terraformProviders:
                Image(systemName: "shippingbox").font(.system(size: size * 0.8))
            case .pytestCache, .ruffCache, .mypyCache:
                Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: size * 0.8))
            case .mavenTarget, .gradleBuild:
                Image(systemName: "shippingbox.fill").font(.system(size: size * 0.8))
            case .xcodeDerivedData, .swiftBuild:
                Image(systemName: "hammer")
                    .font(.system(size: size * 0.82, weight: .medium))
            case .xcodeDeviceSupport, .simulatorCache:
                Image(systemName: "iphone").font(.system(size: size * 0.8))
            case .appCache, .packageCache:
                Image(systemName: "archivebox").font(.system(size: size * 0.8))
            }
        }
        .foregroundStyle(DiskSiftTheme.color(for: kind))
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The shared shape of a row in the Clean Up list: check box, icon, two lines of text, size.
struct CleanupRow<Icon: View>: View {
    let title: String
    var tag: String?
    let detail: String
    let bytes: Int64
    /// Size of the largest row on screen. The bar is drawn against it.
    let largestBytes: Int64
    let color: Color
    let mark: CheckMark.State
    var isSelectable = true
    var isWorking = false
    let path: String
    let toggle: () -> Void
    var delete: (() -> Void)?
    @ViewBuilder let icon: Icon
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                if isWorking {
                    ProgressView().controlSize(.small)
                } else {
                    CheckMark(state: mark, isEnabled: isSelectable)
                }
            }.frame(width: 16, height: 16)

            icon.opacity(isSelectable ? 1 : 0.45)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if let tag {
                        Text(tag).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                            .foregroundStyle(.secondary)
                            .layoutPriority(-1)
                    }
                }
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            .opacity(isSelectable ? 1 : 0.6)

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } label: {
                    Image(systemName: "magnifyingglass").frame(width: 24, height: 24).contentShape(Rectangle())
                }.help("Show in Finder")
                if let delete {
                    Button(action: delete) {
                        Image(systemName: "trash").frame(width: 24, height: 24).contentShape(Rectangle())
                    }.help("Delete only this folder…")
                }
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).font(.system(size: 12))
            .opacity(hovered ? 1 : 0)
            .accessibilityHidden(!hovered)

            SizeBar(fraction: Double(bytes) / Double(max(1, largestBytes)), color: color)
                .frame(width: 64)
                .opacity(isSelectable ? 1 : 0.4)
            Text(ByteText.compact(bytes))
                .font(.system(size: 13, weight: .medium)).monospacedDigit()
                .foregroundStyle(isSelectable ? .primary : .secondary)
                .frame(width: 78, alignment: .trailing)
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(hovered ? Color.primary.opacity(0.045) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { if isSelectable && !isWorking { toggle() } }
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
            if let delete {
                Divider()
                Button("Delete Only This Folder…", action: delete)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(ByteText.compact(bytes)), \(detail)")
        .accessibilityAddTraits(mark == .on ? [.isSelected] : [])
        .accessibilityAction { if isSelectable { toggle() } }
    }
}

struct ArtifactRow: View {
    @EnvironmentObject private var model: AppModel
    let artifact: Artifact
    let largestBytes: Int64

    var body: some View {
        CleanupRow(
            title: artifact.displayName,
            tag: artifact.worktreeName.map { "\($0) worktree" },
            detail: detail,
            bytes: artifact.allocatedBytes,
            largestBytes: largestBytes,
            color: DiskSiftTheme.color(for: artifact.kind.category),
            mark: model.selectedArtifactIDs.contains(artifact.id) ? .on : .off,
            isSelectable: !model.isDeleting,
            isWorking: model.reclaimingArtifactIDs.contains(artifact.id),
            path: artifact.path,
            toggle: { model.toggleSelection(artifact) },
            delete: model.isCleanupBlocked ? nil : { model.requestCleanup([artifact]) }
        ) {
            ArtifactIcon(kind: artifact.kind, size: 20)
        }
        .help(artifact.path.abbreviatingHome + "\n" + artifact.kind.consequence)
    }

    private var detail: String {
        var parts = [artifact.kind.isKnownContainerArtifact ? artifact.kind.title : artifact.kind.family]
        if let date = artifact.lastUsedAt { parts.append("used \(date.agoText)") }
        return parts.joined(separator: " · ")
    }
}

struct WorktreeRow: View {
    @EnvironmentObject private var model: AppModel
    let worktree: Worktree
    let largestBytes: Int64

    var body: some View {
        CleanupRow(
            title: URL(fileURLWithPath: worktree.path).lastPathComponent,
            tag: worktree.branch,
            detail: detail,
            bytes: worktree.allocatedBytes,
            largestBytes: largestBytes,
            color: DiskSiftTheme.amber,
            mark: model.selectedWorktreeIDs.contains(worktree.id) ? .on : .off,
            isSelectable: worktree.isRemovable && !model.isDeleting,
            path: worktree.path,
            toggle: { model.toggleSelection(worktree) },
            delete: worktree.isRemovable && !model.isCleanupBlocked
                ? { model.requestCleanup([], worktrees: [worktree]) } : nil
        ) {
            Image(systemName: worktree.isRemovable ? "arrow.triangle.branch" : "lock")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(DiskSiftTheme.amber)
                .frame(width: 20, height: 20)
        }
        .help(worktree.path.abbreviatingHome)
    }

    private var detail: String {
        var parts = [worktree.verdict.text]
        if worktree.isRemovable, let date = worktree.lastUsedAt { parts.append("used \(date.agoText)") }
        return parts.joined(separator: " · ")
    }
}

extension WorktreeVerdict {
    /// Why a worktree can go, or why it stays.
    var text: String {
        switch self {
        case .removable(.merged): "Merged into the main branch"
        case .removable(.pushed): "Clean, and every commit is on the remote"
        case .kept(.uncommittedChanges(let count)): "Kept: \(count) uncommitted \(count == 1 ? "change" : "changes")"
        case .kept(.unpushedCommits(let count)): "Kept: \(count) \(count == 1 ? "commit" : "commits") only on this Mac"
        case .kept(.usedRecently): "Kept: used in the last two days"
        case .kept(.locked): "Kept: locked in Git"
        case .kept(.unreadable(let reason)): "Kept: \(reason)"
        }
    }
}
