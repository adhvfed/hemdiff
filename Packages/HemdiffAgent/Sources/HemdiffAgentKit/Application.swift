import Foundation
import HemdiffCore

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

public enum Application {
  public static func run(arguments: [String]) async -> Int32 {
    do {
      let command = try Command(arguments: arguments)
      switch command.operation {
      case .help:
        print(Command.help)
        return 0
      case .version:
        print("hemdiff \(Command.version)")
        return 0
      case let .leftovers(deleting, dryRun):
        // Leftovers are outside the configured roots, so this needs no state folder.
        let report = try LeftoverReport.make(deleting: deleting, dryRun: dryRun)
        try JSONOutput.write(report)
        return (report.removal?.failures.isEmpty ?? true) ? 0 : 2
      default: break
      }
      let worker = ServiceWorker(
        directory: command.stateDirectory ?? AgentArtifactService.defaultStateDirectory)
      if command.operation == .mcp {
        do {
          try await MCPAdapter.run(worker: worker)
        } catch let fault as MCPSessionFault {
          // Stdout carries only protocol messages, so the reason goes to stderr as plain text.
          FileHandle.standardError.write(Data((fault.localizedDescription + "\n").utf8))
          return 1
        }
        return 0
      }
      signal(SIGINT, SIG_IGN)
      signal(SIGTERM, SIG_IGN)
      let signals = [SIGINT, SIGTERM].map { number in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { Task { await worker.shutdown() } }
        source.resume()
        return source
      }
      defer { signals.forEach { $0.cancel() } }
      let output = try await worker.run { service, cancelled -> (data: Data, code: Int32) in
        func result<T: Encodable>(_ value: T, code: Int32 = 0) throws -> (Data, Int32) {
          (try JSONOutput.data(value), code)
        }
        switch command.operation {
        case .status, .rootsList: return try result(service.status())
        case let .rootsAdd(path):
          return try result(service.configureRoot(URL(fileURLWithPath: path)))
        case let .rootsRemove(id):
          try service.removeRoot(id)
          return try result(service.status())
        case let .grant(id, kinds):
          try service.grant(rootID: id, kinds: kinds)
          return try result(service.status())
        case let .revoke(id, kinds):
          try service.revoke(rootID: id, kinds: kinds)
          return try result(service.status())
        case .inventory:
          let inventory = try service.inventory(cancelled: cancelled)
          return try result(inventory, code: inventory.cancelled ? 130 : 0)
        case let .plan(ids):
          return try result(service.prepare(candidateIDs: ids, cancelled: cancelled))
        case let .execute(id, host):
          let receipt = try service.execute(planID: id, expectedHostID: host, cancelled: cancelled)
          return try result(receipt, code: receipt.outcome == .completed ? 0 : 2)
        case let .receipt(id): return try result(service.receipt(planID: id))
        case let .space(path):
          return try result(service.diskSpace(at: path.map { URL(fileURLWithPath: $0) }))
        case let .reclaimable(age):
          return try result(service.reclaimable(olderThan: age, cancelled: cancelled))
        case let .reclaim(request):
          let report = try service.reclaim(request, cancelled: cancelled)
          return try result(report, code: report.stopReason == .cancelled ? 130 : 0)
        case let .minimumAge(seconds):
          try service.setMinimumAge(seconds)
          return try result(service.status())
        default: throw CommandError.invalid("Unsupported operation")
        }
      }
      FileHandle.standardOutput.write(output.data + Data([10]))
      await worker.shutdown()
      return output.code
    } catch {
      let message =
        error is CancellationError
        ? "Operation cancelled; retrieve the receipt if cleanup began" : error.localizedDescription
      let data =
        (try? JSONOutput.data(["error": message])) ?? Data("{\"error\":\"Hemdiff failed\"}".utf8)
      FileHandle.standardError.write(data + Data([10]))
      return error is CancellationError ? 130 : 1
    }
  }
}
