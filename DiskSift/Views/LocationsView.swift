import AppKit
import SwiftUI

struct LocationsView: View {
    @State private var findsProjects = false
    @EnvironmentObject private var model: AppModel

    @State private var search = ""
    private var roots: [URL] {
        model.scanRoots.filter { search.isEmpty || $0.path.localizedStandardContains(search) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                Text("Hemdiff finds projects, Git worktrees and Xcode builds on its own. Add a folder here to also look for large files in it.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { findsProjects = true } label: { Label("Find Projects", systemImage: "sparkle.magnifyingglass") }
                Button { chooseFolder() } label: { Label("Add Folder…", systemImage: "plus") }
                    .buttonStyle(HemdiffButtonStyle(emphasis: .primary))
            }
            HStack {
                ReviewSearchField(placeholder: "Filter locations", text: $search)
                Text("\(model.scanRoots.count) folders").font(.callout).foregroundStyle(.secondary).fixedSize()
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(roots, id: \.path) { root in
                        HStack(spacing: 14) {
                            Image(systemName: "folder.fill").foregroundStyle(DiskSiftTheme.accent).frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(root.lastPathComponent.isEmpty ? root.path : root.lastPathComponent).font(.callout.weight(.semibold))
                                Text(root.path.abbreviatingHome).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Button { NSWorkspace.shared.open(root) } label: { Image(systemName: "arrow.up.right") }
                                .help("Open in Finder").accessibilityLabel("Open \(root.lastPathComponent) in Finder")
                            Button { model.removeScanRoot(root) } label: { Image(systemName: "minus") }
                                .help("Stop scanning this folder; files are kept")
                                .accessibilityLabel("Remove \(root.lastPathComponent) from scan locations")
                        }.padding(.horizontal, 14).padding(.vertical, 8)
                        Divider().padding(.leading, 50)
                    }
                    if roots.isEmpty {
                        ReviewEmptyState(title: search.isEmpty ? "Add your folders" : "No matching locations",
                                         detail: search.isEmpty ? "Find projects automatically or add any folder, including Downloads." : "Try another folder name.", icon: "folder", fillsSpace: false)
                    }
                }.background(DiskSiftTheme.card, in: RoundedRectangle(cornerRadius: 10))
            }
        }.padding(20)
        .buttonStyle(HemdiffButtonStyle())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 24) {
                if model.snapshot.finishedAt != .distantPast {
                    diagnostic("Last scan", value: scanDuration)
                    diagnostic("Files measured", value: model.snapshot.content.count.formatted())
                    if model.snapshot.errorsSkipped > 0 { diagnostic("Skipped", value: model.snapshot.errorsSkipped.formatted()) }
                }
                Spacer()
                Button(model.isScanning ? "Stop Scan" : "Scan Again") {
                    model.isScanning ? model.cancelScan() : model.startScan()
                }.buttonStyle(HemdiffButtonStyle())
                    .disabled(!model.isScanning && model.isCleanupBlocked)
            }.padding(.horizontal, 20).padding(.vertical, 12).background(.bar)
                .overlay(alignment: .top) { Divider() }
        }
        .sheet(isPresented: $findsProjects) { FindProjectsView().environmentObject(model) }
    }

    private var scanDuration: String {
        let seconds = model.snapshot.finishedAt.timeIntervalSince(model.snapshot.startedAt)
        return Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated))
    }

    private func diagnostic(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body.weight(.semibold))
                .monospacedDigit()
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder to scan"
        panel.prompt = "Add Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            model.addScanRoot(url)
        }
    }
}
