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

struct ArtifactRow: View, Equatable {
    let artifact: Artifact
    let largestBytes: Int64
    let isChecked: Bool
    /// A delete runs. The row cannot be checked until it ends.
    let isDeleting: Bool
    /// Hemdiff is deleting this folder.
    let isWorking: Bool
    let canDelete: Bool
    /// The moment the "used … ago" text counts from.
    let now: Date
    /// Receives what the user does with the row. The row does not watch it, so a change
    /// elsewhere in the app does not draw the row again.
    let model: AppModel

    nonisolated static func == (old: ArtifactRow, new: ArtifactRow) -> Bool {
        old.artifact == new.artifact && old.largestBytes == new.largestBytes
            && old.isChecked == new.isChecked && old.isDeleting == new.isDeleting
            && old.isWorking == new.isWorking && old.canDelete == new.canDelete && old.now == new.now
    }

    var body: some View {
        CleanupRow(
            title: artifact.displayName,
            tag: artifact.worktreeName.map { "\($0) worktree" },
            detail: detail,
            bytes: artifact.allocatedBytes,
            largestBytes: largestBytes,
            color: DiskSiftTheme.color(for: artifact.kind.category),
            mark: isChecked ? .on : .off,
            isSelectable: !isDeleting,
            isWorking: isWorking,
            path: artifact.path,
            toggle: { model.toggleSelection(artifact) },
            delete: canDelete ? { model.requestCleanup([artifact]) } : nil
        ) {
            ArtifactIcon(kind: artifact.kind, size: 20)
        }
        .help(artifact.path.abbreviatingHome + "\n" + artifact.kind.consequence)
    }

    private var detail: String {
        let used = artifact.lastUsedAt.map { "used \($0.agoText(asOf: now))" }
        // A cache card already says which tool it is, so its rows only say when they were used.
        if artifact.kind.isKnownContainerArtifact {
            return used.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? artifact.kind.title
        }
        return [artifact.kind.family, used].compactMap { $0 }.joined(separator: " · ")
    }
}

struct WorktreeRow: View, Equatable {
    let worktree: Worktree
    let largestBytes: Int64
    let isChecked: Bool
    /// A delete runs. The row cannot be checked until it ends.
    let isDeleting: Bool
    let canDelete: Bool
    /// The moment the "used … ago" text counts from.
    let now: Date
    /// Receives what the user does with the row. The row does not watch it, so a change
    /// elsewhere in the app does not draw the row again.
    let model: AppModel

    nonisolated static func == (old: WorktreeRow, new: WorktreeRow) -> Bool {
        old.worktree == new.worktree && old.largestBytes == new.largestBytes
            && old.isChecked == new.isChecked && old.isDeleting == new.isDeleting
            && old.canDelete == new.canDelete && old.now == new.now
    }

    var body: some View {
        CleanupRow(
            title: URL(fileURLWithPath: worktree.path).lastPathComponent,
            tag: worktree.branch,
            detail: detail,
            bytes: worktree.allocatedBytes,
            largestBytes: largestBytes,
            color: DiskSiftTheme.amber,
            mark: isChecked ? .on : .off,
            isSelectable: worktree.isRemovable && !isDeleting,
            path: worktree.path,
            toggle: { model.toggleSelection(worktree) },
            delete: worktree.isRemovable && canDelete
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
        var parts = [worktree.isRemovable ? worktree.verdict.summary : "Stays: " + worktree.verdict.summary]
        if worktree.isRemovable, let date = worktree.lastUsedAt { parts.append("used \(date.agoText(asOf: now))") }
        return parts.joined(separator: " · ")
    }
}

/// One kind of leftover in the temp folder, as a row of the Clean Up list.
struct LeftoverRow: View, Equatable {
    let leftover: LeftoverGroup
    let largestBytes: Int64
    let isChecked: Bool
    /// A delete runs. The row cannot be checked until it ends.
    let isDeleting: Bool
    /// The temp folder. Show in Finder opens it.
    let folderPath: String
    /// The moment the "written … ago" text counts from.
    let now: Date
    /// Receives what the user does with the row. The row does not watch it, so a change
    /// elsewhere in the app does not draw the row again.
    let model: AppModel

    nonisolated static func == (old: LeftoverRow, new: LeftoverRow) -> Bool {
        old.leftover == new.leftover && old.largestBytes == new.largestBytes
            && old.isChecked == new.isChecked && old.isDeleting == new.isDeleting
            && old.folderPath == new.folderPath && old.now == new.now
    }

    var body: some View {
        CleanupRow(
            title: leftover.title,
            detail: detail,
            bytes: leftover.allocatedBytes,
            largestBytes: largestBytes,
            color: DiskSiftTheme.color(for: .leftovers),
            mark: isChecked ? .on : .off,
            isSelectable: !isDeleting,
            path: folderPath,
            toggle: { model.toggleSelection(leftover) }
        ) {
            Image(systemName: "tray.full")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(DiskSiftTheme.color(for: .leftovers))
                .frame(width: 20, height: 20)
        }
        .help(leftover.kind.consequence)
    }

    private var detail: String {
        let items = LeftoverText.items(leftover.items)
        guard let newest = leftover.newestWrite else { return items }
        return "\(items) · newest written \(newest.agoText(asOf: now))"
    }
}

enum LeftoverText {
    /// "1 item", "7,068 items".
    static func items(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count.formatted()) items"
    }
}
