import Foundation
import HemdiffCore

public enum CommandError: Error, LocalizedError {
  case invalid(String)
  public var errorDescription: String? {
    if case let .invalid(message) = self { message } else { nil }
  }
}

public struct Command: Sendable {
  public enum Operation: Equatable, Sendable {
    case help, version, status, rootsList
    case rootsAdd(String)
    case rootsRemove(String)
    case grant(String, Set<ArtifactKind>)
    case revoke(String, Set<ArtifactKind>?)
    case inventory
    case plan([String])
    case execute(String, String)
    case receipt(String)
    case mcp
    case space(String?)
    case reclaimable(TimeInterval?)
    case reclaim(ReclaimRequest)
    case minimumAge(TimeInterval?)
    /// The leftovers in the temp folder. With `deleting` they are deleted, and with
    /// `dryRun` too the report says what a delete would remove.
    case leftovers(deleting: Bool, dryRun: Bool)
  }
  public let stateDirectory: URL?
  public let operation: Operation
  public static let version = "0.1.0"
  public static let supportedKinds = ArtifactKind.allCases.filter { !$0.isKnownContainerArtifact }
  public static var help: String {
    """
    Hemdiff — inspect and reclaim developer build artifacts

    Usage: hemdiff [--state-directory PATH] COMMAND
      status                         Host identity, roots and permissions
      roots list                     Configured read scopes
      roots add ABSOLUTE_PATH        Add read scope (does not permit deletion)
      roots remove ROOT_ID           Remove scope and its permissions
      permissions grant ROOT_ID KIND [KIND...]
      permissions revoke ROOT_ID [KIND...]
      inventory                      Recognized artifacts in configured roots
      plan CANDIDATE_ID [ID...]       Prepare an expiring exact cleanup plan
      execute PLAN_ID --host HOST_ID  Execute under current root permissions
      receipt PLAN_ID                Retrieve the persisted cleanup outcome
      space [ABSOLUTE_PATH]          Size and free space of the disk (default: home folder)
      reclaimable [--older-than DURATION]
                                     Permitted build output, counted by age of the last write
      reclaim --older-than DURATION [--until-free SIZE] [--kind KIND]...
              [--under ABSOLUTE_PATH] [--dry-run]
                                     Delete permitted build output that nothing wrote to
                                     for DURATION, oldest first
      policy minimum-age DURATION|none
                                     Keep agents away from build output written more recently
      leftovers                      Files in the temp folder whose program has exited
      leftovers reclaim [--dry-run]  Delete those files
      mcp                            MCP server on stdin/stdout
      --help | --version

    Kinds: \(supportedKinds.map(\.rawValue).joined(separator: ", "))
    DURATION: a whole number with s, m, h or d, for example 90s, 30m, 2h or 7d.
    SIZE: bytes, or a whole number with KB, MB, GB or TB, for example 500MB or 20GB.

    Operations emit JSON. Root configuration is read-only until explicitly granted.
    Agent tools cannot configure roots or grant permission. --state-directory is
    for isolated tests or local administration; never accept it from tool arguments.
    Build output must be idle and unchanged for at least 30 seconds before cleanup,
    or for the minimum age set with policy minimum-age when that is longer.
    A leftover has the process ID of its program in its name. It is deleted only
    when no process with that ID runs. Leftovers are found on a Mac only.
    """
  }

  /// Seconds in a duration such as "90s", "30m", "2h" or "7d". Nil for any other text.
  public static func seconds(_ text: String) -> TimeInterval? {
    let units: [Character: Double] = ["s": 1, "m": 60, "h": 3_600, "d": 86_400]
    guard let unit = text.last, let factor = units[unit] else { return nil }
    let digits = text.dropLast()
    guard (1...9).contains(digits.count), digits.allSatisfy({ $0 >= "0" && $0 <= "9" }),
      let value = Int(digits)
    else { return nil }
    return Double(value) * factor
  }

  /// Bytes in a size such as "1048576", "500MB" or "20GB". Units are decimal. Nil for any other text.
  public static func bytes(_ text: String) -> Int64? {
    let units: [(String, Int64)] = [
      ("TB", 1_000_000_000_000), ("GB", 1_000_000_000), ("MB", 1_000_000), ("KB", 1_000), ("B", 1),
    ]
    let upper = text.uppercased()
    let (digits, factor) =
      units.first { upper.hasSuffix($0.0) }.map { (upper.dropLast($0.0.count), $0.1) }
      ?? (Substring(upper), 1)
    guard (1...15).contains(digits.count), digits.allSatisfy({ $0 >= "0" && $0 <= "9" }),
      let value = Int64(digits)
    else { return nil }
    let (result, overflow) = value.multipliedReportingOverflow(by: factor)
    return overflow ? nil : result
  }

  public init(arguments: [String]) throws {
    var args = arguments
    var state: URL?
    if args.first == "--state-directory" {
      guard args.count >= 3, args[1].hasPrefix("/"), args[1].utf8.count <= 4096 else {
        throw CommandError.invalid("--state-directory requires an absolute path and a command")
      }
      state = URL(fileURLWithPath: args[1])
      args.removeFirst(2)
    }
    stateDirectory = state
    func fail() -> CommandError { .invalid("Invalid command or arguments. Run hemdiff --help.") }
    func kinds(_ values: ArraySlice<String>) throws -> Set<ArtifactKind> {
      let parsed = try values.map { value -> ArtifactKind in
        guard let kind = ArtifactKind(rawValue: value), Self.supportedKinds.contains(kind) else {
          throw CommandError.invalid("Unsupported artifact kind: \(value)")
        }
        return kind
      }
      guard Set(parsed).count == parsed.count else { throw fail() }
      return Set(parsed)
    }
    guard args.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4096 }), args.count <= 260 else {
      throw fail()
    }
    switch args.first {
    case nil, "--help", "help":
      guard args.count <= 1 else { throw fail() }
      operation = .help
    case "--version":
      guard args.count == 1 else { throw fail() }
      operation = .version
    case "status":
      guard args.count == 1 else { throw fail() }
      operation = .status
    case "inventory":
      guard args.count == 1 else { throw fail() }
      operation = .inventory
    case "mcp":
      guard args.count == 1 else { throw fail() }
      operation = .mcp
    case "roots":
      if args == ["roots", "list"] {
        operation = .rootsList
      } else if args.count == 3 && args[1] == "add" && args[2].hasPrefix("/") {
        operation = .rootsAdd(args[2])
      } else if args.count == 3 && args[1] == "remove" {
        operation = .rootsRemove(args[2])
      } else {
        throw fail()
      }
    case "permissions":
      guard args.count >= 3 else { throw fail() }
      if args[1] == "grant", args.count >= 4 {
        operation = .grant(args[2], try kinds(args.dropFirst(3)))
      } else if args[1] == "revoke" {
        operation = .revoke(args[2], args.count == 3 ? nil : try kinds(args.dropFirst(3)))
      } else {
        throw fail()
      }
    case "plan":
      guard args.count >= 2 && args.count <= 257 else { throw fail() }
      operation = .plan(Array(args.dropFirst()))
    case "execute":
      guard args.count == 4 && args[2] == "--host" else { throw fail() }
      operation = .execute(args[1], args[3])
    case "receipt":
      guard args.count == 2 else { throw fail() }
      operation = .receipt(args[1])
    case "space":
      guard args.count <= 2 else { throw fail() }
      if args.count == 2 {
        guard args[1].hasPrefix("/") else {
          throw CommandError.invalid("hemdiff space needs an absolute path, such as /Users/you.")
        }
        operation = .space(args[1])
      } else {
        operation = .space(nil)
      }
    case "reclaimable":
      if args.count == 1 {
        operation = .reclaimable(nil)
      } else if args.count == 3 && args[1] == "--older-than" {
        operation = .reclaimable(try Self.duration(args[2]))
      } else {
        throw fail()
      }
    case "reclaim":
      operation = .reclaim(try Self.reclaimRequest(args.dropFirst(), kinds: kinds))
    case "leftovers":
      if args.count == 1 {
        operation = .leftovers(deleting: false, dryRun: false)
      } else if args == ["leftovers", "reclaim"] {
        operation = .leftovers(deleting: true, dryRun: false)
      } else if args == ["leftovers", "reclaim", "--dry-run"] {
        operation = .leftovers(deleting: true, dryRun: true)
      } else {
        throw CommandError.invalid(
          "hemdiff leftovers accepts reclaim, or reclaim --dry-run. Run hemdiff --help.")
      }
    case "policy":
      guard args.count == 3, args[1] == "minimum-age" else { throw fail() }
      if args[2] == "none" {
        operation = .minimumAge(nil)
      } else {
        let seconds = try Self.duration(args[2])
        guard seconds <= AgentArtifactService.longestMinimumAge else {
          throw CommandError.invalid("The minimum age can be at most 30 days (30d).")
        }
        operation = .minimumAge(seconds)
      }
    default: throw fail()
    }
  }
}

extension Command {
  static func duration(_ text: String) throws -> TimeInterval {
    guard let seconds = seconds(text) else {
      throw CommandError.invalid(
        "\(text) is not a duration. Write a whole number with s, m, h or d, such as 30m or 7d.")
    }
    return seconds
  }

  static func reclaimRequest(
    _ args: ArraySlice<String>, kinds: (ArraySlice<String>) throws -> Set<ArtifactKind>
  ) throws -> ReclaimRequest {
    var olderThan: TimeInterval?
    var untilFree: Int64?
    var selectedKinds: [String] = []
    var under: URL?
    var dryRun = false
    var rest = args
    func repeated(_ flag: String) -> CommandError {
      .invalid("hemdiff reclaim accepts \(flag) once.")
    }
    while let flag = rest.popFirst() {
      if flag == "--dry-run" {
        guard !dryRun else { throw repeated(flag) }
        dryRun = true
        continue
      }
      guard ["--older-than", "--until-free", "--kind", "--under"].contains(flag) else {
        throw CommandError.invalid("hemdiff reclaim does not know \(flag). Run hemdiff --help.")
      }
      guard let value = rest.popFirst() else {
        throw CommandError.invalid("\(flag) needs a value. Run hemdiff --help.")
      }
      switch flag {
      case "--older-than":
        guard olderThan == nil else { throw repeated(flag) }
        olderThan = try duration(value)
      case "--until-free":
        guard untilFree == nil else { throw repeated(flag) }
        guard let size = bytes(value) else {
          throw CommandError.invalid(
            "\(value) is not a size. Write bytes, or a whole number with KB, MB, GB or TB, such as 20GB.")
        }
        untilFree = size
      case "--kind":
        selectedKinds.append(value)
      default:
        guard under == nil else { throw repeated(flag) }
        guard value.hasPrefix("/") else {
          throw CommandError.invalid("--under needs an absolute path, such as /Users/you/Projects.")
        }
        under = URL(fileURLWithPath: value)
      }
    }
    guard let olderThan else {
      throw CommandError.invalid(
        "hemdiff reclaim needs --older-than, such as --older-than 30m. It deletes only build output that nothing wrote to for that long.")
    }
    guard olderThan >= 60 else {
      throw CommandError.invalid("--older-than must be at least one minute (1m).")
    }
    return ReclaimRequest(
      olderThan: olderThan, untilFreeBytes: untilFree,
      kinds: selectedKinds.isEmpty ? nil : try kinds(selectedKinds[...]), under: under,
      dryRun: dryRun)
  }
}

public enum JSONOutput {
  public static func data<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return try encoder.encode(value)
  }
  public static func write<T: Encodable>(_ value: T) throws {
    FileHandle.standardOutput.write(try data(value) + Data([10]))
  }
}
