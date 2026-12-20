import AppKit
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var fileReview = FileReviewModel()

    var body: some View {
        NavigationSplitView {
            List(AppDestination.allCases, selection: $model.destination) { item in
                Label(item.title, systemImage: item.icon)
                    .badge(badge(for: item))
                    .tag(item)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack(spacing: 9) {
                    Image("BrandMark").resizable().scaledToFit().frame(width: 26, height: 26)
                    Text("Hemdiff").font(.system(size: 17, weight: .semibold, design: .rounded))
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 12)
                .help(HemdiffBrand.tagline)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { ScanStatus() }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
        } detail: {
            Group {
                switch model.destination ?? .cleanup {
                case .cleanup:
                    CleanupView()
                case .files:
                    FilesView(review: fileReview)
                case .trash:
                    TrashView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                Color(nsColor: .windowBackgroundColor)
                    .ignoresSafeArea()
            }
            // The messages float above the page. A message never takes part in the layout,
            // so a long one cannot change the size of the window.
            .overlay(alignment: .top) { MessageToasts().padding(.top, 8) }
        }
        .onChange(of: model.removedContentPaths) { _, paths in
            let checked = Set(fileReview.checked.keys.filter { file in
                paths.contains { file == $0 || file.hasPrefix($0 + "/") }
            })
            fileReview.removeChecked(checked)
        }
        .onAppear { model.scanIfOutdated() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task {
                await model.reconcileKnownRemovals(visiblePaths: fileReview.items.map(\.path))
                model.scanIfOutdated()
            }
        }
        .sheet(isPresented: $model.isShowingSetup) {
            SetupWizard().environmentObject(model).interactiveDismissDisabled()
        }
        .tint(DiskSiftTheme.accent)
        .buttonStyle(HemdiffButtonStyle())
    }

    private func badge(for item: AppDestination) -> Text? {
        switch item {
        case .cleanup:
            let bytes = model.freeableBytes
            return bytes > 0 ? Text(ByteText.compact(bytes)) : nil
        case .trash:
            return model.trashSnapshot.hasEstimate && model.trashSnapshot.bytes > 0
                ? Text(ByteText.compact(model.trashSnapshot.bytes)) : nil
        case .files:
            return nil
        }
    }
}

/// The foot of the sidebar: when the disk was last checked, and the buttons to check again
/// and to open Settings.
private struct ScanStatus: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            if model.isScanning {
                ProgressView().controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 1) {
                // "Scanned 5 min. ago" counts from the moment it is drawn, so it is drawn every minute.
                TimelineView(.everyMinute) { _ in
                    Text(title).font(.caption.weight(.medium)).lineLimit(1)
                }
                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
            }
            Spacer(minLength: 4)
            Button {
                model.isScanning ? model.cancelScan() : model.startScan()
            } label: {
                Image(systemName: model.isScanning ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .disabled(!model.isScanning && (model.isCleanupBlocked || model.isReviewingDeletion))
            .help(model.isScanning ? "Stop the scan" : "Scan again (⌘R)")
            .accessibilityLabel(model.isScanning ? "Stop the scan" : "Scan again")
            SettingsLink {
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help("Settings and scan locations")
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .overlay(alignment: .top) { Divider() }
    }

    private var title: String {
        if model.isScanning { return "Scanning…" }
        if model.snapshot.finishedAt == .distantPast { return "Not scanned yet" }
        return "Scanned \(model.snapshot.finishedAt.formatted(.relative(presentation: .numeric, unitsStyle: .narrow)))"
    }

    private var detail: String {
        if let progress = model.scanProgress {
            return progress.filesClassified > 0
                ? "\(progress.filesClassified.formatted()) files"
                : "\(progress.artifactsFound.formatted()) folders"
        }
        if model.isScanning { return "Stopping…" }
        let count = model.scanRoots.count
        return count == 0 ? "Projects found by Spotlight" : "\(count) scan \(count == 1 ? "location" : "locations")"
    }
}
