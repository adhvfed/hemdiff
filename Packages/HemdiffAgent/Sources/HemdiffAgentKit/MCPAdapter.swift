import Foundation
import HemdiffCore
import MCP

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// The MCP server ended the session itself because of a fault.
struct MCPSessionFault: Error, LocalizedError {
  let reason: String
  var errorDescription: String? { "hemdiff mcp stopped because \(reason)." }
}

public enum MCPAdapter {
  static func schema(_ properties: [String: Value] = [:], required: [String] = []) -> Value {
    .object([
      "type": "object", "properties": .object(properties),
      "required": .array(required.map(Value.string)), "additionalProperties": false,
    ])
  }
  static let string: Value = .object(["type": "string", "minLength": 1, "maxLength": 4096])
  static let absolutePath: Value = .object([
    "type": "string", "minLength": 1, "maxLength": 4096, "pattern": "^/",
  ])
  /// One year, the longest age the tools accept.
  static let longestAgeMinutes = 525_600
  static let minutes: Value = .object([
    "type": "integer", "minimum": 1, "maximum": .int(longestAgeMinutes),
  ])
  static let instructions = """
    Hemdiff frees disk space by deleting build output, such as Rust target folders, \
    node_modules and .next, on this machine. It deletes only what the machine's owner permitted.
    When a build fails with "No space left on device", or before a large build, call disk_space.
    When space is low or critical, call reclaimable_space to see how much an age would free.
    Then call reclaim_space with older_than_minutes of 30 or more.
    Do not delete build folders with rm -rf. Another agent may be building in them. \
    Hemdiff skips a folder that was written to recently or that a process has open.
    """
  static let tools: [Tool] = [
    Tool(
      name: "status",
      description:
        "Show this host's identity, configured read scopes and locally granted cleanup permissions.",
      inputSchema: schema(), annotations: .init(readOnlyHint: true, openWorldHint: false)),
    Tool(
      name: "inventory",
      description:
        "Discover recognized build artifacts in configured roots. Optional cursor pages the same five-minute snapshot without rescanning. Omitting cursor starts a fresh scan. Estimates are not guaranteed newly available space.",
      inputSchema: schema([
        "cursor": string, "limit": .object(["type": "integer", "minimum": 1, "maximum": 200]),
      ]), annotations: .init(readOnlyHint: true, openWorldHint: false)),
    Tool(
      name: "prepare_cleanup",
      description:
        "Prepare an expiring plan for exact candidate IDs. Requires locally granted permissions; does not delete files. Busy, tracked, recently changed or unsafe output is refused. Review the returned candidates and consequences before execution.",
      inputSchema: schema(
        [
          "candidate_ids": .object([
            "type": "array", "items": string, "minItems": 1, "maxItems": 256, "uniqueItems": true,
          ])
        ], required: ["candidate_ids"]),
      annotations: .init(
        readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false)),
    Tool(
      name: "execute_cleanup",
      description:
        "Permanently remove the reviewed build artifacts in an existing plan on the expected host, under current local permissions. Revalidates before deleting. Retry returns the persisted receipt; partial/interrupted work is never silently retried.",
      inputSchema: schema(
        ["plan_id": string, "host_id": string], required: ["plan_id", "host_id"]),
      annotations: .init(
        readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false)),
    Tool(
      name: "cleanup_receipt",
      description:
        "Retrieve a durable cleanup outcome, including partial/interrupted effects. Resolves a started journal as interrupted without deleting again.",
      inputSchema: schema(["plan_id": string], required: ["plan_id"]),
      annotations: .init(
        readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)),
    Tool(
      name: "disk_space",
      description: """
        Show the size and free space of this machine's disk, and whether space is fine, low or \
        critical. Call it when a build fails with "No space left on device", or before a large \
        build. It reads no folders and changes nothing. With path (absolute), it measures the disk \
        that holds that path. Without it, it measures the disk of the home folder.
        """,
      inputSchema: schema(["path": absolutePath]),
      annotations: .init(readOnlyHint: true, openWorldHint: false)),
    Tool(
      name: "reclaimable_space",
      description: """
        Count the build output that you may delete on this machine, such as Rust target \
        folders, node_modules and .next. It groups it by how long ago something last wrote to \
        it, from 10 minutes to 30 days. Each row gives bytes, folders and the part of the disk. \
        Call it when disk_space reports low space, to choose an age for reclaim_space. \
        With older_than_minutes, it adds a row for that age. It scans the project folders that \
        the machine's owner configured, and it deletes nothing. A row with belowMinimumAge \
        true is younger than the owner allows. reclaim_space then uses the owner's minimum.
        """,
      inputSchema: schema(["older_than_minutes": minutes]),
      annotations: .init(readOnlyHint: true, openWorldHint: false)),
    Tool(
      name: "reclaim_space",
      description: """
        Permanently delete build output that nothing wrote to for at least older_than_minutes, \
        oldest first, to free disk space. Use 30 minutes or more, so that build output that \
        another agent or a person is using stays. Before each folder is deleted, Hemdiff checks \
        it again: no Git-tracked files, no open files, no nested repository, and no write newer \
        than the age. When a folder fails a check, it is listed in skipped and the next folder \
        is tried. It never deletes source code, folders outside the owner's configured project \
        folders, or kinds the owner did not permit. Deleted files do not go to the Trash. \
        With until_free_bytes, it stops when the disk has that many free bytes. kinds and under \
        (an absolute folder) limit what it deletes. With dry_run true, it checks every folder \
        and reports what it would delete, but deletes nothing.
        """,
      inputSchema: schema(
        [
          "older_than_minutes": minutes,
          "until_free_bytes": .object(["type": "integer", "minimum": 0]),
          "kinds": .object([
            "type": "array",
            "items": .object([
              "type": "string", "enum": .array(Command.supportedKinds.map { .string($0.rawValue) }),
            ]),
            "minItems": 1, "uniqueItems": true,
          ]),
          "under": absolutePath,
          "dry_run": .object(["type": "boolean"]),
        ], required: ["older_than_minutes"]),
      annotations: .init(
        readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)),
  ]

  public static func run(worker: ServiceWorker) async throws {
    let server = Server(
      name: "Hemdiff", version: Command.version, instructions: instructions,
      capabilities: .init(tools: .init(listChanged: false)))
    let pages = InventoryPages()
    let transport = BoundedStdio { await worker.shutdown() }
    await server.withMethodHandler(ListTools.self) { params in
      guard params.cursor == nil else { throw MCPError.invalidParams("Tool list is not paginated") }
      return .init(tools: tools)
    }
    await server.withMethodHandler(CallTool.self) { params in
      do {
        let args = try Arguments(params.arguments ?? [:], tool: params.name)
        if let token = params._meta?.progressToken {
          try await server.notify(
            ProgressNotification.message(
              .init(progressToken: token, progress: 0, total: 1, message: "Started \(params.name)"))
          )
        }
        let result: CallTool.Result
        switch params.name {
        case "status":
          result = try await response(worker.runReadOnly { try $0.status() })
        case "inventory":
          let limit = try args.limit()
          if let cursor = try args.optionalString("cursor") {
            result = try await response(pages.page(cursor: cursor, limit: limit))
          } else {
            let inventory = try await worker.run { service, cancelled in
              try service.inventory(cancelled: cancelled)
            }
            result = try await response(pages.store(inventory, limit: limit))
          }
        case "prepare_cleanup":
          let ids = try args.ids()
          result = try await response(
            worker.run { service, cancelled in
              try service.prepare(candidateIDs: ids, cancelled: cancelled)
            })
        case "execute_cleanup":
          let plan = try args.string("plan_id")
          let host = try args.string("host_id")
          let receipt = try await worker.run { service, cancelled in
            try service.execute(planID: plan, expectedHostID: host, cancelled: cancelled)
          }
          result = try response(receipt, failed: receipt.outcome != .completed)
        case "cleanup_receipt":
          let plan = try args.string("plan_id")
          result = try await response(
            worker.run { service, _ in try service.receipt(planID: plan) })
        case "disk_space":
          let path = try args.absolutePath("path")
          result = try await response(
            worker.runReadOnly { try $0.diskSpace(at: path.map { URL(fileURLWithPath: $0) }) })
        case "reclaimable_space":
          let age = try args.minutes("older_than_minutes")
          result = try await response(
            worker.run { service, cancelled in
              try service.reclaimable(olderThan: age, cancelled: cancelled)
            })
        case "reclaim_space":
          guard let age = try args.minutes("older_than_minutes") else {
            throw MCPError.invalidParams("Missing older_than_minutes")
          }
          let request = ReclaimRequest(
            olderThan: age, untilFreeBytes: try args.bytes("until_free_bytes"),
            kinds: try args.kinds(), under: try args.absolutePath("under").map {
              URL(fileURLWithPath: $0)
            }, dryRun: try args.bool("dry_run"))
          let report = try await worker.run { service, cancelled in
            try service.reclaim(request, cancelled: cancelled)
          }
          result = try response(report, failed: report.stopReason == .cancelled)
        default: throw MCPError.invalidParams("Unknown tool")
        }
        if let token = params._meta?.progressToken {
          try await server.notify(
            ProgressNotification.message(
              .init(progressToken: token, progress: 1, total: 1, message: "Finished \(params.name)")
            ))
        }
        return result
      } catch let error as MCPError { throw error } catch {
        let message =
          error is CancellationError
          ? "Operation cancelled; retrieve the cleanup receipt if execution began"
          : error.localizedDescription
        return .init(
          content: [.text(message)], structuredContent: .object(["error": .string(message)]),
          isError: true)
      }
    }
    // Ignore POSIX default termination so an executing worker can journal partial
    // effects. SIGKILL/crash is recovered by the core's started-journal contract.
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let signals = [SIGINT, SIGTERM].map { number in
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler {
        Task {
          await transport.disconnect()
          await server.stop()
        }
      }
      source.resume()
      return source
    }
    defer { signals.forEach { $0.cancel() } }
    do {
      try await server.start(transport: transport)
      await server.waitUntilCompleted()
    } catch {
      await transport.disconnect()
      await worker.shutdown()
      throw error
    }
    await transport.disconnect()
    await worker.shutdown()
    await server.stop()
    if let reason = await transport.fault { throw MCPSessionFault(reason: reason) }
  }

  private static func response<T: Codable & Sendable>(_ value: T, failed: Bool = false) throws
    -> CallTool.Result
  {
    let data = try JSONOutput.data(value)
    // Results carry both readable text and structured JSON. Refuse while still in
    // the handler so the client receives a small tool error instead of no response.
    guard data.count <= 4 * 1024 * 1024 else {
      throw CommandError.invalid(
        "Result exceeds the MCP response limit; request a smaller inventory page or selection, or use the CLI"
      )
    }
    let structured = try JSONDecoder().decode(Value.self, from: data)
    return .init(
      content: [.text(String(decoding: data, as: UTF8.self))],
      structuredContent: Optional.some(structured), isError: failed)
  }
}

struct Arguments {
  private let values: [String: Value]
  init(_ values: [String: Value], tool: String) throws {
    let allowed: Set<String>
    switch tool {
    case "status": allowed = []
    case "inventory": allowed = ["cursor", "limit"]
    case "prepare_cleanup": allowed = ["candidate_ids"]
    case "execute_cleanup": allowed = ["plan_id", "host_id"]
    case "cleanup_receipt": allowed = ["plan_id"]
    case "disk_space": allowed = ["path"]
    case "reclaimable_space": allowed = ["older_than_minutes"]
    case "reclaim_space":
      allowed = ["older_than_minutes", "until_free_bytes", "kinds", "under", "dry_run"]
    default: throw MCPError.invalidParams("Unknown tool: \(tool)")
    }
    guard Set(values.keys).isSubset(of: allowed) else {
      throw MCPError.invalidParams("Unexpected argument")
    }
    self.values = values
  }
  func optionalString(_ key: String) throws -> String? {
    guard let value = values[key] else { return nil }
    guard case let .string(text) = value, !text.isEmpty, text.utf8.count <= 4096 else {
      throw MCPError.invalidParams("\(key) must be a nonempty string of at most 4096 bytes")
    }
    return text
  }
  func string(_ key: String) throws -> String {
    guard let value = try optionalString(key) else {
      throw MCPError.invalidParams("Missing \(key)")
    }
    return value
  }
  func absolutePath(_ key: String) throws -> String? {
    guard let path = try optionalString(key) else { return nil }
    guard path.hasPrefix("/") else {
      throw MCPError.invalidParams("\(key) must be an absolute path")
    }
    return path
  }
  /// Minutes from 1 up to one year, returned as seconds.
  func minutes(_ key: String) throws -> TimeInterval? {
    guard let value = values[key] else { return nil }
    guard case let .int(number) = value, (1...MCPAdapter.longestAgeMinutes).contains(number) else {
      throw MCPError.invalidParams(
        "\(key) must be a whole number of minutes from 1 to \(MCPAdapter.longestAgeMinutes)")
    }
    return TimeInterval(number) * 60
  }
  func bytes(_ key: String) throws -> Int64? {
    switch values[key] {
    case nil: return nil
    case let .int(number) where number >= 0: return Int64(number)
    case let .double(number)
    where number >= 0 && number < 9e18 && number.rounded() == number:
      return Int64(number)
    default: throw MCPError.invalidParams("\(key) must be a whole number of bytes, 0 or more")
    }
  }
  func bool(_ key: String) throws -> Bool {
    guard let value = values[key] else { return false }
    guard case let .bool(flag) = value else {
      throw MCPError.invalidParams("\(key) must be true or false")
    }
    return flag
  }
  func kinds() throws -> Set<ArtifactKind>? {
    guard let value = values["kinds"] else { return nil }
    guard case let .array(items) = value, !items.isEmpty else {
      throw MCPError.invalidParams("kinds must be a list of one or more artifact kinds")
    }
    let kinds = try items.map { item -> ArtifactKind in
      guard case let .string(text) = item, let kind = ArtifactKind(rawValue: text),
        Command.supportedKinds.contains(kind)
      else {
        throw MCPError.invalidParams(
          "kinds accepts only: \(Command.supportedKinds.map(\.rawValue).joined(separator: ", "))")
      }
      return kind
    }
    guard Set(kinds).count == kinds.count else {
      throw MCPError.invalidParams("Duplicate kind")
    }
    return Set(kinds)
  }
  func limit() throws -> Int {
    guard let value = values["limit"] else { return 100 }
    guard case let .int(number) = value, (1...200).contains(number) else {
      throw MCPError.invalidParams("limit must be an integer from 1 to 200")
    }
    return number
  }
  func ids() throws -> [String] {
    guard case let .array(values) = values["candidate_ids"], (1...256).contains(values.count) else {
      throw MCPError.invalidParams("candidate_ids requires 1–256 unique IDs")
    }
    let ids = try values.map { value -> String in
      guard case let .string(id) = value, !id.isEmpty, id.utf8.count <= 4096 else {
        throw MCPError.invalidParams("Invalid candidate ID")
      }
      return id
    }
    guard Set(ids).count == ids.count else {
      throw MCPError.invalidParams("Duplicate candidate ID")
    }
    return ids
  }
}
