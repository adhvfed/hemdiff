import AppKit
import SwiftUI

enum DiskSiftTheme {
    /// The teal of the app icon. It marks the main action and everything that is checked.
    static let accent = dynamic(light: NSColor(red: 0.04, green: 0.49, blue: 0.46, alpha: 1),
                                dark: NSColor(red: 0.27, green: 0.80, blue: 0.73, alpha: 1))
    static let rust = Color(red: 0.91, green: 0.34, blue: 0.20)
    static let violet = Color(red: 0.50, green: 0.44, blue: 0.90)
    static let amber = Color(red: 0.92, green: 0.62, blue: 0.14)
    static let danger = dynamic(light: NSColor(red: 0.78, green: 0.18, blue: 0.14, alpha: 1),
                                dark: NSColor(red: 1.0, green: 0.42, blue: 0.36, alpha: 1))
    /// Space that is in use and that Hemdiff cannot free.
    static let otherUsed = Color.primary.opacity(0.30)
    static let track = Color.primary.opacity(0.08)
    static let card = Color.primary.opacity(0.04)
    static let hairline = Color.primary.opacity(0.09)

    static func color(for kind: ArtifactKind) -> Color {
        switch kind {
        case .rustTarget: rust
        case .nodeModules, .nextBuild, .turboCache: accent
        case .xcodeDerivedData, .swiftBuild, .xcodeDeviceSupport, .simulatorCache: violet
        case .appCache, .packageCache: .gray
        case .terraformProviders: .blue
        case .pytestCache, .ruffCache, .mypyCache: .yellow
        case .mavenTarget, .gradleBuild: .orange
        }
    }

    static func color(for category: CleanupCategory) -> Color {
        switch category {
        case .buildOutput: accent
        case .caches: violet
        case .worktrees: amber
        }
    }

    static func color(for pressure: DiskPressure) -> Color {
        switch pressure {
        case .fine: .primary
        case .low: amber
        case .critical: danger
        }
    }

    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }
}

/// One look for every button in the app. The main action of a screen is `primary`.
/// An action that cannot be undone is `destructive`.
struct HemdiffButtonStyle: ButtonStyle {
    enum Emphasis { case secondary, primary, destructive }
    var emphasis: Emphasis = .secondary
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let prominent = emphasis != .secondary
        let fill: Color = switch emphasis {
        case .secondary: Color.primary.opacity(scheme == .dark ? 0.09 : 0.055)
        case .primary: Color(red: 0.04, green: 0.46, blue: 0.44)
        case .destructive: Color(red: 0.76, green: 0.20, blue: 0.15)
        }
        configuration.label
            .font(.system(size: 13, weight: prominent ? .semibold : .medium))
            .lineLimit(1)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .background {
                RoundedRectangle(cornerRadius: 8).fill(fill)
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.white.opacity(configuration.isPressed ? 0 : hovered && enabled ? 0.10 : 0))
            }
            .opacity(enabled ? (configuration.isPressed ? 0.78 : 1) : 0.4)
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .onHover { hovered = $0 }
    }
}

/// A check box that can also show "some of the folders inside are checked".
struct CheckMark: View {
    enum State { case off, some, on }
    let state: State
    var tint: Color = DiskSiftTheme.accent
    var isEnabled = true

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4.5)
                .fill(state == .off ? Color.clear : tint)
            RoundedRectangle(cornerRadius: 4.5)
                .strokeBorder(state == .off ? Color.primary.opacity(isEnabled ? 0.32 : 0.14) : Color.clear, lineWidth: 1.2)
            switch state {
            case .on: Image(systemName: "checkmark").font(.system(size: 9.5, weight: .heavy)).foregroundStyle(.white)
            case .some: Capsule().fill(.white).frame(width: 8, height: 2)
            case .off: EmptyView()
            }
        }
        .frame(width: 16, height: 16)
        .contentShape(Rectangle().inset(by: -6))
    }
}

/// A thin bar that shows how large a row is next to the largest row on screen.
struct SizeBar: View {
    let fraction: Double
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(DiskSiftTheme.track)
                Capsule().fill(color.opacity(0.85))
                    .frame(width: max(3, proxy.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

struct StatusMessage: View {
    let text: String
    let systemImage: String
    let tint: Color

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.callout)
            .foregroundStyle(tint)
            .lineLimit(3)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct ReviewEmptyState: View {
    let title: String
    let detail: String
    let icon: String
    var fillsSpace = true
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 28, weight: .light))
                .foregroundStyle(DiskSiftTheme.accent)
                .frame(width: 64, height: 64)
                .background(DiskSiftTheme.accent.opacity(0.10), in: Circle())
                .padding(.bottom, 4)
            Text(title).font(.system(size: 19, weight: .semibold, design: .rounded))
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }.frame(maxWidth: .infinity, maxHeight: fillsSpace ? .infinity : nil).padding(24)
    }
}

/// The page title used at the top of every section of the main window.
struct PageTitle: View {
    let title: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).font(.system(size: 24, weight: .bold, design: .rounded)).tracking(-0.4)
            if let detail {
                Text(detail).font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
        }
    }
}

/// The name and its expansion belong together wherever the brand is shown.
enum HemdiffBrand {
    static let tagline = "Help, my disk is f*cking full."
}

extension Date {
    /// "3 weeks ago", or "today" for anything in the last day.
    var agoText: String {
        let seconds = Date().timeIntervalSince(self)
        if seconds < 24 * 60 * 60 { return "today" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: self, relativeTo: Date())
    }
}
