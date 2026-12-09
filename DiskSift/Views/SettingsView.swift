import SwiftUI

/// When the menu bar shows the free space as text next to the icon.
enum MenuBarFreeSpace: String, CaseIterable, Identifiable {
    case never
    case whenLow
    case always

    static let defaultsKey = "menuBarFreeSpace"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .never: "Never"
        case .whenLow: "When the disk is getting full"
        case .always: "Always"
        }
    }

    static func current(in defaults: UserDefaults = .standard) -> MenuBarFreeSpace {
        defaults.string(forKey: defaultsKey).flatMap(MenuBarFreeSpace.init) ?? .whenLow
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        TabView {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
            LocationsView()
                .tabItem { Label("Scan Locations", systemImage: "folder") }
        }
        .frame(width: 620, height: 460)
        .tint(DiskSiftTheme.accent)
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @AppStorage("showsMenuBarExtra") private var showsMenuBarExtra = true
    @AppStorage(MenuBarFreeSpace.defaultsKey) private var menuBarFreeSpace = MenuBarFreeSpace.whenLow.rawValue

    var body: some View {
        Form {
            Section {
                Toggle("Scan when Hemdiff opens", isOn: Binding(
                    get: { model.scansAutomatically },
                    set: { model.scansAutomatically = $0 }
                ))
                Text("Hemdiff scans again when its list is older than 15 minutes. You can use the old list while it scans.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Menu bar") {
                Toggle("Show Hemdiff in the menu bar", isOn: $showsMenuBarExtra)
                Picker("Show free space next to the icon", selection: $menuBarFreeSpace) {
                    ForEach(MenuBarFreeSpace.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .disabled(!showsMenuBarExtra)
            }
            Section {
                Button("Run Setup Again…") {
                    MainWindow.show(using: openWindow)
                    model.showSetup()
                }
                .disabled(model.isReviewingDeletion || model.isCleanupBlocked)
            }
        }
        .formStyle(.grouped)
    }
}
