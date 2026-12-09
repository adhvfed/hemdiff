import Foundation

/// A folder in the home folder where a tool keeps caches it can download or
/// rebuild. Each allowed child folder is offered for cleanup on its own. The
/// container folder itself is never offered.
public struct KnownContainer: Hashable, Sendable {
    /// Which child folders of the container may be cleaned.
    public enum Children: Hashable, Sendable {
        /// Every child folder whose name does not start with a dot.
        case each
        /// Like `each`, without the caches of Apple's own apps (`com.apple.…`).
        /// macOS rebuilds those itself, and it protects some of them, such as
        /// the Music cache, with a consent prompt.
        case eachFromOtherVendors
        /// Only the child folders with these exact names.
        case named([String])

        public func allows(_ name: String) -> Bool {
            switch self {
            case .each: !name.isEmpty && !name.hasPrefix(".")
            case .eachFromOtherVendors:
                !name.isEmpty && !name.hasPrefix(".") && !name.hasPrefix("com.apple.")
            case let .named(names): names.contains(name)
            }
        }
    }

    public let kind: ArtifactKind
    /// Absolute and standardized.
    public let url: URL
    /// Shown to the user, for example "Cargo registry".
    public let label: String
    public let children: Children

    public init(kind: ArtifactKind, url: URL, label: String, children: Children) {
        self.kind = kind
        self.url = url.standardizedFileURL
        self.label = label
        self.children = children
    }
}

/// Tool caches in the home folder, shared by discovery and validation.
public enum ArtifactContainers {
    private struct Entry {
        let kind: ArtifactKind
        let path: String
        let label: String
        let children: KnownContainer.Children
    }

    // Paths are relative to the home folder.
    //
    // ~/.cargo/git/checkouts is left out. Every folder in it is a Git checkout, and
    // the remover keeps Git repositories, so deleting it would free nothing.
    private static let entries: [Entry] = [
        Entry(kind: .xcodeDerivedData, path: "Library/Developer/Xcode/DerivedData",
              label: "Xcode DerivedData", children: .each),
        Entry(kind: .xcodeDeviceSupport, path: "Library/Developer/Xcode/iOS DeviceSupport",
              label: "Xcode device support", children: .each),
        Entry(kind: .xcodeDeviceSupport, path: "Library/Developer/Xcode/watchOS DeviceSupport",
              label: "Xcode device support", children: .each),
        Entry(kind: .xcodeDeviceSupport, path: "Library/Developer/Xcode/tvOS DeviceSupport",
              label: "Xcode device support", children: .each),
        Entry(kind: .xcodeDeviceSupport, path: "Library/Developer/Xcode/visionOS DeviceSupport",
              label: "Xcode device support", children: .each),
        Entry(kind: .simulatorCache, path: "Library/Developer/CoreSimulator/Caches",
              label: "Simulator caches", children: .each),
        Entry(kind: .appCache, path: "Library/Caches", label: "App caches",
              children: .eachFromOtherVendors),
        Entry(kind: .appCache, path: ".cache", label: "Tool caches", children: .each),
        Entry(kind: .packageCache, path: ".cargo/registry", label: "Cargo registry",
              children: .named(["cache", "src"])),
        Entry(kind: .packageCache, path: ".cargo/git", label: "Cargo Git dependencies",
              children: .named(["db"])),
        Entry(kind: .packageCache, path: "go/pkg", label: "Go modules", children: .named(["mod"])),
        Entry(kind: .packageCache, path: ".npm", label: "npm",
              children: .named(["_cacache", "_npx", "_logs"])),
        Entry(kind: .packageCache, path: ".bun/install", label: "Bun", children: .named(["cache"])),
        Entry(kind: .packageCache, path: ".yarn/berry", label: "Yarn", children: .named(["cache"])),
        Entry(kind: .packageCache, path: "Library/pnpm/store", label: "pnpm store", children: .each),
        Entry(kind: .packageCache, path: ".gradle", label: "Gradle", children: .named(["caches"])),
        Entry(kind: .packageCache, path: ".gradle/wrapper", label: "Gradle wrapper",
              children: .named(["dists"])),
    ]

    public static func all(in home: URL) -> [KnownContainer] {
        let home = home.standardizedFileURL
        return entries.map {
            KnownContainer(
                kind: $0.kind,
                url: home.appendingPathComponent($0.path, isDirectory: true),
                label: $0.label,
                children: $0.children
            )
        }
    }

    /// The container that makes this artifact valid, or nil.
    ///
    /// The artifact must have the container's kind, sit directly inside the
    /// container, and have a name the container allows.
    public static func container(for artifact: Artifact, in home: URL) -> KnownContainer? {
        let url = artifact.url.standardizedFileURL
        let parentPath = url.deletingLastPathComponent().standardizedFileURL.path
        let name = url.lastPathComponent
        return all(in: home).first {
            $0.kind == artifact.kind && $0.url.path == parentPath && $0.children.allows(name)
        }
    }

    public static func xcodeDerivedDataRoot(in home: URL) -> URL {
        home.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
            .standardizedFileURL
    }
}
