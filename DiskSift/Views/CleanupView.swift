import SwiftUI

/// The home screen: how full the disk is, and everything that can be deleted to fix it.
struct CleanupView: View {
    @EnvironmentObject private var model: AppModel
    @State private var category: CleanupCategory?
    @State private var search = ""
    @State private var collapsed = Set<String>()
    @State private var showsKept = Set<String>()

    /// Build output and caches old enough for the age chosen in the age scale.
    private var shownArtifacts: [Artifact] {
        let age = model.minimumAge
        return model.snapshot.artifacts.filter { ImmediateCleanup.isOldEnough($0, for: age) }
    }

    private var groups: [CleanupGroup] {
        CleanupList.groups(
            artifacts: shownArtifacts,
            worktrees: model.worktrees,
            category: category,
            search: search
        )
    }

    var body: some View {
        let groups = groups
        let largest = groups.lazy
            .flatMap { $0.artifacts.map(\.allocatedBytes) + $0.worktrees.map(\.allocatedBytes) }
            .max() ?? 1

        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                DiskHeader()
                if !model.snapshot.artifacts.isEmpty { AgeScale() }
                if hasAnything {
                    HStack(spacing: 10) {
                        CategoryChips(category: $category)
                        Spacer(minLength: 8)
                        selectMenu(groups)
                    }
                }
            }
            .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 14)

            if !hasAnything {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(groups) { group in
                            CleanupGroupCard(
                                group: group,
                                largestBytes: largest,
                                isCollapsed: collapsed.contains(group.id),
                                showsKept: showsKept.contains(group.id) || group.count == 0,
                                toggleCollapsed: { collapsed.formSymmetricDifference([group.id]) },
                                toggleKept: { showsKept.formSymmetricDifference([group.id]) }
                            )
                        }
                        newerFoldersNote
                        if groups.isEmpty, hiddenByAge.isEmpty {
                            ReviewEmptyState(
                                title: search.isEmpty ? "Nothing in this category" : "No folder matches “\(search)”",
                                detail: search.isEmpty ? "Choose All to see everything that can be deleted."
                                    : "The filter looks at the whole path.",
                                icon: "magnifyingglass",
                                fillsSpace: false
                            ).padding(.top, 40)
                        }
                    }
                    .padding(.horizontal, 24).padding(.bottom, 20)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { CleanupBar() }
        .searchable(text: $search, placement: .toolbar, prompt: "Filter folders")
        .navigationTitle("Clean Up")
        .onDisappear {
            if !model.isMenuBarCleanupReview { model.cancelCleanupReview() }
        }
    }

    /// Folders the age scale keeps out of the list, because something wrote to them too recently.
    private var hiddenByAge: [Artifact] {
        let age = model.minimumAge
        return model.snapshot.artifacts.filter { !ImmediateCleanup.isOldEnough($0, for: age) }
    }

    @ViewBuilder
    private var newerFoldersNote: some View {
        let hidden = hiddenByAge
        if !hidden.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "clock").foregroundStyle(.secondary)
                let bytes = ByteText.compact(hidden.reduce(0) { $0 + $1.allocatedBytes })
                Text(hidden.count == 1
                    ? "1 folder (\(bytes)) is not shown. Something wrote to it less than \(AgeText.long(model.minimumAge)) ago."
                    : "\(hidden.count) folders (\(bytes)) are not shown. Something wrote to them less than \(AgeText.long(model.minimumAge)) ago.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Show Any Age") { model.minimumAge = 0 }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(DiskSiftTheme.card, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var hasAnything: Bool {
        !model.snapshot.artifacts.isEmpty || !model.worktrees.isEmpty
    }

    @ViewBuilder
    private var emptyState: some View {
        if model.isScanning || model.isInspectingWorktrees {
            VStack(spacing: 12) {
                ProgressView()
                Text("Looking for things you can delete…").font(.callout).foregroundStyle(.secondary)
                if let progress = model.scanProgress {
                    Text(progress.summary).font(.caption).foregroundStyle(.tertiary).monospacedDigit()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 4) {
                ReviewEmptyState(
                    title: "Nothing left to clean up",
                    detail: "There is no build output, cache or stale worktree in the folders Hemdiff checks. Large files are the next place to look.",
                    icon: "checkmark",
                    fillsSpace: false
                )
                HStack {
                    Button("Scan Again") { model.startScan() }
                    Button("Show Large Files") { model.destination = .files }
                        .buttonStyle(HemdiffButtonStyle(emphasis: .primary))
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func selectMenu(_ groups: [CleanupGroup]) -> some View {
        Menu {
            Button("Everything Shown") { select(groups) { _ in true } }
            Divider()
            Button("Not Used for 2 Weeks") { select(groups, olderThan: 14) }
            Button("Not Used for 3 Months") { select(groups, olderThan: 90) }
            Button("Larger Than 1 GB") { select(groups) { $0 >= 1_000_000_000 } }
            Divider()
            Button("Nothing") { model.deselectAll() }
        } label: {
            Label("Check", systemImage: "checklist")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.isDeleting)
        .help("Check folders by age or size")
    }

    private func select(_ groups: [CleanupGroup], bySize include: (Int64) -> Bool) {
        model.select(groups.flatMap(\.artifacts).filter { include($0.allocatedBytes) })
        model.select(groups.flatMap(\.worktrees).filter { include($0.allocatedBytes) })
    }

    /// Checks what has not been written to for the given number of days.
    /// A folder without a known date is left alone.
    private func select(_ groups: [CleanupGroup], olderThan days: Double) {
        let limit = Date().addingTimeInterval(-days * 24 * 60 * 60)
        model.select(groups.flatMap(\.artifacts).filter { $0.lastUsedAt.map { $0 < limit } ?? false })
        model.select(groups.flatMap(\.worktrees).filter { $0.lastUsedAt.map { $0 < limit } ?? false })
    }
}

// MARK: - Disk header

/// The free space in large type, with a bar that shows what fills the rest of the disk.
struct DiskHeader: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let volume = model.volume {
                HStack(alignment: .lastTextBaseline, spacing: 8) {
                    Text(ByteText.compact(volume.availableBytes))
                        .font(.system(size: 40, weight: .bold, design: .rounded)).tracking(-1)
                        .monospacedDigit().contentTransition(.numericText())
                        .foregroundStyle(DiskSiftTheme.color(for: model.pressure))
                        .lineLimit(1).fixedSize()
                    Text(VolumeMonitor.isPretending ? "free (pretend)" : "free").font(.system(size: 20, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    Text("\(ByteText.compact(volume.usedBytes)) used of \(ByteText.compact(volume.totalBytes))")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                .animation(.snappy, value: volume.availableBytes)
                DiskBar(volume: volume, segments: segments)
                HStack(spacing: 12) {
                    Text(advice).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 8)
                }
            } else {
                Text("Checking the disk…").font(.title2).foregroundStyle(.secondary)
            }
        }
    }

    private var segments: [DiskBar.Segment] {
        var result = CleanupCategory.allCases.map {
            DiskBar.Segment(id: $0.rawValue, bytes: model.freeableBytes($0), color: DiskSiftTheme.color(for: $0))
        }
        if model.trashSnapshot.hasEstimate {
            result.append(DiskBar.Segment(id: "trash", bytes: model.trashSnapshot.bytes, color: DiskSiftTheme.rust))
        }
        return result
    }

    private var advice: String {
        let freeable = model.freeableBytes
        let prefix = switch model.pressure {
        case .critical: "The disk is almost full. "
        case .low: "The disk is getting full. "
        case .fine: ""
        }
        if freeable > 0 {
            return prefix + "\(ByteText.compact(freeable)) can be deleted without losing work."
        }
        if model.isScanning || model.isInspectingWorktrees {
            return prefix + "Looking for things you can delete…"
        }
        return prefix.isEmpty ? "Nothing to clean up right now." : prefix + "Large Files is the next place to look."
    }
}

/// The disk as one bar: space that cannot be freed, then each thing that can, then free space.
struct DiskBar: View {
    struct Segment: Identifiable, Equatable {
        let id: String
        let bytes: Int64
        let color: Color
    }

    let volume: VolumeSnapshot
    let segments: [Segment]

    var body: some View {
        GeometryReader { proxy in
            let total = Double(max(1, volume.totalBytes))
            let freeable = segments.reduce(Int64(0)) { $0 + $1.bytes }
            let other = max(0, volume.usedBytes - freeable)
            HStack(spacing: 1.5) {
                piece(DiskSiftTheme.otherUsed, Double(other) / total, proxy.size.width)
                ForEach(segments.filter { $0.bytes > 0 }) { segment in
                    piece(segment.color, Double(segment.bytes) / total, proxy.size.width)
                }
                Rectangle().fill(DiskSiftTheme.track)
            }
            .clipShape(Capsule())
            .animation(.snappy, value: segments)
            .animation(.snappy, value: volume.availableBytes)
        }
        .frame(height: 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Int(volume.usedFraction * 100)) percent of the disk is used")
    }

    private func piece(_ color: Color, _ fraction: Double, _ width: CGFloat) -> some View {
        Rectangle().fill(color).frame(width: max(0, width * min(1, fraction)))
    }
}

// MARK: - Category chips

/// The legend of the disk bar. Each chip also filters the list to its category.
struct CategoryChips: View {
    @EnvironmentObject private var model: AppModel
    @Binding var category: CleanupCategory?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip(nil, title: "All", bytes: model.freeableBytes, color: nil)
                ForEach(CleanupCategory.allCases) { item in
                    let bytes = model.freeableBytes(item)
                    if bytes > 0 || category == item || (item == .worktrees && !model.worktrees.isEmpty) {
                        chip(item, title: item.title, bytes: bytes, color: DiskSiftTheme.color(for: item))
                    }
                }
                if model.isInspectingWorktrees {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Checking worktrees…").font(.caption).foregroundStyle(.secondary)
                    }.padding(.leading, 6)
                }
            }
        }
    }

    private func chip(_ value: CleanupCategory?, title: String, bytes: Int64, color: Color?) -> some View {
        let selected = category == value
        return Button { category = value } label: {
            HStack(spacing: 6) {
                if let color { Circle().fill(color).frame(width: 8, height: 8) }
                Text(title).font(.system(size: 12.5, weight: .medium))
                Text(ByteText.compact(bytes)).font(.system(size: 12.5)).monospacedDigit()
                    .foregroundStyle(selected ? Color.primary.opacity(0.75) : Color.secondary)
            }
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(selected ? Color.primary.opacity(0.12) : Color.primary.opacity(0.045), in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? Color.primary.opacity(0.22) : Color.clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

// MARK: - Group card

struct CleanupGroupCard: View {
    @EnvironmentObject private var model: AppModel
    let group: CleanupGroup
    let largestBytes: Int64
    let isCollapsed: Bool
    let showsKept: Bool
    let toggleCollapsed: () -> Void
    let toggleKept: () -> Void

    private var mark: CheckMark.State {
        let artifacts = Set(group.artifacts.map(\.id))
        let worktrees = Set(group.worktrees.map(\.id))
        let checked = artifacts.intersection(model.selectedArtifactIDs).count
            + worktrees.intersection(model.selectedWorktreeIDs).count
        if checked == 0 { return .off }
        return checked == group.count ? .on : .some
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !isCollapsed {
                ForEach(group.artifacts) { artifact in
                    Divider().padding(.leading, 42).opacity(0.5)
                    ArtifactRow(artifact: artifact, largestBytes: largestBytes)
                }
                ForEach(group.worktrees) { worktree in
                    Divider().padding(.leading, 42).opacity(0.5)
                    WorktreeRow(worktree: worktree, largestBytes: largestBytes)
                }
                if !group.keptWorktrees.isEmpty {
                    Divider().padding(.leading, 42).opacity(0.5)
                    if showsKept {
                        ForEach(group.keptWorktrees) { worktree in
                            WorktreeRow(worktree: worktree, largestBytes: largestBytes)
                        }
                    }
                    if group.count > 0 {
                        Button(action: toggleKept) {
                            Text(showsKept ? "Hide the worktrees that stay"
                                 : "\(group.keptWorktrees.count) more \(group.keptWorktrees.count == 1 ? "worktree stays" : "worktrees stay"), in use or with unsaved work")
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 42).padding(.vertical, 7).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
        .background(DiskSiftTheme.card, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DiskSiftTheme.hairline, lineWidth: 1))
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button(action: toggleGroup) {
                CheckMark(state: mark, isEnabled: group.count > 0 && !model.isDeleting)
            }
            .buttonStyle(.plain)
            .disabled(group.count == 0 || model.isDeleting)
            .accessibilityLabel("Check everything in \(group.title)")

            VStack(alignment: .leading, spacing: 1) {
                Text(group.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text(group.detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if group.count > 1 {
                Text("\(group.count) folders").font(.caption).foregroundStyle(.secondary)
            }
            Text(ByteText.compact(group.bytes))
                .font(.system(size: 14, weight: .semibold)).monospacedDigit()
                .frame(minWidth: 78, alignment: .trailing)
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .bold)).foregroundStyle(.tertiary)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .frame(width: 12)
        }
        .padding(.leading, 14).padding(.trailing, 12).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggleCollapsed)
        .accessibilityAddTraits(.isHeader)
    }

    private func toggleGroup() {
        if mark == .on {
            model.deselect(group.artifacts)
            model.deselect(group.worktrees)
        } else {
            model.select(group.artifacts)
            model.select(group.worktrees)
        }
    }
}
