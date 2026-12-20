import Foundation
import SQLite3

enum FileOrder: String, CaseIterable, Sendable {
    case size = "Size", name = "Name", modified = "Modified", path = "Location"

    func precedes(_ lhs: ContentItem, _ rhs: ContentItem) -> Bool {
        switch self {
        case .size:
            if lhs.allocatedBytes != rhs.allocatedBytes { return lhs.allocatedBytes > rhs.allocatedBytes }
        case .modified:
            if lhs.modifiedAt != rhs.modifiedAt { return (lhs.modifiedAt ?? .distantPast) > (rhs.modifiedAt ?? .distantPast) }
        case .name:
            let comparison = lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent)
            if comparison != .orderedSame { return comparison == .orderedAscending }
        case .path: break
        }
        return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
    }
}

struct ContentPage: Sendable {
    let items: [ContentItem]
    let count: Int
}

/// A scan-owned SQLite file keeps a complete inventory without retaining every path in RAM.
/// Connections stay on their calling thread; published indexes are opened by separate readers.
final class ContentIndex {
    private var database: OpaquePointer?
    private var insertStatement: OpaquePointer?
    private var usesNativeColumns: Bool
    let path: String
    private lazy var encoder = JSONEncoder()
    private lazy var decoder = JSONDecoder()

    private static let nativeSelectColumns =
        "path, kind, bytes, modified, is_package, has_stamp, stamp_dev, stamp_ino, stamp_size, stamp_mtime_sec, stamp_mtime_nsec, stamp_ctime_sec, stamp_ctime_nsec"

    init(path: String, create: Bool = false) throws {
        self.path = path
        self.usesNativeColumns = create
        let flags = create ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(path, &database, flags, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        sqlite3_busy_timeout(database, 3_000)
        if create {
            try execute("""
                PRAGMA locking_mode=EXCLUSIVE;
                PRAGMA journal_mode=OFF;
                PRAGMA synchronous=OFF;
                PRAGMA temp_store=MEMORY;
                PRAGMA cache_size=-65536;
                CREATE TABLE files(
                    path TEXT PRIMARY KEY,
                    name TEXT,
                    kind TEXT,
                    bytes INTEGER,
                    modified REAL,
                    is_package INTEGER,
                    has_stamp INTEGER,
                    stamp_dev INTEGER,
                    stamp_ino INTEGER,
                    stamp_size INTEGER,
                    stamp_mtime_sec INTEGER,
                    stamp_mtime_nsec INTEGER,
                    stamp_ctime_sec INTEGER,
                    stamp_ctime_nsec INTEGER
                );
                BEGIN TRANSACTION;
                """)
            guard sqlite3_prepare_v2(
                database,
                "INSERT OR REPLACE INTO files VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                -1, &insertStatement, nil
            ) == SQLITE_OK else { throw failure() }
        } else {
            let columns = try rows("PRAGMA table_info(files)", values: []) { statement -> String in
                guard let text = sqlite3_column_text(statement, 1) else { return "" }
                return String(cString: text)
            }
            usesNativeColumns = columns.contains("has_stamp")
        }
    }

    deinit {
        sqlite3_finalize(insertStatement)
        sqlite3_close(database)
    }

    static func temporary(in directory: URL = AppPaths.indexes) throws -> ContentIndex {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try ContentIndex(path: directory.appendingPathComponent("\(UUID().uuidString).sqlite").path, create: true)
    }

    func discard() {
        sqlite3_finalize(insertStatement)
        insertStatement = nil
        sqlite3_close(database)
        database = nil
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + "-journal")
    }

    func append(_ item: ContentItem) throws {
        guard let statement = insertStatement else { throw failure() }
        try bindAndStep(item, statement: statement)
    }

    func appendBatch(_ items: [ContentItem]) throws {
        guard let statement = insertStatement else { throw failure() }
        for item in items {
            try bindAndStep(item, statement: statement)
        }
    }

    private func bindAndStep(_ item: ContentItem, statement: OpaquePointer) throws {
        sqlite3_reset(statement)
        let name = Self.lastPathComponent(of: item.path)
        bind(item.path, to: statement, at: 1)
        bind(name, to: statement, at: 2)
        bind(item.kind.rawValue, to: statement, at: 3)
        sqlite3_bind_int64(statement, 4, item.allocatedBytes)
        if let modified = item.modifiedAt {
            sqlite3_bind_double(statement, 5, modified.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(statement, 5)
        }
        sqlite3_bind_int(statement, 6, item.isPackage ? 1 : 0)
        if let stamp = item.stamp {
            sqlite3_bind_int(statement, 7, 1)
            sqlite3_bind_int64(statement, 8, stamp.device)
            sqlite3_bind_int64(statement, 9, Int64(bitPattern: stamp.inode))
            sqlite3_bind_int64(statement, 10, stamp.size)
            sqlite3_bind_int64(statement, 11, stamp.modifiedSeconds)
            sqlite3_bind_int64(statement, 12, stamp.modifiedNanos)
            sqlite3_bind_int64(statement, 13, stamp.changedSeconds)
            sqlite3_bind_int64(statement, 14, stamp.changedNanos)
        } else {
            sqlite3_bind_int(statement, 7, 0)
            sqlite3_bind_null(statement, 8)
            sqlite3_bind_null(statement, 9)
            sqlite3_bind_null(statement, 10)
            sqlite3_bind_null(statement, 11)
            sqlite3_bind_null(statement, 12)
            sqlite3_bind_null(statement, 13)
            sqlite3_bind_null(statement, 14)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
    }

    func finish() throws {
        sqlite3_finalize(insertStatement)
        insertStatement = nil
        try execute("""
            COMMIT;
            CREATE INDEX by_size ON files(bytes DESC, path);
            CREATE INDEX by_kind ON files(kind, bytes DESC, path);
            CREATE INDEX by_name ON files(name COLLATE NOCASE, path);
            CREATE INDEX by_modified ON files(modified DESC, path);
            PRAGMA user_version=\(ContentKind.classificationVersion);
            PRAGMA locking_mode=NORMAL;
            PRAGMA journal_mode=DELETE;
            PRAGMA synchronous=NORMAL;
            """)
        // Perform a trivial read to release exclusive lock immediately after switching back to NORMAL.
        _ = try? rows("SELECT 1 FROM files LIMIT 1", values: []) { _ in 0 }
    }

    /// One condition that holds when every one of `conditions` holds.
    ///
    /// The conditions are joined in halves. SQLite refuses a condition that is nested more
    /// than 1000 deep, and a plain chain of ANDs is nested once for every condition in it.
    private static func allOf(_ conditions: ArraySlice<String>) -> String {
        guard conditions.count > 1 else { return conditions.first ?? "1" }
        let middle = conditions.startIndex + conditions.count / 2
        return "(" + allOf(conditions[..<middle]) + " AND " + allOf(conditions[middle...]) + ")"
    }

    func page(kinds: Set<ContentKind>, search: String, order: FileOrder, offset: Int, limit: Int = 250, excluding removedPaths: [String] = []) throws -> ContentPage {
        let types = kinds.map(\.rawValue).sorted()
        var predicates: [String] = []
        var values: [String] = []
        if !types.isEmpty {
            predicates.append("kind IN (\(types.map { _ in "?" }.joined(separator: ",")))")
            values.append(contentsOf: types)
        }
        if !search.isEmpty {
            predicates.append("instr(lower(path),lower(?)) > 0")
            values.append(search)
        }
        for removed in removedPaths {
            predicates.append("NOT (path = ? OR (path >= ? AND path < ?))")
            values += [removed, removed + "/", removed + "0"]
        }
        let whereClause = predicates.isEmpty ? "" : " WHERE " + Self.allOf(predicates[...])
        let ordering: String
        switch order {
        case .size: ordering = "bytes DESC, path"
        case .name: ordering = "name COLLATE NOCASE, path"
        case .modified: ordering = "modified DESC, path"
        case .path: ordering = "path COLLATE NOCASE"
        }
        let countRows = try rows("SELECT count(*) FROM files\(whereClause)", values: values) { Int(sqlite3_column_int64($0, 0)) }
        let items: [ContentItem]
        if usesNativeColumns {
            items = try rows(
                "SELECT \(Self.nativeSelectColumns) FROM files\(whereClause) ORDER BY \(ordering) LIMIT \(max(1, limit)) OFFSET \(max(0, offset))",
                values: values,
                decodeNative
            )
        } else {
            items = try rows(
                "SELECT item FROM files\(whereClause) ORDER BY \(ordering) LIMIT \(max(1, limit)) OFFSET \(max(0, offset))",
                values: values,
                decodeLegacy
            )
        }
        return ContentPage(items: items, count: countRows.first ?? 0)
    }

    @discardableResult
    func remove(paths: [String]) throws -> Bool {
        var changed = false
        try execute("BEGIN TRANSACTION")
        do {
            for path in Set(paths) {
                // A binary range uses the primary-key index and treats %, _ and quotes literally.
                let prefix = path.hasSuffix("/") ? path : path + "/"
                _ = try rows("DELETE FROM files WHERE path = ? OR (path >= ? AND path < ?)",
                             values: [path, prefix, String(prefix.dropLast()) + "0"]) { _ in 0 }
                changed = changed || sqlite3_changes(database) > 0
            }
            try execute("COMMIT")
            return changed
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Upgrade classification from indexed paths only. No directory walk or file reads.
    func reclassifyIfNeeded() throws -> Bool {
        let version = try rows("PRAGMA user_version", values: []) { sqlite3_column_int($0, 0) }.first ?? 0
        guard version < ContentKind.classificationVersion else { return false }
        try execute("BEGIN IMMEDIATE")
        do {
            var updateStatement: OpaquePointer?
            let updateSQL = usesNativeColumns ? "UPDATE files SET kind=? WHERE path=?" : "UPDATE files SET kind=?, item=? WHERE path=?"
            guard sqlite3_prepare_v2(database, updateSQL, -1, &updateStatement, nil) == SQLITE_OK,
                  let updateStatement else { throw failure() }
            defer { sqlite3_finalize(updateStatement) }

            var cursor = ""
            while true {
                let batch: [ContentItem]
                if usesNativeColumns {
                    batch = try rows(
                        "SELECT \(Self.nativeSelectColumns) FROM files WHERE path > ? ORDER BY path LIMIT 1000",
                        values: [cursor],
                        decodeNative
                    )
                } else {
                    batch = try rows("SELECT item FROM files WHERE path > ? ORDER BY path LIMIT 1000", values: [cursor], decodeLegacy)
                }
                guard !batch.isEmpty else { break }
                for item in batch {
                    let kind = ContentKind.classify(path: item.path, name: Self.lastPathComponent(of: item.path), isDirectory: item.isPackage)
                    if kind != item.kind {
                        sqlite3_reset(updateStatement)
                        if usesNativeColumns {
                            bind(kind.rawValue, to: updateStatement, at: 1)
                            bind(item.path, to: updateStatement, at: 2)
                        } else {
                            let updated = ContentItem(path: item.path, kind: kind, allocatedBytes: item.allocatedBytes,
                                                      modifiedAt: item.modifiedAt, isPackage: item.isPackage, stamp: item.stamp)
                            let data = try encoder.encode(updated)
                            bind(kind.rawValue, to: updateStatement, at: 1)
                            _ = data.withUnsafeBytes { sqlite3_bind_blob(updateStatement, 2, $0.baseAddress, Int32(data.count), transient) }
                            bind(item.path, to: updateStatement, at: 3)
                        }
                        guard sqlite3_step(updateStatement) == SQLITE_DONE else { throw failure() }
                    }
                }
                cursor = batch.last!.path
            }
            try execute("PRAGMA user_version=\(ContentKind.classificationVersion); COMMIT")
            return true
        } catch { try? execute("ROLLBACK"); throw error }
    }

    func inventory() throws -> ContentInventory {
        let summaries = try rows("SELECT kind, count(*), sum(bytes) FROM files GROUP BY kind ORDER BY sum(bytes) DESC", values: []) { statement -> ContentSummary in
            let kind = ContentKind(rawValue: String(cString: sqlite3_column_text(statement, 0))) ?? .other
            return ContentSummary(kind: kind, count: Int(sqlite3_column_int64(statement, 1)), allocatedBytes: sqlite3_column_int64(statement, 2))
        }
        var result = ContentInventory(summaries: summaries)
        result.indexPath = path
        for index in result.summaries.indices {
            result.summaries[index].largestItems = try page(kinds: [result.summaries[index].kind], search: "", order: .size, offset: 0, limit: 100).items
        }
        return result
    }

    private static func lastPathComponent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        let after = path.index(after: slash)
        if after < path.endIndex {
            return String(path[after...])
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }
    private func bind(_ value: String, to statement: OpaquePointer, at index: Int32) {
        _ = value.withCString { sqlite3_bind_text(statement, index, $0, -1, transient) }
    }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }
    private func rows<T>(_ sql: String, values: [String], _ read: (OpaquePointer) throws -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() { bind(value, to: statement, at: Int32(index + 1)) }
        var result: [T] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw failure() }
            result.append(try read(statement))
        }
    }
    private func decodeNative(_ statement: OpaquePointer) throws -> ContentItem {
        guard let pathPtr = sqlite3_column_text(statement, 0),
              let kindPtr = sqlite3_column_text(statement, 1) else { throw failure() }
        let path = String(cString: pathPtr)
        let kind = ContentKind(rawValue: String(cString: kindPtr)) ?? .other
        let bytes = sqlite3_column_int64(statement, 2)
        let modifiedAt: Date? = sqlite3_column_type(statement, 3) == SQLITE_NULL
            ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))
        let isPackage = sqlite3_column_int(statement, 4) != 0
        let hasStamp = sqlite3_column_int(statement, 5) != 0
        let stamp: FileStamp? = hasStamp
            ? FileStamp(
                device: sqlite3_column_int64(statement, 6),
                inode: UInt64(bitPattern: sqlite3_column_int64(statement, 7)),
                size: sqlite3_column_int64(statement, 8),
                modifiedSeconds: sqlite3_column_int64(statement, 9),
                modifiedNanos: sqlite3_column_int64(statement, 10),
                changedSeconds: sqlite3_column_int64(statement, 11),
                changedNanos: sqlite3_column_int64(statement, 12)
            )
            : nil
        return ContentItem(path: path, kind: kind, allocatedBytes: bytes, modifiedAt: modifiedAt, isPackage: isPackage, stamp: stamp)
    }
    private func decodeLegacy(_ statement: OpaquePointer) throws -> ContentItem {
        guard let bytes = sqlite3_column_blob(statement, 0) else { throw failure() }
        return try decoder.decode(ContentItem.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0))))
    }
    private func failure() -> NSError { NSError(domain: "DiskSift.ContentIndex", code: Int(sqlite3_errcode(database)), userInfo: [NSLocalizedDescriptionKey: "The file index could not be read or updated."]) }
}
