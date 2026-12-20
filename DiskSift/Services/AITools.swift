import Foundation

/// An AI tool that can start Hemdiff's command line tool as an MCP server.
enum AITool: String, CaseIterable, Identifiable, Sendable {
    case claudeCode
    case claudeDesktop
    case codex
    case cursor

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .claudeDesktop: "Claude desktop app"
        case .codex: "Codex"
        case .cursor: "Cursor"
        }
    }

    /// What the tool needs before it sees Hemdiff.
    var afterAdding: String {
        switch self {
        case .claudeCode, .codex: "New sessions have it."
        case .claudeDesktop: "Quit and open the app to load it."
        case .cursor: "Cursor asks once to switch it on."
        }
    }

    /// The command of the tool that manages its MCP servers. Nil for a tool with a settings file.
    fileprivate var command: String? {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .claudeDesktop, .cursor: nil
        }
    }
}

enum AIToolState: Equatable, Sendable {
    /// The tool is not on this Mac.
    case notInstalled
    case notAdded
    case added
    /// The tool has a Hemdiff entry that starts another copy of the command line tool.
    case addedWithOtherPath(String)

    var isAdded: Bool {
        switch self {
        case .added, .addedWithOtherPath: true
        case .notInstalled, .notAdded: false
        }
    }
}

struct AIToolError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// Adds Hemdiff's MCP server to AI tools, and removes it again.
///
/// Claude Code and Codex have a command for this, and Hemdiff runs it. Claude and Cursor
/// keep their MCP servers in a JSON file, and Hemdiff changes only its own entry in it.
struct AIToolSetup: Sendable {
    static let serverName = "hemdiff"

    var home = FileManager.default.homeDirectoryForCurrentUser
    var applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
    /// Finds the command of a tool. Nil when the tool is not installed.
    var locate: @Sendable (String) -> URL? = { AIToolSetup.locateCommand($0) }
    /// Runs the command of a tool and returns its exit status and the first line it printed as an error.
    var run: @Sendable (URL, [String]) async throws -> (status: Int32, error: String) = { executable, arguments in
        var environment = ProcessInfo.processInfo.environment
        // A tool installed with a package manager starts through `node` or a shim next to it.
        let folders = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        environment["PATH"] = (folders + [environment["PATH"] ?? ""]).joined(separator: ":")
        let output = try await GitCommand.launch(
            executable: executable.path, arguments: arguments, environment: environment, timeout: .seconds(30))
        return (output.status, output.errorMessage)
    }

    // MARK: State

    func state(of tool: AITool, helper: URL) -> AIToolState {
        guard isInstalled(tool) else { return .notInstalled }
        guard let command = entryCommand(of: tool) else { return .notAdded }
        return command == helper.path ? .added : .addedWithOtherPath(command)
    }

    private func isInstalled(_ tool: AITool) -> Bool {
        let files = FileManager.default
        switch tool {
        case .claudeCode, .codex:
            return tool.command.flatMap(locate) != nil
        case .claudeDesktop:
            return files.fileExists(atPath: applications.appendingPathComponent("Claude.app").path)
                || files.fileExists(atPath: settingsFile(of: .claudeDesktop).deletingLastPathComponent().path)
        case .cursor:
            return files.fileExists(atPath: applications.appendingPathComponent("Cursor.app").path)
                || files.fileExists(atPath: home.appendingPathComponent(".cursor").path)
        }
    }

    /// Where each tool keeps its MCP servers.
    func settingsFile(of tool: AITool) -> URL {
        switch tool {
        case .claudeCode: home.appendingPathComponent(".claude.json")
        case .claudeDesktop: home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        case .codex: home.appendingPathComponent(".codex/config.toml")
        case .cursor: home.appendingPathComponent(".cursor/mcp.json")
        }
    }

    /// The command of the tool's Hemdiff entry. Nil when the tool has none.
    private func entryCommand(of tool: AITool) -> String? {
        let file = settingsFile(of: tool)
        if tool == .codex {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return Self.codexCommand(in: text)
        }
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any],
              let entry = servers[Self.serverName] as? [String: Any] else { return nil }
        return entry["command"] as? String ?? ""
    }

    /// Reads `command` from the `[mcp_servers.hemdiff]` table of a Codex settings file.
    static func codexCommand(in text: String) -> String? {
        var inTable = false
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("[") {
                inTable = line == "[mcp_servers.\(serverName)]" || line == "[mcp_servers.\"\(serverName)\"]"
                continue
            }
            guard inTable, line.hasPrefix("command"), let equals = line.firstIndex(of: "=") else { continue }
            return line[line.index(after: equals)...]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        return inTable ? "" : nil
    }

    // MARK: Adding and removing

    func add(_ tool: AITool, helper: URL) async throws {
        switch tool {
        case .claudeCode:
            // An entry that exists makes `add` fail, so the old one goes first.
            _ = try? await command(of: tool, ["mcp", "remove", "--scope", "user", Self.serverName])
            try await command(of: tool, ["mcp", "add", "--scope", "user", Self.serverName, "--", helper.path, "mcp"])
        case .codex:
            _ = try? await command(of: tool, ["mcp", "remove", Self.serverName])
            try await command(of: tool, ["mcp", "add", Self.serverName, "--", helper.path, "mcp"])
        case .claudeDesktop, .cursor:
            try changeServers(of: tool) { $0[Self.serverName] = ["command": helper.path, "args": ["mcp"]] }
        }
    }

    func remove(_ tool: AITool) async throws {
        switch tool {
        case .claudeCode:
            try await command(of: tool, ["mcp", "remove", "--scope", "user", Self.serverName])
        case .codex:
            try await command(of: tool, ["mcp", "remove", Self.serverName])
        case .claudeDesktop, .cursor:
            try changeServers(of: tool) { $0[Self.serverName] = nil }
        }
    }

    private func command(of tool: AITool, _ arguments: [String]) async throws {
        guard let name = tool.command, let executable = locate(name) else {
            throw AIToolError(message: "Hemdiff cannot find the \(tool.title) command.")
        }
        let result = try await run(executable, arguments)
        guard result.status == 0 else {
            let reason = result.error.isEmpty ? "It ended with status \(result.status)." : result.error
            throw AIToolError(message: "\(tool.title) did not accept the change. \(reason)")
        }
    }

    /// Changes the `mcpServers` object of a JSON settings file and leaves every other key as it is.
    private func changeServers(of tool: AITool, _ change: (inout [String: Any]) -> Void) throws {
        let file = settingsFile(of: tool)
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: file), !data.isEmpty {
            // A file that Hemdiff cannot read as JSON is never replaced. It may hold settings
            // that a rewrite would lose.
            guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AIToolError(message: "The settings file of \(tool.title) is not valid JSON, so Hemdiff left it alone: \(file.path)")
            }
            root = parsed
        }
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        change(&servers)
        root["mcpServers"] = servers.isEmpty ? nil : servers
        let data = try JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }

    // MARK: Finding a command

    /// Looks in the folders where these tools install their command, then asks the login shell.
    static func locateCommand(_ name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = [
            ".local/bin", ".claude/local", "bin", ".bun/bin", ".npm-global/bin", ".volta/bin", ".cargo/bin",
        ].map { home.appendingPathComponent($0).path } + ["/opt/homebrew/bin", "/usr/local/bin"]
        for folder in folders {
            let path = folder + "/" + name
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return askShell(for: name)
    }

    /// A version manager puts the command in a folder that only the user's shell knows.
    ///
    /// The shell reads the user's startup files. They can be slow, and they can start
    /// programs that stay and keep the shell's output open. So the answer is read only
    /// until the shell exits, and a shell that runs longer than `timeLimit` is killed.
    static func askShell(
        for name: String, shell: URL = URL(fileURLWithPath: "/bin/zsh"), timeLimit: TimeInterval = 5
    ) -> URL? {
        let process = Process()
        process.executableURL = shell
        process.arguments = ["-lic", "whence -p \(name)"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }

        let reading = output.fileHandleForReading.fileDescriptor
        _ = fcntl(reading, F_SETFL, fcntl(reading, F_GETFL) | O_NONBLOCK)
        var data = Data()
        /// Appends what the pipe holds now. A read never waits.
        func readWhatIsThere() {
            var chunk = [UInt8](repeating: 0, count: 16_384)
            while data.count < 1_048_576 {
                let count = read(reading, &chunk, chunk.count)
                guard count > 0 else { return }
                data.append(contentsOf: chunk[..<count])
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeLimit
        while process.isRunning {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                // An interactive shell ignores SIGTERM.
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                return nil
            }
            var waiting = pollfd(fd: reading, events: Int16(POLLIN), revents: 0)
            _ = poll(&waiting, 1, 50)
            readWhatIsThere()
        }
        readWhatIsThere()

        let path = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path)
            ? URL(fileURLWithPath: path) : nil
    }
}
