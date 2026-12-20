import Foundation
import XCTest

@testable import HemdiffCore

/// Answers false to the first calls and true to every call after them, from any thread.
private final class StopAfter: @unchecked Sendable {
  private let lock = NSLock()
  private var remaining: Int

  init(calls: Int) { remaining = calls }

  func callAsFunction() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    remaining -= 1
    return remaining < 0
  }
}

final class TempLeftoversTests: XCTestCase {
  private var temp: URL!
  private var outside: URL!

  private let exitedOwner: Int32 = 49061
  private let runningOwner: Int32 = 51725

  override func setUpWithError() throws {
    let base = PathSafety.physicalSystemPath(
      FileManager.default.temporaryDirectory.appendingPathComponent(
        "hemdiff-leftovers-\(UUID().uuidString)"))
    temp = base.appendingPathComponent("T", isDirectory: true)
    outside = base.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: temp.deletingLastPathComponent())
  }

  private func modelName(
    owner: Int32, id: String = "92378205-028E-4A3E-B147-32090A52F9E9", ending: String
  ) -> String {
    "onnxruntime-\(id)-\(owner)-00001176294B5EE5.model.\(ending)"
  }

  @discardableResult
  private func makeFile(_ name: String, bytes: Int = 4096, in folder: URL? = nil) throws -> URL {
    let url = (folder ?? temp).appendingPathComponent(name)
    try Data(repeating: 7, count: bytes).write(to: url)
    return url
  }

  /// A compiled model folder: two files at the top and one in a folder inside.
  @discardableResult
  private func makeFolder(_ name: String, in folder: URL? = nil) throws -> URL {
    let url = (folder ?? temp).appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(
      at: url.appendingPathComponent("model"), withIntermediateDirectories: true)
    try makeFile("coremldata.bin", in: url)
    try makeFile("model.espresso.net", in: url)
    try makeFile("weights", bytes: 65_536, in: url.appendingPathComponent("model"))
    return url
  }

  private func exists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
  }

  /// The allocated bytes of a file, or of a folder and everything in it. A folder counts
  /// its own blocks too, because some file systems give a folder a block.
  private func bytesOnDisk(_ url: URL) -> Int64 {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return 0 }
    var bytes = Int64(info.st_blocks) * 512
    if info.st_mode & S_IFMT == S_IFDIR {
      for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] {
        bytes += bytesOnDisk(url.appendingPathComponent(name))
      }
    }
    return bytes
  }

  /// Only `runningOwner` runs.
  private func leftovers() -> TempLeftovers {
    let running = runningOwner
    return TempLeftovers(folder: temp, isRunning: { $0 == running })
  }

  // MARK: Names

  func testNamesOfOnnxRuntimeModelsGiveTheirProcessID() {
    for ending in ["mlmodel", "mlmodelc", "mlpackage"] {
      let name = modelName(owner: 49061, ending: ending)
      XCTAssertEqual(LeftoverKind.onnxRuntimeModel.ownerProcessID(inName: name), 49061, name)
      XCTAssertEqual(LeftoverKind.match(name)?.kind, .onnxRuntimeModel, name)
    }
    XCTAssertEqual(
      LeftoverKind.match(
        "onnxruntime-fcf0aa41-a18e-4e87-9f46-3a75bc6445c2-7-1f.model.mlmodel")?.owner, 7)
  }

  func testOtherNamesAreNotLeftovers() {
    let valid = modelName(owner: 49061, ending: "mlmodelc")
    for name in [
      "onnxruntime-.model.mlmodelc",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E9.model.mlmodelc",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E9-00001176294B5EE5.model.mlmodelc",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E9-0-00001176294B5EE5.model.mlmodelc",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E9--49061-00001176294B5EE5.model.mlmodelc",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E9-49061-1-00001176294B5EE5.model.mlmodelc",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E9-4906x-00001176294B5EE5.model.mlmodelc",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E9-99999999999-00001176294B5EE5.model.mlmodelc",
      "onnxruntime-9237820G-028E-4A3E-B147-32090A52F9E9-49061-00001176294B5EE5.model.mlmodelc",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E-49061-00001176294B5EE5.model.mlmodelc",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E9-４９０６１-00001176294B5EE5.model.mlmodelc",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E9-49061-00001176294B5EE5.model.mlmodelc.bak",
      "onnxruntime-92378205-028E-4A3E-B147-32090A52F9E9-49061-00001176294B5EE5.mlmodelc",
      "92378205-028E-4A3E-B147-32090A52F9E9-49061-00001176294B5EE5.model.mlmodelc",
      "my-" + valid, valid + "/", "onnxruntime", "", "model.mlmodelc",
    ] {
      XCTAssertNil(LeftoverKind.match(name), name)
    }
  }

  // MARK: Find

  func testFindsTheModelsOfAnExitedProgramAndKeepsThoseOfARunningOne() throws {
    try makeFile(modelName(owner: exitedOwner, ending: "mlmodel"))
    try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    try makeFile(modelName(owner: runningOwner, ending: "mlmodel"))
    try makeFolder(modelName(owner: runningOwner, ending: "mlmodelc"))
    try makeFolder("playwright_chromiumdev_profile-abc123")
    try makeFile("tmp.Ab12Cd")

    let scan = try leftovers().find()

    XCTAssertEqual(
      Set(scan.leftovers.map(\.name)),
      [modelName(owner: exitedOwner, ending: "mlmodel"), modelName(owner: exitedOwner, ending: "mlmodelc")])
    XCTAssertEqual(Set(scan.leftovers.map(\.ownerProcessID)), [exitedOwner])
    XCTAssertEqual(scan.inUseItems, 2)
    XCTAssertEqual(scan.leftovers.first { $0.isFolder }?.name, modelName(owner: exitedOwner, ending: "mlmodelc"))
  }

  func testALinkWithALeftoverNameIsNotALeftover() throws {
    let victim = try makeFolder("victim", in: outside)
    try FileManager.default.createSymbolicLink(
      at: temp.appendingPathComponent(modelName(owner: exitedOwner, ending: "mlmodelc")),
      withDestinationURL: victim)

    XCTAssertTrue(try leftovers().find().leftovers.isEmpty)
  }

  func testATempFolderBehindALinkIsRefused() throws {
    try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    let link = temp.deletingLastPathComponent().appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: temp)

    XCTAssertThrowsError(try TempLeftovers(folder: link, isRunning: { _ in false }).find())
  }

  func testAProcessThatExitedIsNotRunning() throws {
    XCTAssertTrue(TempLeftovers.processIsRunning(ProcessInfo.processInfo.processIdentifier))
    XCTAssertTrue(TempLeftovers.processIsRunning(1))
    XCTAssertTrue(TempLeftovers.processIsRunning(0))
    XCTAssertTrue(TempLeftovers.processIsRunning(-1))

    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try child.run()
    child.waitUntilExit()
    XCTAssertFalse(TempLeftovers.processIsRunning(child.processIdentifier))
  }

  // MARK: Measure

  func testAGroupCountsEveryLeftoverAndWhatIsInsideAFolder() throws {
    try makeFile(modelName(owner: exitedOwner, ending: "mlmodel"), bytes: 8192)
    let folder = try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    try makeFolder(modelName(owner: runningOwner, ending: "mlmodelc"))
    let inside = try FastFilesystem.measureDirectory(atPath: folder.path).bytes
    XCTAssertGreaterThan(inside, 65_536)

    let temp = leftovers()
    let groups = temp.groups(of: try temp.find().leftovers)

    XCTAssertEqual(groups.count, 1)
    XCTAssertEqual(groups.first?.kind, .onnxRuntimeModel)
    XCTAssertEqual(groups.first?.title, "ONNX Runtime models")
    XCTAssertEqual(groups.first?.items, 2)
    XCTAssertEqual(groups.first?.allocatedBytes, inside + 8192)
    XCTAssertNotNil(groups.first?.newestWrite)
    XCTAssertTrue(temp.groups(of: []).isEmpty)
  }

  // MARK: Remove

  func testRemovesLeftoversAndNothingElse() throws {
    let file = try makeFile(modelName(owner: exitedOwner, ending: "mlmodel"))
    let folder = try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    let runningFile = try makeFile(modelName(owner: runningOwner, ending: "mlmodel"))
    let runningFolder = try makeFolder(modelName(owner: runningOwner, ending: "mlmodelc"))
    let other = try makeFolder("playwright_chromiumdev_profile-abc123")
    let temp = leftovers()
    let scan = try temp.find()
    let bytes = bytesOnDisk(file) + bytesOnDisk(folder)

    let removal = temp.remove(scan.leftovers)

    XCTAssertEqual(removal.removedItems, 2)
    XCTAssertEqual(removal.removedBytes, bytes)
    XCTAssertEqual(removal.inUseItems, 0)
    XCTAssertEqual(removal.failures, [:])
    XCTAssertFalse(removal.cancelled)
    XCTAssertFalse(exists(file))
    XCTAssertFalse(exists(folder))
    XCTAssertTrue(exists(runningFile))
    XCTAssertTrue(exists(runningFolder.appendingPathComponent("model/weights")))
    XCTAssertTrue(exists(other.appendingPathComponent("model/weights")))
  }

  func testRemovesManyLeftoversOnSeveralThreads() throws {
    for index in 0..<40 {
      let id = String(format: "%08X-028E-4A3E-B147-32090A52F9E9", index)
      try makeFile(modelName(owner: exitedOwner, id: id, ending: "mlmodel"))
      try makeFolder(modelName(owner: exitedOwner, id: id, ending: "mlmodelc"))
    }
    let kept = try makeFolder(modelName(owner: runningOwner, ending: "mlmodelc"))
    let temp = leftovers()
    let scan = try temp.find()
    XCTAssertEqual(scan.leftovers.count, 80)

    let removal = temp.remove(scan.leftovers)

    XCTAssertEqual(removal.removedItems, 80)
    XCTAssertEqual(removal.failures, [:])
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.temp.path), [kept.lastPathComponent])
  }

  func testAProgramThatRunsAgainKeepsItsFiles() throws {
    let file = try makeFile(modelName(owner: exitedOwner, ending: "mlmodel"))
    let folder = try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    let scan = try leftovers().find()
    XCTAssertEqual(scan.leftovers.count, 2)

    // A new process got the ID between the scan and the delete.
    let removal = TempLeftovers(folder: temp, isRunning: { _ in true }).remove(scan.leftovers)

    XCTAssertEqual(removal.removedItems, 0)
    XCTAssertEqual(removal.inUseItems, 2)
    XCTAssertTrue(exists(file))
    XCTAssertTrue(exists(folder.appendingPathComponent("model/weights")))
  }

  func testAnEntryThatWasReplacedStays() throws {
    let fileName = modelName(owner: exitedOwner, ending: "mlmodel")
    let folderName = modelName(owner: exitedOwner, ending: "mlmodelc")
    let file = try makeFile(fileName)
    let folder = try makeFolder(folderName)
    let temp = leftovers()
    let scan = try temp.find()

    // Renamed first, so the new entries cannot get the old ones' file numbers.
    try FileManager.default.moveItem(at: file, to: outside.appendingPathComponent("old-file"))
    try FileManager.default.moveItem(at: folder, to: outside.appendingPathComponent("old-folder"))
    try makeFile(fileName)
    try makeFolder(folderName)

    let removal = temp.remove(scan.leftovers)

    XCTAssertEqual(removal.removedItems, 0)
    XCTAssertEqual(Set(removal.failures.keys), [fileName, folderName])
    XCTAssertTrue(exists(file))
    XCTAssertTrue(exists(folder.appendingPathComponent("model/weights")))
  }

  func testALinkPutInPlaceOfALeftoverIsNotFollowed() throws {
    let name = modelName(owner: exitedOwner, ending: "mlmodelc")
    let folder = try makeFolder(name)
    let victim = try makeFolder("victim", in: outside)
    let temp = leftovers()
    let scan = try temp.find()

    try FileManager.default.removeItem(at: folder)
    try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: victim)

    let removal = temp.remove(scan.leftovers)

    XCTAssertEqual(removal.removedItems, 0)
    XCTAssertEqual(Array(removal.failures.keys), [name])
    XCTAssertTrue(exists(victim.appendingPathComponent("model/weights")))
    XCTAssertTrue(exists(folder))
  }

  func testALinkInsideALeftoverIsRemovedAndItsTargetStays() throws {
    let folder = try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    let victim = try makeFolder("victim", in: outside)
    try FileManager.default.createSymbolicLink(
      at: folder.appendingPathComponent("analytics"), withDestinationURL: victim)
    let temp = leftovers()

    let removal = temp.remove(try temp.find().leftovers)

    XCTAssertEqual(removal.removedItems, 1)
    XCTAssertFalse(exists(folder))
    XCTAssertTrue(exists(victim.appendingPathComponent("model/weights")))
  }

  func testALeftoverThatIsAlreadyGoneCountsAsRemoved() throws {
    let file = try makeFile(modelName(owner: exitedOwner, ending: "mlmodel"))
    let folder = try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    let temp = leftovers()
    let scan = try temp.find()
    try FileManager.default.removeItem(at: file)
    try FileManager.default.removeItem(at: folder)

    let removal = temp.remove(scan.leftovers)

    XCTAssertEqual(removal.removedItems, 2)
    XCTAssertEqual(removal.removedBytes, 0)
    XCTAssertEqual(removal.failures, [:])
  }

  func testALeftoverThatHoldsARepositoryStays() throws {
    let name = modelName(owner: exitedOwner, ending: "mlmodelc")
    let folder = try makeFolder(name)
    try FileManager.default.createDirectory(
      at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true)
    let temp = leftovers()

    let removal = temp.remove(try temp.find().leftovers)

    XCTAssertEqual(removal.removedItems, 0)
    XCTAssertEqual(Array(removal.failures.keys), [name])
    XCTAssertTrue(exists(folder.appendingPathComponent("model/weights")))
  }

  func testAStoppedRemovalDeletesNothingMore() throws {
    let folder = try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    let temp = leftovers()

    let removal = temp.remove(try temp.find().leftovers, cancelled: { true })

    XCTAssertTrue(removal.cancelled)
    XCTAssertEqual(removal.removedItems, 0)
    XCTAssertTrue(exists(folder.appendingPathComponent("model/weights")))
  }

  func testARemovalStoppedInsideAFolderCountsWhatItDeleted() throws {
    let folder = try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    for index in 0..<2000 { try makeFile("weight-\(index)", bytes: 8192, in: folder) }
    let temp = leftovers()
    let scan = try temp.find()
    let before = try FastFilesystem.measureDirectory(atPath: folder.path).bytes
    let stop = StopAfter(calls: 7)

    let removal = temp.remove(scan.leftovers, cancelled: { stop() })

    let after = try FastFilesystem.measureDirectory(atPath: folder.path).bytes
    XCTAssertTrue(removal.cancelled)
    XCTAssertEqual(removal.removedItems, 0)
    XCTAssertEqual(removal.failures, [:])
    XCTAssertGreaterThan(removal.removedBytes, 0)
    XCTAssertGreaterThan(after, 0)
    XCTAssertEqual(removal.removedBytes, before - after)
    // What is left is still a leftover, so the next removal finishes it.
    XCTAssertEqual(temp.remove(try temp.find().leftovers).removedItems, 1)
    XCTAssertFalse(exists(folder))
  }

  func testAFileWithASecondNameFreesNothingAndKeepsItsData() throws {
    let kept = try makeFile("kept", bytes: 1_048_576, in: outside)
    let name = modelName(owner: exitedOwner, ending: "mlmodel")
    XCTAssertEqual(link(kept.path, temp.appendingPathComponent(name).path), 0)
    let temp = leftovers()
    let scan = try temp.find()
    XCTAssertEqual(scan.leftovers.map(\.name), [name])

    XCTAssertEqual(temp.groups(of: scan.leftovers).first?.allocatedBytes, 0)
    let removal = temp.remove(scan.leftovers)

    XCTAssertEqual(removal.removedItems, 1)
    XCTAssertEqual(removal.removedBytes, 0)
    XCTAssertFalse(exists(self.temp.appendingPathComponent(name)))
    XCTAssertEqual(try Data(contentsOf: kept).count, 1_048_576)
  }

  // MARK: Report

  func testADryRunReportsWhatADeleteWouldRemoveAndDeletesNothing() throws {
    let file = try makeFile(modelName(owner: exitedOwner, ending: "mlmodel"))
    let folder = try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    try makeFile(modelName(owner: runningOwner, ending: "mlmodel"))
    let running = runningOwner

    let report = try LeftoverReport.make(
      in: temp, deleting: true, dryRun: true, isRunning: { $0 == running })

    XCTAssertEqual(report.folder, temp.path)
    XCTAssertEqual(report.folderBytes, try FastFilesystem.measureDirectory(atPath: temp.path).bytes)
    XCTAssertGreaterThan(report.folderBytes, report.deletableBytes)
    XCTAssertEqual(report.deletableItems, 2)
    XCTAssertEqual(report.inUseItems, 1)
    XCTAssertTrue(report.dryRun)
    XCTAssertEqual(report.removal?.removedItems, 2)
    XCTAssertEqual(report.removal?.removedBytes, report.deletableBytes)
    XCTAssertGreaterThan(report.deletableBytes, 65_536)
    XCTAssertTrue(exists(file))
    XCTAssertTrue(exists(folder))
  }

  func testAReportDeletesOnlyWhenAsked() throws {
    let folder = try makeFolder(modelName(owner: exitedOwner, ending: "mlmodelc"))
    let running = runningOwner

    let looked = try LeftoverReport.make(in: temp, isRunning: { $0 == running })
    XCTAssertNil(looked.removal)
    XCTAssertEqual(looked.deletableItems, 1)
    XCTAssertTrue(exists(folder))
    let bytes = bytesOnDisk(folder)

    let deleted = try LeftoverReport.make(in: temp, deleting: true, isRunning: { $0 == running })
    XCTAssertEqual(deleted.removal?.removedItems, 1)
    XCTAssertEqual(deleted.removal?.removedBytes, bytes)
    XCTAssertFalse(deleted.dryRun)
    XCTAssertFalse(exists(folder))
  }

  func testASystemWithoutAUserTempFolderHasNoLeftovers() throws {
    let report = try LeftoverReport.make(in: nil, deleting: true)

    XCTAssertNil(report.folder)
    XCTAssertEqual(report.folderBytes, 0)
    XCTAssertEqual(report.deletableItems, 0)
    XCTAssertEqual(report.removal, LeftoverRemoval())
  }

  #if os(macOS)
    func testTheUserTempFolderOnAMacIsTheSystemsOwn() throws {
      let folder = try XCTUnwrap(TempLeftovers.userTempFolder)
      XCTAssertTrue(folder.path.hasPrefix("/var/folders/"), folder.path)
      XCTAssertEqual(folder.lastPathComponent, "T")
      XCTAssertTrue(TempLeftovers(folder: folder).folder.path.hasPrefix("/private/var/folders/"))
    }
  #else
    func testOtherSystemsHaveNoUserTempFolder() {
      XCTAssertNil(TempLeftovers.userTempFolder)
    }
  #endif
}
