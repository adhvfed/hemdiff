import SwiftUI

@main
struct DiskSiftApp: App {
    @StateObject private var model = AppModel()
    @NSApplicationDelegateAdaptor(MenuBarController.self) private var menuBar
    @AppStorage("showsMenuBarExtra") private var showsMenuBarExtra = true

    var body: some Scene {
        Window("Hemdiff", id: "main") {
            RootView()
                .environmentObject(model)
                .background(MenuBarInstaller(controller: menuBar, model: model))
                .background(MainWindowTracker())
                .frame(minWidth: 780, minHeight: 560)
        }
        .defaultSize(width: 1040, height: 720)
        .commands {
            SetupCommands(model: model)
            SectionCommands(model: model)
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .sidebar) {
                Divider()
                Toggle("Show Menu Bar Icon", isOn: $showsMenuBarExtra)
                Button("Free Space Now") {
                    let clickedAt = ClickTime.current
                    Task { await model.freeSpaceNow(clickedAt: clickedAt) }
                }
                .keyboardShortcut(.delete, modifiers: [.command, .shift])
                .disabled(model.immediateCleanup.isEmpty || model.isCleanupBlocked || model.isShowingSetup)
                Button(model.isScanning ? "Stop Scan" : "Scan Again") {
                    model.isScanning ? model.cancelScan() : model.startScan()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!model.isScanning && (model.isCleanupBlocked || model.isReviewingDeletion))
            }
        }

        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}

private struct SetupCommands: Commands {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Run Setup Wizard…") {
                MainWindow.show(using: openWindow)
                model.showSetup()
            }.disabled(model.isReviewingDeletion || model.isCleanupBlocked)
        }
    }
}

/// View menu entries that open each section of the main window: ⌘1, ⌘2 and ⌘3.
private struct SectionCommands: Commands {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(before: .sidebar) {
            ForEach(Array(AppDestination.allCases.enumerated()), id: \.element) { index, item in
                Button(item.title) {
                    MainWindow.show(using: openWindow)
                    model.destination = item
                }
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
            Divider()
        }
    }
}
