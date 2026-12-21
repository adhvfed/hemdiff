import SwiftUI

/// The home screen: how full the disk is, and everything that can be deleted to fix it.
struct CleanupView: View {
    @EnvironmentObject private var model: AppModel
    @State private var category: CleanupCategory?
    @State private var search = ""
    @State private var collapsed = Set<String>()
    @State private var showsKept = Set<String>()

    /// Space between two cards in the list.
    private static let cardSpacing: CGFloat = 10

    var body: some View {
        // The page is drawn again at the start of every minute. An age on it, such as
        // "used 2 days ago", then stays right while nothing else changes.
        TimelineView(.everyMinute) { minute in
            page(now: minute.date)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { CleanupBar() }
        .searchable(text: $search, placement: .toolbar, prompt: "Filter folders")
        .navigationTitle("Clean Up")
        .onDisappear {
            if !model.isMenuBarCleanupReview { model.cancelCleanupReview() }
        }
    }

    private func page(now: Date) -> some View {
        let age = model.minimumAge
        // Build output and caches old enough for the age chosen in the age scale.
        let shown = model.snapshot.artifacts.filter { ImmediateCleanup.isOldEnough($0, for: age, now: now) }
        // Folders the age scale keeps out of the list, because something wrote to them too recently.
        let hidden = model.snapshot.artifacts.filter { !ImmediateCleanup.isOldEnough($0, for: age, now: now) }
        let groups = CleanupList.groups(
            artifacts: shown, worktrees: model.worktrees, leftovers: model.leftovers,
            category: category, search: search)
        let lines = CleanupList.lines(for: groups, collapsed: collapsed, showingKept: showsKept)
        let largest = groups.lazy
            .flatMap {
                $0.artifacts.map(\.allocatedBytes) + $0.worktrees.map(\.allocatedBytes)
                    + $0.leftovers.map(\.allocatedBytes)
            }
            .max() ?? 1

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                DiskHeader(disk: model.disk)
                if !model.snapshot.artifacts.isEmpty { AgeScale(now: now) }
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
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(lines) { line in
                            content(of: line, largestBytes: largest, now: now)
                                .modifier(CardPiece(isTop: line.isHeader, isBottom: line.endsCard, hasDivider: line.hasDivider))
                                .padding(.top, line.isHeader && line.id != lines.first?.id ? Self.cardSpacing : 0)
                        }
                        newerFoldersNote(hidden)
                            .padding(.top, lines.isEmpty ? 0 : Self.cardSpacing)
                        if groups.isEmpty, hidden.isEmpty {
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
    }

    /// What one line of the list shows. Each row receives its own data as plain values,
    /// so it is only drawn again when one of them changes.
    @ViewBuilder
    private func content(of line: CleanupLine, largestBytes: Int64, now: Date) -> some View {
        switch line.content {
        case .header(let group):
            CleanupCardHeader(
                group: group,
                mark: mark(of: group),
                isCollapsed: collapsed.contains(group.id),
                isDeleting: model.isDeleting,
                model: model,
                toggleCollapsed: { collapsed.formSymmetricDifference([group.id]) }
            ).equatable()
        case .artifact(let artifact):
            ArtifactRow(
                artifact: artifact,
                largestBytes: largestBytes,
                isChecked: model.selectedArtifactIDs.contains(artifact.id),
                isDeleting: model.isDeleting,
                isWorking: model.reclaimingArtifactIDs.contains(artifact.id),
                canDelete: !model.isCleanupBlocked,
                now: now,
                model: model
            ).equatable()
        case .worktree(let worktree):
            WorktreeRow(
                worktree: worktree,
                largestBytes: largestBytes,
                isChecked: model.selectedWorktreeIDs.contains(worktree.id),
                isDeleting: model.isDeleting,
                canDelete: !model.isCleanupBlocked,
                now: now,
                model: model
            ).equatable()
        case .leftover(let leftover):
            LeftoverRow(
                leftover: leftover,
                largestBytes: largestBytes,
                isChecked: model.selectedLeftoverKinds.contains(leftover.kind),
                isDeleting: model.isDeleting,
                folderPath: model.tempFolderPath ?? "",
                now: now,
                model: model
            ).equatable()
        case .keptToggle(let groupID, let count, let isShowing):
            Button { showsKept.formSymmetricDifference([groupID]) } label: {
                Text(isShowing ? "Hide the worktrees that stay"
                     : "\(count) more \(count == 1 ? "worktree stays" : "worktrees stay"), in use or with unsaved work")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 42).padding(.vertical, 7).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    /// The check box in the head of a card: on when every row of the card is checked.
    private func mark(of group: CleanupGroup) -> CheckMark.State {
        let checked = group.artifacts.lazy.filter { model.selectedArtifactIDs.contains($0.id) }.count
            + group.worktrees.lazy.filter { model.selectedWorktreeIDs.contains($0.id) }.count
            + group.leftovers.lazy.filter { model.selectedLeftoverKinds.contains($0.kind) }.count
        if checked == 0 { return .off }
        return checked == group.count ? .on : .some
    }

    @ViewBuilder
    private func newerFoldersNote(_ hidden: [Artifact]) -> some View {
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
        !model.snapshot.artifacts.isEmpty || !model.worktrees.isEmpty || !model.leftovers.isEmpty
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
        model.select(groups.flatMap(\.leftovers).filter { include($0.allocatedBytes) })
    }

    /// Checks what has not been written to for the given number of days.
    /// A folder without a known date is left alone. So is a kind of leftover with one
    /// newer file in it.
    private func select(_ groups: [CleanupGroup], olderThan days: Double) {
        let limit = Date().addingTimeInterval(-days * 24 * 60 * 60)
        model.select(groups.flatMap(\.artifacts).filter { $0.lastUsedAt.map { $0 < limit } ?? false })
        model.select(groups.flatMap(\.worktrees).filter { $0.lastUsedAt.map { $0 < limit } ?? false })
        model.select(groups.flatMap(\.leftovers).filter { $0.newestWrite.map { $0 < limit } ?? false })
    }
}

// MARK: - Disk header

/// The free space in large type, with a bar that shows what fills the rest of the disk.
struct DiskHeader: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var disk: DiskSpace
    @Environment(\.controlActiveState) private var windowState

    /// The number rolls and the bar moves for a change that can be seen, while Hemdiff is
    /// the active app. Behind another app nobody watches, and on a disk that a build
    /// writes to, the animation would play several times a minute.
    private var animatesFreeSpace: Bool { disk.changedVisibly && windowState != .inactive }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let volume = disk.volume {
                HStack(alignment: .lastTextBaseline, spacing: 8) {
                    Text(ByteText.compact(volume.availableBytes))
                        .font(.system(size: 40, weight: .bold, design: .rounded)).tracking(-1)
                        .monospacedDigit().contentTransition(.numericText())
                        .foregroundStyle(DiskSiftTheme.color(for: disk.pressure))
                        .lineLimit(1).fixedSize()
                    Text(VolumeMonitor.isPretending ? "free (pretend)" : "free").font(.system(size: 20, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    Text("\(ByteText.compact(volume.usedBytes)) used of \(ByteText.compact(volume.totalBytes))")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                .animation(animatesFreeSpace ? .snappy : nil, value: volume.availableBytes)
                DiskBar(volume: volume, segments: segments, animatesFreeSpace: animatesFreeSpace)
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
        let prefix = switch disk.pressure {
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
    /// False for a change of the free space that is too small to see the bar move.
    var animatesFreeSpace = true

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
            .animation(animatesFreeSpace ? .snappy : nil, value: volume.availableBytes)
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

// MARK: - Card

/// The head of a card in the Clean Up list.
struct CleanupCardHeader: View, Equatable {
    let group: CleanupGroup
    let mark: CheckMark.State
    let isCollapsed: Bool
    /// A delete runs. The check box does nothing until it ends.
    let isDeleting: Bool
    /// Receives what the user does with the head. The head does not watch it, so a change
    /// elsewhere in the app does not draw the head again.
    let model: AppModel
    let toggleCollapsed: () -> Void

    nonisolated static func == (old: CleanupCardHeader, new: CleanupCardHeader) -> Bool {
        old.group == new.group && old.mark == new.mark
            && old.isCollapsed == new.isCollapsed && old.isDeleting == new.isDeleting
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: toggleGroup) {
                CheckMark(state: mark, isEnabled: group.count > 0 && !isDeleting)
            }
            .buttonStyle(.plain)
            .disabled(group.count == 0 || isDeleting)
            .accessibilityLabel("Check everything in \(group.title)")

            VStack(alignment: .leading, spacing: 1) {
                Text(group.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text(group.detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if !group.leftovers.isEmpty {
                Text(LeftoverText.items(group.leftovers.items)).font(.caption).foregroundStyle(.secondary)
            } else if group.count > 1 {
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
            model.deselect(group.leftovers)
        } else {
            model.select(group.artifacts)
            model.select(group.worktrees)
            model.select(group.leftovers)
        }
    }
}

/// Draws one line of the list as a piece of its card: the card's background, and the part
/// of the card's outline that runs along this line.
struct CardPiece: ViewModifier {
    /// The line is the top of its card, so its upper corners are round.
    let isTop: Bool
    /// The line is the bottom of its card, so its lower corners are round.
    let isBottom: Bool
    /// A thin line above the content sets it apart from the row before it.
    let hasDivider: Bool

    private static let cornerRadius: CGFloat = 10

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            if hasDivider { Divider().padding(.leading, 42).opacity(0.5) }
            content
        }
        .background(DiskSiftTheme.card)
        .overlay {
            // The outline of a whole card. Where the card goes on above or below this line,
            // the outline reaches past the line, and only its two sides show.
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .strokeBorder(DiskSiftTheme.hairline, lineWidth: 1)
                .padding(.top, isTop ? 0 : -2 * Self.cornerRadius)
                .padding(.bottom, isBottom ? 0 : -2 * Self.cornerRadius)
        }
        .clipShape(UnevenRoundedRectangle(
            topLeadingRadius: isTop ? Self.cornerRadius : 0,
            bottomLeadingRadius: isBottom ? Self.cornerRadius : 0,
            bottomTrailingRadius: isBottom ? Self.cornerRadius : 0,
            topTrailingRadius: isTop ? Self.cornerRadius : 0
        ))
    }
}
