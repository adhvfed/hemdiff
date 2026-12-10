import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum ArtifactKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case rustTarget
    case nodeModules
    case nextBuild
    case xcodeDerivedData
    case swiftBuild
    case turboCache, terraformProviders, pytestCache, ruffCache, mypyCache, mavenTarget, gradleBuild
    case xcodeDeviceSupport, simulatorCache, appCache, packageCache

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rustTarget: "Rust target"
        case .nodeModules: "node_modules"
        case .nextBuild: "Next.js .next"
        case .xcodeDerivedData: "Xcode DerivedData"
        case .swiftBuild: "SwiftPM .build"
        case .turboCache: "Turbo cache"
        case .terraformProviders: "Terraform / OpenTofu providers"
        case .pytestCache: "pytest cache"
        case .ruffCache: "Ruff cache"
        case .mypyCache: "mypy cache"
        case .mavenTarget: "Maven target"
        case .gradleBuild: "Gradle build"
        case .xcodeDeviceSupport: "Xcode device support"
        case .simulatorCache: "Simulator cache"
        case .appCache: "App cache"
        case .packageCache: "Package cache"
        }
    }

    public var folderName: String {
        switch self {
        case .rustTarget: "target"
        case .nodeModules: "node_modules"
        case .nextBuild: ".next"
        case .xcodeDerivedData: "DerivedData"
        case .swiftBuild: ".build"
        case .turboCache: ".turbo/cache"
        case .terraformProviders: ".terraform/providers"
        case .pytestCache: ".pytest_cache"
        case .ruffCache: ".ruff_cache"
        case .mypyCache: ".mypy_cache"
        case .mavenTarget: "target"
        case .gradleBuild: "build"
        case .xcodeDeviceSupport: "DeviceSupport"
        case .simulatorCache: "Caches"
        case .appCache: "Caches"
        case .packageCache: "cache"
        }
    }

    public var markerName: String? { markerNames.first }

    public var markerNames: [String] {
        switch self {
        case .rustTarget: ["Cargo.toml"]
        case .nodeModules, .nextBuild: ["package.json"]
        case .xcodeDerivedData, .xcodeDeviceSupport, .simulatorCache, .appCache, .packageCache: []
        case .swiftBuild: ["Package.swift"]
        case .turboCache: ["turbo.json", "turbo.jsonc"]
        case .terraformProviders: [".terraform.lock.hcl"]
        case .pytestCache: ["pyproject.toml", "pytest.ini", "setup.cfg"]
        case .ruffCache: ["pyproject.toml", "ruff.toml", ".ruff.toml"]
        case .mypyCache: ["pyproject.toml", "mypy.ini", ".mypy.ini", "setup.cfg"]
        case .mavenTarget: ["pom.xml"]
        case .gradleBuild: ["build.gradle", "build.gradle.kts"]
        }
    }

    public var consequence: String {
        switch self {
        case .nodeModules: "Dependencies must be installed again."
        case .terraformProviders: "Run tofu init or terraform init to download providers again. State and lockfiles are kept."
        case .nextBuild: "Stop the Next.js server first. Rebuild before running next start."
        case .turboCache, .pytestCache, .ruffCache, .mypyCache: "The next run recreates the cache."
        case .xcodeDeviceSupport: "Xcode copies the symbols again the next time the device is connected."
        case .simulatorCache: "Simulators rebuild the cache when they start."
        case .appCache: "Apps rebuild the cache when they need it. Quit the app first."
        case .packageCache: "Packages are downloaded again when a build needs them."
        default: "Build output will be recreated on the next build."
        }
    }

    public var family: String {
        switch self {
        case .rustTarget: "Rust"
        case .nodeModules, .nextBuild, .turboCache: "Node"
        case .swiftBuild, .xcodeDerivedData, .xcodeDeviceSupport, .simulatorCache: "Swift / Xcode"
        case .appCache, .packageCache: "Caches"
        case .terraformProviders: "Infrastructure"
        case .pytestCache, .ruffCache, .mypyCache: "Python"
        case .mavenTarget, .gradleBuild: "JVM"
        }
    }

    /// True for kinds found in a known tool cache in the home folder (see
    /// `ArtifactContainers`) instead of next to a project marker.
    public var isKnownContainerArtifact: Bool {
        switch self {
        case .xcodeDerivedData, .xcodeDeviceSupport, .simulatorCache, .appCache, .packageCache: true
        default: false
        }
    }
}

public struct ArtifactFileIdentity: Codable, Hashable, Sendable {
    public let volume: UInt64
    public let file: UInt64

    public init(volume: UInt64, file: UInt64) {
        self.volume = volume
        self.file = file
    }

    public static func capture(at url: URL) throws -> ArtifactFileIdentity {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ ptr in
            guard let ptr else { return Int32(-1) }
            return lstat(ptr, &info)
        }) == 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        return ArtifactFileIdentity(
            volume: UInt64(bitPattern: Int64(truncatingIfNeeded: info.st_dev)),
            file: UInt64(info.st_ino)
        )
    }
}

public struct Artifact: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let kind: ArtifactKind
    public let path: String
    public let projectPath: String
    /// Git checkout root when the artifact belongs to a repository.
    public let repositoryRootPath: String?
    /// Git common directory identifies the repository across linked worktrees.
    public let repositoryCommonPath: String?
    public let allocatedBytes: Int64
    public let createdAt: Date?
    /// When anything inside the folder was last written. A build or an install does that.
    public let modifiedAt: Date?
    public let worktreeName: String?
    public let fileIdentity: ArtifactFileIdentity

    public init(
        kind: ArtifactKind,
        path: String,
        projectPath: String,
        repositoryRootPath: String? = nil,
        repositoryCommonPath: String? = nil,
        allocatedBytes: Int64,
        createdAt: Date?,
        modifiedAt: Date?,
        worktreeName: String? = nil,
        fileIdentity: ArtifactFileIdentity
    ) {
        self.kind = kind
        self.path = path
        self.projectPath = projectPath
        self.repositoryRootPath = repositoryRootPath
        self.repositoryCommonPath = repositoryCommonPath
        self.allocatedBytes = allocatedBytes
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.worktreeName = worktreeName
        self.fileIdentity = fileIdentity
        id = "\(kind.rawValue):\(URL(fileURLWithPath: path).standardizedFileURL.path)"
    }

    public var url: URL { URL(fileURLWithPath: path) }
    public var projectURL: URL { URL(fileURLWithPath: projectPath) }
    public var projectName: String {
        switch kind {
        case .xcodeDerivedData where url.lastPathComponent == "ModuleCache.noindex":
            return "Module cache"
        default:
            return kind.isKnownContainerArtifact ? url.lastPathComponent : projectURL.lastPathComponent
        }
    }
}

public struct ReclaimResult: Sendable {
    public let reclaimedIDs: Set<Artifact.ID>
    public let reclaimedBytes: Int64
    public let failures: [String: String]
    /// Repositories found inside the cleaned folders. Each was left in place, so a
    /// folder that held one still exists.
    public let keptRepositories: Int
    /// Sockets, pipes, devices and mounts found inside the cleaned folders. Each was
    /// left in place, with the folders that lead to it.
    public let keptSpecialFiles: Int
    /// Folders left alone because something wrote to them too recently, each with the
    /// time of that write. They are not failures: the folder is in use.
    public let leftInUse: [Artifact.ID: Date]
    /// Files and folders that a build changed while its folder was deleted. They stayed.
    public let leftChanged: Int
    /// Files and folders that the system refused to delete: locked, or owned by another user.
    public let leftLocked: Int

    public init(
        reclaimedIDs: Set<Artifact.ID>, reclaimedBytes: Int64, failures: [String: String],
        keptRepositories: Int = 0, keptSpecialFiles: Int = 0, leftInUse: [Artifact.ID: Date] = [:],
        leftChanged: Int = 0, leftLocked: Int = 0
    ) {
        self.leftInUse = leftInUse
        self.leftChanged = leftChanged
        self.leftLocked = leftLocked
        self.reclaimedIDs = reclaimedIDs
        self.reclaimedBytes = reclaimedBytes
        self.failures = failures
        self.keptRepositories = keptRepositories
        self.keptSpecialFiles = keptSpecialFiles
    }
}
