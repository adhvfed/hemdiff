import Foundation
import XCTest
@testable import DiskSift

final class ProjectLocatorTests: XCTestCase {
    func testIndexedAndExplicitPathsRejectSymlinkAncestors() throws {
        let fixture = try TemporaryDirectory()
        defer { fixture.remove() }
        let real = fixture.url.appendingPathComponent("real/project")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("[workspace]".utf8).write(to: real.appendingPathComponent("Cargo.toml"))
        let alias = fixture.url.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.url.appendingPathComponent("real"))
        let locator = ProjectLocator(indexedPaths: { _ in [alias.appendingPathComponent("project/Cargo.toml").path] })
        let discovery = try locator.locate(configuration: ScanConfiguration(
            automaticDiscoveryRoot: fixture.url, explicitRoots: [alias.appendingPathComponent("project")]
        ))
        XCTAssertTrue(discovery.markers.isEmpty)
        XCTAssertEqual(discovery.errorsSkipped, 1)
    }

    func testAutomaticDiscoveryFindsXcodeDerivedDataChildren() throws {
        let fixture = try TemporaryDirectory()
        defer { fixture.remove() }

        let derivedData = ProjectLocator.xcodeDerivedDataRoot(in: fixture.url)
        let project = derivedData.appendingPathComponent("DiskSift-ABC123", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        let discovery = try ProjectLocator().locate(
            configuration: ScanConfiguration(
                automaticDiscoveryRoot: fixture.url,
                explicitRoots: []
            )
        )

        let marker = try XCTUnwrap(
            discovery.markers.first { $0.kind == .xcodeDerivedData }
        )
        XCTAssertEqual(marker.projectURL, derivedData.standardizedFileURL)
        XCTAssertEqual(marker.artifactURL, project.standardizedFileURL)
    }

    func testKnownContainerMarkersListOnlyAllowedChildFolders() throws {
        let fixture = try TemporaryDirectory()
        defer { fixture.remove() }
        let manager = FileManager.default
        let home = fixture.url
        for folder in [
            "Library/Caches/com.example.App", "Library/Caches/com.apple.Music",
            "Library/Caches/.hidden", ".cargo/registry/cache",
            ".cargo/registry/index", ".npm/_cacache", "Outside",
        ] {
            try manager.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try Data("file".utf8).write(to: home.appendingPathComponent("Library/Caches/file.db"))
        try manager.createSymbolicLink(
            at: home.appendingPathComponent("Library/Caches/Linked"),
            withDestinationURL: home.appendingPathComponent("Outside")
        )
        // An unreadable container is skipped without hiding the others.
        let npm = home.appendingPathComponent(".npm")
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: npm.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: npm.path) }

        let found = try ProjectLocator.knownContainerMarkers(in: home)

        let standardHome = home.standardizedFileURL.path
        let children = Set(found.markers.map { marker in
            String(marker.artifactURL!.path.dropFirst(standardHome.count + 1))
        })
        XCTAssertEqual(children, ["Library/Caches/com.example.App", ".cargo/registry/cache"])
        XCTAssertEqual(found.errorsSkipped, 1)
        let app = try XCTUnwrap(found.markers.first { $0.kind == .appCache })
        XCTAssertEqual(app.projectURL.path, home.appendingPathComponent("Library/Caches").standardizedFileURL.path)
        XCTAssertEqual(app.scopeRoot.path, standardHome)
    }

    func testDiscoverySkipsBuildFoldersInsideGoModuleCache() throws {
        let fixture = try TemporaryDirectory()
        defer { fixture.remove() }
        let home = fixture.url
        let dependency = home.appendingPathComponent(
            "go/pkg/mod/github.com/example/plugin@v1.0.0/extensions/goland")
        let project = home.appendingPathComponent("Projects/app")
        for folder in [dependency, project] {
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent("build"), withIntermediateDirectories: true)
            try Data("plugins {}".utf8).write(to: folder.appendingPathComponent("build.gradle"))
        }
        let markerPaths = [dependency, project].map { $0.appendingPathComponent("build.gradle").path }
        let locator = ProjectLocator(indexedPaths: { _ in markerPaths })

        for configuration in [
            ScanConfiguration(automaticDiscoveryRoot: home, explicitRoots: []),
            ScanConfiguration(automaticDiscoveryRoot: nil, explicitRoots: [home]),
            ScanConfiguration(automaticDiscoveryRoot: nil, explicitRoots: [home.appendingPathComponent("go/pkg")]),
        ] {
            let gradleProjects = try locator.locate(configuration: configuration).markers
                .filter { $0.kind == .gradleBuild }
                .map { $0.projectURL.standardizedFileURL.path }
            let expected = configuration.explicitRoots.first?.lastPathComponent == "pkg"
                ? [] : [project.standardizedFileURL.path]
            XCTAssertEqual(gradleProjects, expected, "\(configuration)")
        }
        XCTAssertTrue(ProjectLocator.isAutomaticallyExcluded(
            dependency.appendingPathComponent("build.gradle"), home: home))
    }

    func testAutomaticDiscoveryExcludesPrivacyManagedHomeFolders() {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)

        for folder in ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures"] {
            let marker = home
                .appendingPathComponent(folder)
                .appendingPathComponent("ArbitraryProject")
                .appendingPathComponent("Cargo.toml")
            XCTAssertTrue(
                ProjectLocator.isAutomaticallyExcluded(marker, home: home),
                "Expected \(folder) to require explicit user selection"
            )
        }
    }

    func testAutomaticDiscoveryDoesNotAssumeProjectContainerName() {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let arbitrary = home
            .appendingPathComponent("anything-at-all")
            .appendingPathComponent("nested")
            .appendingPathComponent("feature")
            .appendingPathComponent("package.json")

        XCTAssertFalse(ProjectLocator.isAutomaticallyExcluded(arbitrary, home: home))
    }

    func testAutomaticDiscoveryRejectsDependencyAndBuildMarkers() {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let dependency = home
            .appendingPathComponent("wild-name")
            .appendingPathComponent("node_modules")
            .appendingPathComponent("dependency")
            .appendingPathComponent("package.json")
        let buildOutput = home
            .appendingPathComponent("another-name")
            .appendingPathComponent("target")
            .appendingPathComponent("checkout")
            .appendingPathComponent("Cargo.toml")

        XCTAssertTrue(ProjectLocator.isAutomaticallyExcluded(dependency, home: home))
        XCTAssertTrue(ProjectLocator.isAutomaticallyExcluded(buildOutput, home: home))
    }

    func testAutomaticDiscoveryAllowsValidatedArtifactDirectories() {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let target = home
            .appendingPathComponent("Projects")
            .appendingPathComponent("app")
            .appendingPathComponent("target")

        XCTAssertFalse(
            ProjectLocator.isAutomaticallyExcluded(
                target,
                home: home,
                allowingArtifactKind: .rustTarget
            )
        )

        let nestedTarget = target
            .appendingPathComponent("checkout")
            .appendingPathComponent("target")
        XCTAssertTrue(
            ProjectLocator.isAutomaticallyExcluded(
                nestedTarget,
                home: home,
                allowingArtifactKind: .rustTarget
            )
        )
    }
}

private final class TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskSiftLocatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
