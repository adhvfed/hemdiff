import Foundation
import SwiftUI

/// What the AI Tools settings show and change: which tools have Hemdiff, in which folders
/// they may delete build output, and how old that output must be.
///
/// The folders and the minimum age are the settings of the `hemdiff` command line tool.
/// An AI tool can read them and cannot change them.
@MainActor
final class AgentAccessModel: ObservableObject {
    @Published private(set) var tools: [AITool: AIToolState] = [:]
    @Published private(set) var folders: [AgentRoot] = []
    @Published private(set) var minimumAge: TimeInterval = AgentAccessModel.defaultMinimumAge
    @Published private(set) var working = Set<AITool>()
    @Published var errorMessage: String?

    /// The ages offered for what an AI tool may delete.
    static let ages: [TimeInterval] = ImmediateCleanup.ages.filter { $0 > 0 && $0 <= 7 * 24 * 60 * 60 }
    static let defaultMinimumAge: TimeInterval = 30 * 60

    /// The `hemdiff` command line tool inside the app. Nil in a build that has none.
    let helper: URL?
    private let setup: AIToolSetup
    private let stateDirectory: URL
    /// The folders a first added tool gets: where Hemdiff scans and where AI tools keep worktrees.
    var suggestFolders: @MainActor () -> [URL] = { [] }

    init(
        helper: URL? = AgentAccessModel.bundledHelper,
        setup: AIToolSetup = AIToolSetup(),
        stateDirectory: URL = AgentArtifactService.defaultStateDirectory
    ) {
        self.helper = helper
        self.setup = setup
        self.stateDirectory = stateDirectory
    }

    /// The tool has a folder of its own in the app. On a disk that ignores case,
    /// `Contents/MacOS/hemdiff` would be the app's main executable `Hemdiff`.
    nonisolated static var bundledHelper: URL? {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/hemdiff")
        return FileManager.default.isExecutableFile(atPath: helper.path) ? helper : nil
    }

    /// Every kind of build output the command line tool can be allowed to delete.
    nonisolated static let deletableKinds = Set(ArtifactKind.allCases.filter { !$0.isKnownContainerArtifact })

    var hasAddedTool: Bool { tools.values.contains(where: \.isAdded) }

    func refresh() async {
        if let helper {
            let setup = setup
            tools = await Task.detached(priority: .userInitiated) {
                Dictionary(uniqueKeysWithValues: AITool.allCases.map { ($0, setup.state(of: $0, helper: helper)) })
            }.value
        }
        await readAccess()
    }

    private func readAccess() async {
        do {
            let status = try await service { try $0.status() }
            folders = status.roots.sorted { $0.path < $1.path }
            minimumAge = status.minimumAge ?? Self.defaultMinimumAge
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Tools

    func set(_ tool: AITool, added: Bool) async {
        guard let helper, !working.contains(tool) else { return }
        working.insert(tool)
        defer { working.remove(tool) }
        errorMessage = nil
        do {
            if added {
                try await setup.add(tool, helper: helper)
                await prepareAccess()
            } else {
                try await setup.remove(tool)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh()
    }

    /// A tool that was just added finds something to do: the folders Hemdiff scans, the
    /// worktree folders of the AI tools, and a minimum age. Settings that exist stay as they are.
    private func prepareAccess() async {
        let suggested = suggestFolders()
        do {
            try await service { service in
                let status = try service.status()
                if status.minimumAge == nil { try service.setMinimumAge(Self.defaultMinimumAge) }
                guard status.roots.isEmpty else { return }
                for folder in suggested where FileManager.default.fileExists(atPath: folder.path) {
                    // A folder that cannot be added, such as one inside another, is skipped.
                    guard let root = try? service.configureRoot(folder) else { continue }
                    try service.grant(rootID: root.id, kinds: Self.deletableKinds)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Folders and age

    func addFolder(_ url: URL) async {
        await change { service in
            let root = try service.configureRoot(url)
            try service.grant(rootID: root.id, kinds: Self.deletableKinds)
        }
    }

    func removeFolder(_ folder: AgentRoot) async {
        await change { try $0.removeRoot(folder.id) }
    }

    /// With `mayDelete` off, an AI tool can still see what is in the folder.
    func set(_ folder: AgentRoot, mayDelete: Bool) async {
        await change { service in
            if mayDelete {
                try service.grant(rootID: folder.id, kinds: Self.deletableKinds)
            } else {
                try service.revoke(rootID: folder.id)
            }
        }
    }

    func setMinimumAge(_ age: TimeInterval) async {
        await change { try $0.setMinimumAge(age) }
    }

    private func change(_ work: @escaping @Sendable (AgentArtifactService) throws -> Void) async {
        errorMessage = nil
        do {
            try await service(work)
        } catch {
            errorMessage = error.localizedDescription
        }
        await readAccess()
    }

    /// The settings file is locked while the command line tool works, so this waits off the main thread.
    private func service<Value: Sendable>(
        _ work: @escaping @Sendable (AgentArtifactService) throws -> Value
    ) async throws -> Value {
        let directory = stateDirectory
        return try await Task.detached(priority: .userInitiated) {
            try work(AgentArtifactService(stateDirectory: directory))
        }.value
    }
}
