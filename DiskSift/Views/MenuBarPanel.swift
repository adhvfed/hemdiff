import AppKit
import SwiftUI

/// The panel under the menu bar icon: free space, the Free Space Now button,
/// and the five largest cards of the Clean Up list.
struct MenuBarPanel: View {
    @ObservedObject var disk: DiskSpace
    var openMainWindow: (() -> Void)?
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var model: AppModel

    private var largestGroups: [CleanupGroup] {
        Array(CleanupList.groups(
            artifacts: model.snapshot.artifacts,
            worktrees: model.worktrees.filter(\.isRemovable),
            leftovers: model.leftovers,
            category: nil,
            search: ""
        ).prefix(5))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let run = model.run {
                Divider()
                CleanupRunStatus(run: run)
            } else if let review = model.review, model.isMenuBarCleanupReview {
                Divider()
                CleanupConfirmation(review: review)
            } else {
                cleanupActions
            }
            MessageToasts().padding(.horizontal, -16)
            Divider()
            HStack {
                Button("Open Hemdiff") { showMainWindow() }.keyboardShortcut(.defaultAction)
                Spacer()
                if let progress = model.scanProgress {
                    Text(progress.summary).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                Button(model.isScanning ? "Stop Scan" : "Scan Again") {
                    model.isScanning ? model.cancelScan() : model.startScan()
                }
                .disabled(!model.isScanning && (model.isCleanupBlocked || model.isShowingSetup || model.isReviewingDeletion))
            }
        }
        .padding(18).frame(width: 360).buttonStyle(HemdiffButtonStyle())
        .tint(DiskSiftTheme.accent)
        .onAppear { model.scanIfOutdated() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image("BrandMark").resizable().scaledToFit().frame(width: 20, height: 20)
                Text("Hemdiff").font(.system(size: 13, weight: .semibold, design: .rounded))
                Spacer()
                if model.isBusy { ProgressView().controlSize(.small) }
            }
            if let volume = disk.volume {
                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text(ByteText.compact(volume.availableBytes))
                        .font(.system(size: 30, weight: .bold, design: .rounded)).tracking(-0.6)
                        .monospacedDigit().contentTransition(.numericText())
                        .foregroundStyle(DiskSiftTheme.color(for: disk.pressure))
                    Text(VolumeMonitor.isPretending ? "free (pretend)" : "free").font(.system(size: 15, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
                    Spacer()
                    Text("of \(ByteText.compact(volume.totalBytes))").font(.caption).foregroundStyle(.secondary)
                }
                .animation(disk.changedVisibly ? .snappy : nil, value: volume.availableBytes)
                DiskBar(volume: volume, segments: CleanupCategory.allCases.map {
                    DiskBar.Segment(id: $0.rawValue, bytes: model.freeableBytes($0), color: DiskSiftTheme.color(for: $0))
                }, animatesFreeSpace: disk.changedVisibly)
            }
        }
    }

    @ViewBuilder
    private var cleanupActions: some View {
        if model.isShowingSetup {
            Text("Finish the setup in Hemdiff to start scanning.").font(.caption).foregroundStyle(.secondary)
        } else if model.freeableBytes == 0 {
            Text(model.isScanning ? "Looking for things you can delete…" : "Nothing to clean up right now.")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            let plan = model.immediateCleanup
            if plan.isEmpty {
                Button {
                    model.requestQuickCleanup(navigateToCleanup: false)
                } label: {
                    Text("Free \(ByteText.compact(model.freeableBytes))…").frame(maxWidth: .infinity)
                }
                .buttonStyle(HemdiffButtonStyle(emphasis: .primary))
                .disabled(model.isCleanupBlocked || model.isReviewingDeletion)
                .help("Review everything that can be deleted, then delete it")
            } else {
                FreeSpaceNowButton(plan: plan)
            }
            HStack(spacing: 4) {
                Text("Free Now deletes:").font(.caption).foregroundStyle(.secondary)
                AgeMenu()
            }

            VStack(alignment: .leading, spacing: 2) {
                ForEach(largestGroups) { group in
                    groupRow(group)
                }
            }
        }
    }

    private func groupRow(_ group: CleanupGroup) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(group.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(group.detail).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(group.detail)
            Text(ByteText.compact(group.bytes))
                .font(.system(size: 12.5, weight: .medium)).monospacedDigit().fixedSize()
            Button {
                model.requestCleanup(
                    group.artifacts, worktrees: group.worktrees, leftovers: group.leftovers,
                    navigateToCleanup: false)
            } label: {
                Image(systemName: "trash").frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help("Review and delete what \(group.title) can do without…")
            .accessibilityLabel("Clean up \(group.title)")
            .disabled(model.isCleanupBlocked || model.isReviewingDeletion)
        }
        .padding(.vertical, 3)
    }

    private func showMainWindow() {
        if let openMainWindow { openMainWindow() }
        else { MainWindow.show(using: openWindow) }
    }
}
