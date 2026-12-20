import Foundation
import SQLite3
import XCTest
@testable import DiskSift

final class ContentIndexUpdateTests: XCTestCase {
    func testRemovalUpdatesAllDescendantsWithoutMatchingSimilarNames() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("index-test-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let index = try ContentIndex(path: path, create: true)
        for name in ["/root/a%_", "/root/a%_/nested/file", "/root/a%_other", "/root/aX_"] {
            try index.append(ContentItem(path: name, kind: .other, allocatedBytes: 10, modifiedAt: nil, isPackage: false))
        }
        try index.finish()
        XCTAssertTrue(try index.remove(paths: ["/root/a%_"]))
        XCTAssertFalse(try index.remove(paths: ["/root/a%_"]))
        let inventory = try index.inventory()
        XCTAssertEqual(inventory.count, 2)
        XCTAssertEqual(inventory.allocatedBytes, 20)
        XCTAssertEqual(Set(inventory.summaries.flatMap(\.largestItems).map(\.path)), ["/root/a%_other", "/root/aX_"])
    }

    func testAPageLeavesOutTheFilesOfMoreThanAThousandDeletedFolders() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("index-test-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let index = try ContentIndex(path: path, create: true)
        for name in ["/root/kept/file", "/root/deleted-7/file", "/root/deleted-1499/nested/file"] {
            try index.append(ContentItem(path: name, kind: .other, allocatedBytes: 10, modifiedAt: nil, isPackage: false))
        }
        try index.finish()
        let deleted = (0..<1500).map { "/root/deleted-\($0)" }

        let page = try index.page(kinds: [], search: "", order: .size, offset: 0, limit: 10, excluding: deleted)

        XCTAssertEqual(page.items.map(\.path), ["/root/kept/file"])
    }

    func testReclassificationUsesIndexWithoutReadingMissingFilesAndRunsOnlyOnce() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("index-test-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let index = try ContentIndex(path: path, create: true)
        try index.append(ContentItem(path: "/not-present/libtorch.dylib", kind: .other, allocatedBytes: 4096, modifiedAt: nil, isPackage: false))
        try index.finish()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version=0", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        XCTAssertTrue(try index.reclassifyIfNeeded())
        XCTAssertFalse(try index.reclassifyIfNeeded())
        let inventory = try index.inventory()
        XCTAssertEqual(inventory.summaries.first?.kind, .binaries)
        XCTAssertEqual(inventory.allocatedBytes, 4096)
        XCTAssertEqual(inventory.summaries.first?.largestItems.first?.kind, .binaries)
    }

    func testLegacySnapshotRemovalKeepsUnrelatedItems() {
        var builder = ContentInventoryBuilder()
        builder.record(ContentItem(path: "/root/log", kind: .logs, allocatedBytes: 20, modifiedAt: nil, isPackage: false))
        builder.record(ContentItem(path: "/root/photo", kind: .images, allocatedBytes: 10, modifiedAt: nil, isPackage: false))
        let updated = builder.inventory.removing(paths: ["/root/log"])
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated.allocatedBytes, 10)
        XCTAssertEqual(updated.summaries.first?.kind, .images)
    }

    func testNativeColumnsRoundTripFileStampAndSearchOrder() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("index-native-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let stamp = FileStamp(
            device: 16777234,
            inode: 987654321,
            size: 12345,
            modifiedSeconds: 1700000100,
            modifiedNanos: 123456789,
            changedSeconds: 1700000200,
            changedNanos: 987654321
        )
        let modified = Date(timeIntervalSince1970: 1700000100.123)
        let index = try ContentIndex(path: path, create: true)
        try index.appendBatch([
            ContentItem(path: "/root/movie.mp4", kind: .video, allocatedBytes: 8192, modifiedAt: modified, isPackage: false, stamp: stamp),
            ContentItem(path: "/root/App.app", kind: .applications, allocatedBytes: 16384, modifiedAt: nil, isPackage: true, stamp: nil),
        ])
        try index.finish()

        let bySize = try index.page(kinds: [], search: "", order: .size, offset: 0, limit: 10)
        XCTAssertEqual(bySize.count, 2)
        XCTAssertEqual(bySize.items.map(\.path), ["/root/App.app", "/root/movie.mp4"])
        XCTAssertEqual(bySize.items[0].isPackage, true)
        XCTAssertNil(bySize.items[0].stamp)
        XCTAssertEqual(bySize.items[1].stamp, stamp)
        XCTAssertEqual(bySize.items[1].isPackage, false)

        let searched = try index.page(kinds: [.video], search: "movie", order: .modified, offset: 0, limit: 10)
        XCTAssertEqual(searched.count, 1)
        XCTAssertEqual(searched.items.first?.stamp, stamp)
    }

    func testLegacyBlobSchemaStillReadsCleanly() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("index-legacy-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        let legacyItem = ContentItem(
            path: "/legacy/archive.zip",
            kind: .archives,
            allocatedBytes: 4096,
            modifiedAt: Date(timeIntervalSince1970: 1700000000),
            isPackage: false
        )
        let blob = try JSONEncoder().encode(legacyItem)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(
            sqlite3_exec(
                db,
                """
                CREATE TABLE files (
                    path TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    bytes INTEGER NOT NULL,
                    modified REAL NOT NULL,
                    item BLOB NOT NULL
                );
                PRAGMA user_version=\(ContentKind.classificationVersion);
                """,
                nil, nil, nil
            ),
            SQLITE_OK
        )
        var stmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "INSERT INTO files VALUES (?1,?2,?3,?4,?5,?6)", -1, &stmt, nil),
            SQLITE_OK
        )
        sqlite3_bind_text(stmt, 1, legacyItem.path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, "archive.zip", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 3, legacyItem.kind.rawValue, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_int64(stmt, 4, legacyItem.allocatedBytes)
        sqlite3_bind_double(stmt, 5, 1700000000)
        blob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 6, raw.baseAddress, Int32(raw.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        sqlite3_finalize(stmt)

        let opened = try ContentIndex(path: path)
        let page = try opened.page(kinds: [], search: "", order: .size, offset: 0, limit: 10)
        XCTAssertEqual(page.count, 1)
        XCTAssertEqual(page.items.first?.path, "/legacy/archive.zip")
        XCTAssertEqual(page.items.first?.kind, .archives)
        XCTAssertEqual(page.items.first?.allocatedBytes, 4096)
    }
}
