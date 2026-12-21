import AppKit
import Combine
import UserNotifications

/// Decides when the "disk is almost full" alert is due: once each time the disk becomes
/// almost full, and at most every ten minutes.
struct DiskAlertSchedule {
    static let pause: TimeInterval = 10 * 60

    private var wasAlmostFull = false
    private var lastAlert = Date.distantPast

    /// Call with every new reading of the disk. `canFree` says whether Free Space Now
    /// has something to delete.
    mutating func isDue(pressure: DiskPressure, canFree: Bool, now: Date = Date()) -> Bool {
        let isAlmostFull = pressure == .critical
        defer { wasAlmostFull = isAlmostFull }
        guard isAlmostFull, !wasAlmostFull, canFree, now.timeIntervalSince(lastAlert) >= Self.pause else {
            return false
        }
        lastAlert = now
        return true
    }
}

/// Posts a notification when the disk becomes almost full. The button on it starts
/// Free Space Now, so the cleanup is one click away without opening Hemdiff first.
@MainActor
final class DiskAlert: NSObject, UNUserNotificationCenterDelegate {
    static let defaultsKey = "alertsWhenDiskIsAlmostFull"
    private static let category = "disk-almost-full"
    private static let freeAction = "free-space-now"

    private let defaults: UserDefaults
    private weak var model: AppModel?
    private var openMainWindow: (() -> Void)?
    private var observations = Set<AnyCancellable>()
    private var schedule = DiskAlertSchedule()
    private var hasAskedForPermission = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) == nil || defaults.bool(forKey: defaultsKey)
    }

    func install(model: AppModel, openMainWindow: @escaping () -> Void) {
        self.model = model
        self.openMainWindow = openMainWindow
        UNUserNotificationCenter.current().delegate = self
        askForPermission()
        model.disk.$volume
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.diskWasRead() }
            .store(in: &observations)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.askForPermission() }
            .store(in: &observations)
    }

    /// macOS asks the user once, the first time the alert is switched on.
    private func askForPermission() {
        guard Self.isEnabled(in: defaults), !hasAskedForPermission else { return }
        hasAskedForPermission = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func diskWasRead() {
        guard let model, let volume = model.volume, Self.isEnabled(in: defaults) else { return }
        // The alert can only be due on an almost full disk. On every other reading the
        // list of folders to delete is not needed, so it is not worked out.
        let plan = model.pressure == .critical ? model.immediateCleanup : ImmediateCleanup(artifacts: [])
        let canFree = !plan.isEmpty && !model.isCleanupBlocked && !model.isShowingSetup
        guard schedule.isDue(pressure: model.pressure, canFree: canFree) else { return }

        let center = UNUserNotificationCenter.current()
        // The button says how much it frees, so the category is registered again each time.
        let free = UNNotificationAction(
            identifier: Self.freeAction,
            title: "Free \(ByteText.compact(plan.expectedBytes)) Now",
            options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.category, actions: [free], intentIdentifiers: [])
        ])
        let content = UNMutableNotificationContent()
        content.title = "The disk is almost full"
        let what = plan.leftovers.isEmpty
            ? "build output and caches"
            : plan.folders.isEmpty ? "leftover temp files" : "build output, caches and leftover temp files"
        content.body = "\(ByteText.compact(volume.availableBytes)) left. "
            + "Hemdiff can free \(ByteText.compact(plan.expectedBytes)) of \(what) now."
        content.sound = .default
        content.categoryIdentifier = Self.category
        center.add(UNNotificationRequest(identifier: Self.category, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        await MainActor.run {
            if action == Self.freeAction {
                let clickedAt = ProcessInfo.processInfo.systemUptime
                Task { await self.model?.freeSpaceNow(clickedAt: clickedAt) }
            } else if action == UNNotificationDefaultActionIdentifier {
                self.openMainWindow?()
            }
        }
    }

    /// Show the alert when Hemdiff itself is the front app too.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
