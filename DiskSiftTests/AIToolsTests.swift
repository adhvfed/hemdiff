import Foundation
import XCTest
@testable import DiskSift

/// Adding Hemdiff's MCP server to AI tools, and removing it again.
final class AIToolSetupTests: XCTestCase {
    private var home: URL!
    private let helper = URL(fileURLWithPath: "/Applications/Hemdiff.app/Contents/Helpers/hemdiff")

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("HemdiffAITools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: home)
    }

    /// A setup that sees only the test home folder. `commands` are the tool commands that exist.
    private func setup(commands: Set<String> = [], calls: Calls = Calls()) -> AIToolSetup {
        AIToolSetup(
            home: home,
            applications: home.appendingPathComponent("Applications"),
            locate: { commands.contains($0) ? URL(fileURLWithPath: "/fake/bin/\($0)") : nil },
            run: { executable, arguments in
                calls.add([executable.lastPathComponent] + arguments)
                return (calls.status, calls.status == 0 ? "" : "no such server")
            })
    }

    private func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testAToolThatIsNotOnTheMacIsNotOffered() {
        let setup = setup()
        for tool in AITool.allCases {
            XCTAssertEqual(setup.state(of: tool, helper: helper), .notInstalled, tool.title)
        }
    }

    func testCursorGetsAnEntryAndKeepsItsOtherServersAndSettings() async throws {
        let file = home.appendingPathComponent(".cursor/mcp.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"mcpServers":{"other":{"command":"/bin/other","args":["x"]}},"theme":"dark"}"#.utf8).write(to: file)
        let setup = setup()
        XCTAssertEqual(setup.state(of: .cursor, helper: helper), .notAdded)

        try await setup.add(.cursor, helper: helper)

        XCTAssertEqual(setup.state(of: .cursor, helper: helper), .added)
        let root = try json(file)
        XCTAssertEqual(root["theme"] as? String, "dark")
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: [String: Any]])
        XCTAssertEqual(servers["other"]?["command"] as? String, "/bin/other")
        XCTAssertEqual(servers["hemdiff"]?["command"] as? String, helper.path)
        XCTAssertEqual(servers["hemdiff"]?["args"] as? [String], ["mcp"])

        try await setup.remove(.cursor)

        XCTAssertEqual(setup.state(of: .cursor, helper: helper), .notAdded)
        let after = try json(file)
        XCTAssertEqual(after["theme"] as? String, "dark")
        XCTAssertEqual((after["mcpServers"] as? [String: Any])?.keys.sorted(), ["other"])
    }

    func testClaudeGetsASettingsFileWhenItHasNone() async throws {
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Library/Application Support/Claude"), withIntermediateDirectories: true)
        let setup = setup()
        XCTAssertEqual(setup.state(of: .claudeDesktop, helper: helper), .notAdded)

        try await setup.add(.claudeDesktop, helper: helper)

        XCTAssertEqual(setup.state(of: .claudeDesktop, helper: helper), .added)
    }

    func testASettingsFileThatIsNotJSONIsLeftAsItIs() async throws {
        let file = home.appendingPathComponent(".cursor/mcp.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = "{ \"mcpServers\": { // my servers\n }"
        try Data(text.utf8).write(to: file)

        do {
            try await setup().add(.cursor, helper: helper)
            XCTFail("The file must be refused")
        } catch let error as AIToolError {
            XCTAssertTrue(error.message.contains("not valid JSON"), error.message)
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
    }

    func testAnEntryThatStartsAnotherCopyIsReported() throws {
        let file = home.appendingPathComponent(".cursor/mcp.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"mcpServers":{"hemdiff":{"command":"/old/hemdiff","args":["mcp"]}}}"#.utf8).write(to: file)
        XCTAssertEqual(setup().state(of: .cursor, helper: helper), .addedWithOtherPath("/old/hemdiff"))
    }

    func testClaudeCodeIsChangedThroughItsOwnCommand() async throws {
        let calls = Calls()
        let setup = setup(commands: ["claude"], calls: calls)
        XCTAssertEqual(setup.state(of: .claudeCode, helper: helper), .notAdded)

        try await setup.add(.claudeCode, helper: helper)
        try await setup.remove(.claudeCode)

        XCTAssertEqual(calls.all, [
            ["claude", "mcp", "remove", "--scope", "user", "hemdiff"],
            ["claude", "mcp", "add", "--scope", "user", "hemdiff", "--", helper.path, "mcp"],
            ["claude", "mcp", "remove", "--scope", "user", "hemdiff"],
        ])
    }

    func testClaudeCodeCountsAsAddedWhenItsSettingsHoldTheEntry() throws {
        try Data(#"{"numStartups":3,"mcpServers":{"hemdiff":{"type":"stdio","command":"\#(helper.path)","args":["mcp"]}}}"#.utf8)
            .write(to: home.appendingPathComponent(".claude.json"))
        XCTAssertEqual(setup(commands: ["claude"]).state(of: .claudeCode, helper: helper), .added)
    }

    func testCodexIsChangedThroughItsOwnCommandAndReadFromItsSettings() async throws {
        let calls = Calls()
        let setup = setup(commands: ["codex"], calls: calls)
        try await setup.add(.codex, helper: helper)
        XCTAssertEqual(calls.all, [
            ["codex", "mcp", "remove", "hemdiff"],
            ["codex", "mcp", "add", "hemdiff", "--", helper.path, "mcp"],
        ])

        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        let settings = """
        model = "example"

        [mcp_servers.other]
        command = "/bin/other"

        [mcp_servers.hemdiff]
        command = "\(helper.path)"
        args = ["mcp"]

        [projects."/tmp/x"]
        trust_level = "trusted"
        """
        try Data(settings.utf8).write(to: home.appendingPathComponent(".codex/config.toml"))
        XCTAssertEqual(setup.state(of: .codex, helper: helper), .added)
        XCTAssertNil(AIToolSetup.codexCommand(in: "[mcp_servers.other]\ncommand = \"/bin/other\"\n"))
    }

    /// A stand-in for the login shell: a script that Hemdiff starts the same way.
    private func shell(_ body: String) throws -> URL {
        let url = home.appendingPathComponent("shell-\(UUID().uuidString)")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    func testTheShellIsNotWaitedForLongerThanItRunsWhenAProgramItStartedStays() throws {
        // A startup file that starts a program which keeps the output open, as tmux or
        // ssh-agent do, and then answers.
        let shell = try shell("sleep 8 &\necho /bin/ls")
        let started = Date()

        let found = AIToolSetup.askShell(for: "ls", shell: shell)

        XCTAssertEqual(found?.path, "/bin/ls")
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }

    func testAShellThatDoesNotAnswerInTimeIsStopped() throws {
        // An interactive shell ignores the request to end.
        let shell = try shell("trap '' TERM\nwhile :; do sleep 1; done")
        let started = Date()

        let found = AIToolSetup.askShell(for: "ls", shell: shell, timeLimit: 0.5)

        XCTAssertNil(found)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }

    func testAToolCommandThatFailsIsReportedWithItsReason() async throws {
        let calls = Calls()
        calls.status = 1
        do {
            try await setup(commands: ["codex"], calls: calls).remove(.codex)
            XCTFail("The failure must be reported")
        } catch let error as AIToolError {
            XCTAssertEqual(error.message, "Codex did not accept the change. no such server")
        }
    }
}

/// The commands a test setup was asked to run.
final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    var status: Int32 = 0

    func add(_ call: [String]) {
        lock.lock()
        recorded.append(call)
        lock.unlock()
    }

    var all: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

/// The AI Tools settings: tools, folders and the minimum age.
@MainActor
final class AgentAccessModelTests: XCTestCase {
    private var home: URL!
    private let helper = URL(fileURLWithPath: "/Applications/Hemdiff.app/Contents/Helpers/hemdiff")

    override func setUpWithError() throws {
        // The command line tool refuses a settings folder that is reached through a link.
        home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("HemdiffAccess-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".cursor"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Other"), withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: home)
    }

    private func model() -> AgentAccessModel {
        let model = AgentAccessModel(
            helper: helper,
            setup: AIToolSetup(home: home, applications: home.appendingPathComponent("Applications"), locate: { _ in nil }),
            stateDirectory: home.appendingPathComponent("state"))
        let projects = home.appendingPathComponent("Projects")
        let missing = home.appendingPathComponent("Missing")
        model.suggestFolders = { [projects, missing] }
        return model
    }

    func testTheFirstAddedToolGetsTheSuggestedFoldersAndHalfAnHourAsMinimumAge() async throws {
        let model = model()
        await model.refresh()
        XCTAssertEqual(model.tools[.cursor], .notAdded)
        XCTAssertEqual(model.tools[.codex], .notInstalled)
        XCTAssertTrue(model.folders.isEmpty)

        await model.set(.cursor, added: true)

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.tools[.cursor], .added)
        XCTAssertTrue(model.hasAddedTool)
        XCTAssertEqual(model.folders.map(\.path), [home.appendingPathComponent("Projects").path])
        XCTAssertEqual(model.folders.first?.grantedKinds, AgentAccessModel.deletableKinds)
        let status = try AgentArtifactService(stateDirectory: home.appendingPathComponent("state")).status()
        XCTAssertEqual(status.minimumAge, 30 * 60)
    }

    func testSettingsThatExistStayWhenAToolIsAdded() async throws {
        let model = model()
        await model.addFolder(home.appendingPathComponent("Other"))
        await model.setMinimumAge(3 * 60 * 60)

        await model.set(.cursor, added: true)

        XCTAssertEqual(model.folders.map(\.path), [home.appendingPathComponent("Other").path])
        XCTAssertEqual(model.minimumAge, 3 * 60 * 60)
    }

    func testAFolderCanBeMadeReadOnlyAndRemoved() async throws {
        let model = model()
        await model.addFolder(home.appendingPathComponent("Other"))
        let folder = try XCTUnwrap(model.folders.first)
        XCTAssertEqual(folder.grantedKinds, AgentAccessModel.deletableKinds)

        await model.set(folder, mayDelete: false)
        XCTAssertEqual(model.folders.first?.grantedKinds, [])

        await model.set(try XCTUnwrap(model.folders.first), mayDelete: true)
        XCTAssertEqual(model.folders.first?.grantedKinds, AgentAccessModel.deletableKinds)

        await model.removeFolder(try XCTUnwrap(model.folders.first))
        XCTAssertTrue(model.folders.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    func testAFolderThatCannotBeAddedIsReported() async {
        let model = model()
        await model.addFolder(URL(fileURLWithPath: "/"))
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.folders.isEmpty)
    }

    func testRemovingAToolLeavesTheFoldersAndTheAge() async {
        let model = model()
        await model.set(.cursor, added: true)
        await model.set(.cursor, added: false)
        XCTAssertEqual(model.tools[.cursor], .notAdded)
        XCTAssertFalse(model.hasAddedTool)
        XCTAssertEqual(model.folders.count, 1)
    }
}
