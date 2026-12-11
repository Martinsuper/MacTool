#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import AppKit
import SQLite3

struct ClipEntry: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var source: String
    var date: Date
    var pinned: Bool
    var kind: Kind

    enum Kind: String, CaseIterable {
        case text, image, file
        var name: String { self == .text ? "文字" : self == .image ? "图片" : "文件" }
        var symbol: String { self == .text ? "text.alignleft" : self == .image ? "photo" : "doc" }
    }
}

struct ClipCollection: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
}

struct ClipPhrase: Identifiable, Equatable, Sendable {
    var id: String
    var trigger: String
    var values: [String]
}

/// 线程模型：类本身无隔离标注，所有数据库访问经 `SQLiteDatabase` 的
/// 串行队列 confined（见下方说明），因此同步 API 可从任意线程调用，
/// 高频路径另有 async 包装把等待移出主线程。实例状态在 init 后不变
/// （`recoveryNotice` 仅 init 时赋值），故按 `@unchecked Sendable` 处理。
final class ClipboardLibrary: @unchecked Sendable {
    static var directory: URL { NativeFeatureStorage.directory(for: .clipboard) }

    let database: SQLiteDatabase
    private let location: URL?

    init(persistent: Bool, directory requestedDirectory: URL? = nil) throws {
        let directory = requestedDirectory ?? Self.directory
        let current = directory.appending(path: "ClipboardLibrary.sqlite")
        location = persistent ? current : nil
        var notice: String?
        let opened: SQLiteDatabase
        if persistent {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            if !FileManager.default.fileExists(atPath: current.path) {
                try Self.prepare(directory: directory, destination: current)
            }
            // 探测连接限定在作用域内，隔离/替换数据库前先释放，避免旧连接干扰新库。
            let version: Int64
            let reusable: Bool
            do {
                let probe = try SQLiteDatabase(path: current.path, flags: SQLITE_OPEN_READWRITE)
                version = try probe.scalar("PRAGMA user_version")
                if version <= Self.schemaVersion {
                    reusable = true
                } else {
                    reusable = (try? Self.hasUsableSchema(probe)) ?? false
                }
            }
            if !reusable {
                let backedUp = try Self.quarantineIncompatibleDatabase(at: current, version: version)
                try Self.prepare(directory: directory, destination: current)
                notice = backedUp
                    ? String(localized: "剪贴板数据库版本较新且结构不兼容，原库已备份，历史记录在新库中继续。")
                    : String(localized: "剪贴板数据库版本较新且结构不兼容，原库已隔离保存，历史记录在新库中继续。")
            }
            let database = try SQLiteDatabase(path: current.path, flags: SQLITE_OPEN_READWRITE)
            try database.exec("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")
            let installed = try database.scalar("PRAGMA user_version")
            if installed < Self.schemaVersion { try Self.upgrade(database, from: installed) }
            opened = database
        } else {
            opened = try SQLiteDatabase(path: ":memory:", flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            try opened.exec(Self.schema)
        }
        if persistent {
            // 明文历史库不许同机其他账户读取：目录 0700、主库与 WAL/SHM 0600（存量文件一并收紧）。
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            for suffix in ["", "-wal", "-shm"] {
                let path = current.path + suffix
                if FileManager.default.fileExists(atPath: path) {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                }
            }
        }
        self.database = opened
        recoveryNotice = notice
    }

    static let schemaVersion: Int64 = 2

    var databaseURL: URL? { location }
    private(set) var recoveryNotice: String?

    var fileSize: String {
        guard let location else { return "" }
        return ByteCountFormatter().string(fromByteCount: Self.byteCount(at: location))
    }

    /// 诊断信息用的数据库体积（数据库 + WAL），只读取文件属性，不打开数据库。
    static func persistentByteCount(directory: URL? = nil) -> Int64 {
        byteCount(at: (directory ?? Self.directory).appending(path: "ClipboardLibrary.sqlite"))
    }

    private static func byteCount(at location: URL) -> Int64 {
        let urls = [location, URL(filePath: location.path + "-wal")]
        let total = urls.compactMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }.reduce(0, +)
        return Int64(total)
    }

    private static func prepare(directory: URL, destination: URL) throws {
        let manager = FileManager.default
        let previous = directory.appending(path: "Clipboard.sqlite")
        let staged = directory.appending(path: ".ClipboardLibrary-\(UUID()).sqlite")
        defer { try? manager.removeItem(at: staged) }
        guard manager.createFile(atPath: staged.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        var snapshot: URL?
        if manager.fileExists(atPath: previous.path) {
            let folder = directory.appending(path: "Clipboard Backups")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let backup = folder.appending(path: "Clipboard-\(UUID()).sqlite")
            try SQLiteBackup.create(from: previous, at: backup)
            snapshot = backup
        }

        do {
            let target = try SQLiteDatabase(path: staged.path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            try target.exec(schema)
            if let snapshot { try importLibrary(snapshot, into: target) }
            try rebuildSearchIndex(target)
            try target.validate()
        }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        try manager.moveItem(at: staged, to: destination)
    }

    private static let schema = """
        PRAGMA foreign_keys=ON;
        CREATE TABLE IF NOT EXISTS entry (
            id TEXT PRIMARY KEY, title TEXT NOT NULL, origin TEXT NOT NULL DEFAULT '',
            created REAL NOT NULL, last_used REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0,
            kind TEXT NOT NULL, fingerprint TEXT UNIQUE, search TEXT NOT NULL DEFAULT ''
        );
        CREATE TABLE IF NOT EXISTS format (
            entry_id TEXT NOT NULL REFERENCES entry(id) ON DELETE CASCADE,
            position INTEGER NOT NULL, uti TEXT NOT NULL, payload BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS format_entry ON format(entry_id);
        CREATE TABLE IF NOT EXISTS collection (id TEXT PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS membership (
            collection_id TEXT REFERENCES collection(id) ON DELETE CASCADE,
            entry_id TEXT REFERENCES entry(id) ON DELETE CASCADE,
            PRIMARY KEY (collection_id, entry_id)
        );
        CREATE TABLE IF NOT EXISTS phrase (id TEXT PRIMARY KEY, trigger TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS phrase_value (
            phrase_id TEXT REFERENCES phrase(id) ON DELETE CASCADE, position INTEGER NOT NULL, value TEXT NOT NULL
        );
        PRAGMA user_version=2;
        """ + searchIndexTable + searchTriggers

    /// FTS5 index over the tokenized title. External content keeps the index in
    /// lockstep with `entry` through triggers, so deleting or trimming a row
    /// never leaves a dangling index entry.
    private static let searchIndexTable = """
        CREATE VIRTUAL TABLE IF NOT EXISTS entry_fts USING fts5(
            search, content='entry', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2'
        );
        """

    private static let searchTriggers = """
        CREATE TRIGGER IF NOT EXISTS entry_ai AFTER INSERT ON entry BEGIN
            INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
        END;
        CREATE TRIGGER IF NOT EXISTS entry_ad AFTER DELETE ON entry BEGIN
            INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
        END;
        CREATE TRIGGER IF NOT EXISTS entry_au AFTER UPDATE OF search ON entry BEGIN
            INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
            INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
        END;
        """

    private static let dropSearchTriggers = """
        DROP TRIGGER IF EXISTS entry_ai;
        DROP TRIGGER IF EXISTS entry_ad;
        DROP TRIGGER IF EXISTS entry_au;
        """

    private static func upgrade(_ database: SQLiteDatabase, from version: Int64) throws {
        try database.transaction {
            if try database.scalar("SELECT count(*) FROM pragma_table_info('entry') WHERE name='search'") == 0 {
                try database.exec("ALTER TABLE entry ADD COLUMN search TEXT NOT NULL DEFAULT ''")
            }
            try rebuildSearchIndex(database)
            try database.exec("PRAGMA user_version=\(schemaVersion)")
        }
    }

    /// Recomputes the tokenized search column and rebuilds the FTS index from
    /// scratch. Triggers are dropped while rows change so FTS5 never receives a
    /// delete for a row it has not indexed yet.
    private static func rebuildSearchIndex(_ database: SQLiteDatabase) throws {
        try database.exec(dropSearchTriggers)
        let rows = try database.rows("SELECT rowid,title FROM entry") { ($0.integer(0), $0.string(1)) }
        for (rowid, title) in rows {
            try database.run("UPDATE entry SET search=? WHERE rowid=?",
                             [.text(ClipboardSearchTokenizer.indexed(title)), .integer(rowid)])
        }
        try database.exec(searchIndexTable)
        try database.exec("INSERT INTO entry_fts(entry_fts) VALUES('rebuild')")
        try database.exec(searchTriggers)
    }

    static func importLibrary(_ source: URL, into target: SQLiteDatabase) throws {
        var snapshot = URLComponents(url: source, resolvingAgainstBaseURL: false)
        snapshot?.queryItems = [.init(name: "mode", value: "ro"), .init(name: "immutable", value: "1")]
        guard let address = snapshot?.url?.absoluteString else { throw CocoaError(.fileReadInvalidFileName) }
        try target.run("ATTACH DATABASE ? AS legacy", [.text(address)])
        func exists(_ name: String) throws -> Bool {
            try target.scalar("SELECT count(*) FROM legacy.sqlite_master WHERE name=?", [.text(name)]) > 0
        }
        try target.transaction {
            try target.exec("""
                INSERT INTO entry (id,title,origin,created,last_used,pinned,kind)
                SELECT 'import-' || h.Z_PK, COALESCE(h.ZTITLE,''), COALESCE(h.ZAPPLICATION,''),
                    COALESCE(h.ZFIRSTCOPIEDAT,0), COALESCE(h.ZLASTCOPIEDAT,0), h.ZPIN IS NOT NULL,
                    CASE WHEN EXISTS(SELECT 1 FROM legacy.ZHISTORYITEMCONTENT f WHERE f.ZITEM=h.Z_PK AND f.ZTYPE='public.file-url')
                    THEN 'file'
                    WHEN EXISTS(SELECT 1 FROM legacy.ZHISTORYITEMCONTENT f WHERE f.ZITEM=h.Z_PK AND f.ZTYPE IN ('public.png','public.tiff','public.jpeg'))
                    THEN 'image' ELSE 'text' END
                FROM legacy.ZHISTORYITEM h;
                INSERT INTO format (entry_id, position, uti, payload)
                SELECT 'import-' || f.ZITEM,
                    row_number() OVER (PARTITION BY f.ZITEM, f.ZTYPE ORDER BY f.Z_PK) - 1, f.ZTYPE, f.ZVALUE
                FROM legacy.ZHISTORYITEMCONTENT f JOIN legacy.ZHISTORYITEM h ON h.Z_PK=f.ZITEM
                WHERE f.ZVALUE IS NOT NULL AND f.ZTYPE IS NOT NULL;
                """)
            if try exists("ZCLIPBOARDCOLLECTION"), try exists("ZCLIPBOARDCOLLECTIONMEMBERSHIP") {
                try target.exec("""
                    INSERT INTO collection (id, name) SELECT 'import-' || Z_PK, COALESCE(ZNAME,'') FROM legacy.ZCLIPBOARDCOLLECTION;
                    INSERT OR IGNORE INTO membership (collection_id, entry_id) SELECT 'import-' || m.ZCOLLECTION, 'import-' || m.ZHISTORYITEM
                    FROM legacy.ZCLIPBOARDCOLLECTIONMEMBERSHIP m
                    JOIN legacy.ZCLIPBOARDCOLLECTION c ON c.Z_PK=m.ZCOLLECTION
                    JOIN legacy.ZHISTORYITEM h ON h.Z_PK=m.ZHISTORYITEM;
                    """)
            }
            if try exists("ZSHORTCUTPHRASE"), try exists("ZSHORTCUTPHRASECANDIDATE") {
                try target.exec("""
                    INSERT INTO phrase (id, trigger) SELECT 'import-' || Z_PK, COALESCE(ZTRIGGER,'') FROM legacy.ZSHORTCUTPHRASE;
                    INSERT INTO phrase_value (phrase_id, position, value) SELECT 'import-' || v.ZPHRASE, v.Z_PK, COALESCE(v.ZCONTENT,'')
                    FROM legacy.ZSHORTCUTPHRASECANDIDATE v JOIN legacy.ZSHORTCUTPHRASE p ON p.Z_PK=v.ZPHRASE;
                    """)
            }
        }
        try target.exec("DETACH DATABASE legacy")
    }

    func entries() throws -> [ClipEntry] {
        try database.rows("SELECT id,title,origin,last_used,pinned,kind FROM entry ORDER BY pinned DESC,last_used DESC") {
            Self.entry(from: $0)
        }
    }

    static func entry(from row: SQLiteDatabase.Row) -> ClipEntry {
        ClipEntry(id: row.string(0), title: row.string(1), source: row.string(2),
                  date: Date(timeIntervalSinceReferenceDate: row.double(3)), pinned: row.integer(4) != 0,
                  kind: ClipEntry.Kind(rawValue: row.string(5)) ?? .text)
    }

    @discardableResult

    func formats(id: String) throws -> [[String: Data]] {
        let result = try database.rows("SELECT position,uti,payload FROM format WHERE entry_id=? ORDER BY position, rowid",
                                       [.text(id)]) { ($0.integer(0), $0.string(1), $0.data(2)) }
        var items: [Int64: [String: Data]] = [:]
        for (position, type, data) in result { items[position, default: [:]][type] = data }
        return items.keys.sorted().compactMap { items[$0] }
    }

    func record(title: String, source: String, kind: ClipEntry.Kind, formats: [[String: Data]],
                fingerprint: String, limit: Int, retentionDays: Int) throws {
        let now = Date().timeIntervalSinceReferenceDate
        try database.transaction {
            if let id = try database.rows("SELECT id FROM entry WHERE fingerprint=?", [.text(fingerprint)], { $0.string(0) }).first {
                try database.run("UPDATE entry SET last_used=? WHERE id=?", [.real(now), .text(id)])
            } else { let id = UUID().uuidString
                try database.run("""
                    INSERT INTO entry (id,title,origin,created,last_used,kind,fingerprint,search)
                    VALUES (?,?,?,?,?,?,?,?)
                    """,
                                 [.text(id), .text(title), .text(source), .real(now), .real(now),
                                  .text(kind.rawValue), .text(fingerprint),
                                  .text(ClipboardSearchTokenizer.indexed(title))])
                for (position, item) in formats.enumerated() {
                    for type in item.keys.sorted() {
                        if let data = item[type] {
                            try database.run("INSERT INTO format (entry_id, position, uti, payload) VALUES (?,?,?,?)",
                                             [.text(id), .integer(Int64(position)), .text(type), .blob(data)])
                        }
                    }
                }
            }
            // Trimming sorts the whole library. Only pay for it when the limit
            // can actually be exceeded, so a copy below the cap stays a single
            // insert.
            let count = try database.scalar("SELECT count(*) FROM entry")
            if count > limit || retentionDays > 0 {
                try trim(limit: limit, retentionDays: retentionDays)
            }
        }
    }

    func trim(limit: Int, retentionDays: Int) throws {
        let unprotected = "pinned=0 AND NOT EXISTS (SELECT 1 FROM membership WHERE entry_id=entry.id)"
        if retentionDays > 0 {
            try database.run("DELETE FROM entry WHERE \(unprotected) AND last_used < ?",
                             [.real(Date().timeIntervalSinceReferenceDate - Double(retentionDays) * 86400)])
        }
        try database.run("""
            DELETE FROM entry WHERE id IN (SELECT id FROM entry WHERE \(unprotected)
            ORDER BY last_used DESC LIMIT -1 OFFSET ?)
            """, [.integer(Int64(max(1, limit)))])
    }

    func pin(_ entry: ClipEntry) throws {
        try database.run("UPDATE entry SET pinned=? WHERE id=?", [.integer(entry.pinned ? 0 : 1), .text(entry.id)])
    }

    func delete(_ entry: ClipEntry) throws {
        try database.run("DELETE FROM entry WHERE id=?", [.text(entry.id)])
    }

    func clear(includePinned: Bool) throws {
        try database.exec(includePinned ? "DELETE FROM entry" :
            "DELETE FROM entry WHERE pinned=0 AND NOT EXISTS (SELECT 1 FROM membership WHERE entry_id=entry.id)")
    }

    func collections() throws -> [ClipCollection] {
        try database.rows("SELECT id,name FROM collection ORDER BY name COLLATE NOCASE") {
            ClipCollection(id: $0.string(0), name: $0.string(1))
        }
    }

    func membership() throws -> [String: Set<String>] {
        let pairs = try database.rows("SELECT collection_id,entry_id FROM membership") { ($0.string(0), $0.string(1)) }
        var result: [String: Set<String>] = [:]
        for (collection, entry) in pairs { result[collection, default: []].insert(entry) }
        return result
    }

    func saveCollection(id: String, name: String) throws {
        try database.run("INSERT INTO collection (id, name) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name",
                         [.text(id), .text(name)])
    }

    func deleteCollection(_ id: String) throws {
        try database.run("DELETE FROM collection WHERE id=?", [.text(id)])
    }

    func toggleMembership(entry: String, collection: String) throws {
        let arguments = [SQLiteDatabase.Value.text(collection), .text(entry)]
        try database.transaction {
            if try database.scalar("SELECT count(*) FROM membership WHERE collection_id=? AND entry_id=?", arguments) > 0 {
                try database.run("DELETE FROM membership WHERE collection_id=? AND entry_id=?", arguments)
            } else {
                try database.run("INSERT INTO membership (collection_id, entry_id) VALUES (?,?)", arguments)
            }
        }
    }
}

/// SQLite 连接的串行队列 confined 层：句柄只在 `queue` 上使用，
/// 公开方法是同步外观（调用方线程经 queue.sync 等待），同一队列上
/// 的嵌套调用（事务内再调 exec/run/rows）经 queueSpecific 直通执行；
/// 这样 `@MainActor` 库与后台 async 包装共用同一条串行执行路径。
/// `@unchecked Sendable` 的前提是所有访问都走本类公开方法（或 init
/// 期间的单线程探查），不得绕过队列直摸 `handle`。
final class SQLiteDatabase: @unchecked Sendable {
    enum Value {
        case text(String), real(Double), integer(Int64), blob(Data), null
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func string(_ index: Int32) -> String {
            sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
        }

        func double(_ index: Int32) -> Double { sqlite3_column_double(statement, index) }
        func integer(_ index: Int32) -> Int64 { sqlite3_column_int64(statement, index) }
        func data(_ index: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, index) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
        }
    }

    private let handle: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    /// 串行执行队列：句柄的全部使用（语句准备/步进/执行）都发生在该队列上。
    private let queue = DispatchQueue(label: "com.mactool.clipboard.sqlite", qos: .userInitiated)
    private static let queueSpecificKey = DispatchSpecificKey<UInt8>()

    init(path: String, flags: Int32) throws {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_URI, nil)
        guard status == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw Failure(code: status)
        }
        handle = db
        sqlite3_busy_timeout(db, 1200)
        queue.setSpecific(key: Self.queueSpecificKey, value: 1)
    }

    deinit { sqlite3_close(handle) }

    /// 在串行队列上执行；已在队列内（事务/嵌套调用）则直通，避免自死锁。
    private func perform<T>(_ operation: () throws -> T) throws -> T {
        if queue.getSpecific(key: Self.queueSpecificKey) != nil {
            return try operation()
        }
        return try queue.sync { try operation() }
    }

    func validate() throws {
        try perform {
            let checks = try rows("PRAGMA quick_check") { $0.string(0) }
            guard checks == ["ok"], try scalar("SELECT count(*) FROM pragma_foreign_key_check") == 0 else {
                throw Failure(code: SQLITE_CORRUPT)
            }
        }
    }

    func exec(_ sql: String) throws {
        try perform {
            try require(sqlite3_exec(handle, sql, nil, nil, nil))
        }
    }

    func transaction(_ operation: () throws -> Void) throws {
        try perform {
            try exec("BEGIN IMMEDIATE")
            do {
                try operation()
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    func scalar(_ sql: String, _ values: [Value] = []) throws -> Int64 {
        try rows(sql, values) { $0.integer(0) }.first ?? 0
    }

    func run(_ sql: String, _ values: [Value] = []) throws {
        _ = try rows(sql, values) { _ in () }
    }

    func rows<T>(_ sql: String, _ values: [Value] = [], _ transform: (Row) -> T) throws -> [T] {
        try perform { try rowsLocked(sql, values, transform) }
    }

    private func rowsLocked<T>(_ sql: String, _ values: [Value], _ transform: (Row) -> T) throws -> [T] {
        var statement: OpaquePointer?
        try require(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        guard let statement else { throw Failure(code: SQLITE_ERROR) }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let .text(text):
                try require(sqlite3_bind_text(statement, index, text, -1, Self.transient))
            case let .integer(integer):
                try require(sqlite3_bind_int64(statement, index, integer))
            case let .real(real):
                try require(sqlite3_bind_double(statement, index, real))
            case let .blob(data):
                let status = data.isEmpty ? sqlite3_bind_zeroblob(statement, index, 0) :
                    data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), Self.transient) }
                try require(status)
            case .null:
                try require(sqlite3_bind_null(statement, index))
            }
        }
        var result: [T] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            result.append(transform(Row(statement: statement)))
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw Failure(code: status) }
        return result
    }

    private func require(_ status: Int32) throws {
        guard status == SQLITE_OK else { throw Failure(code: status) }
    }

    private struct Failure: LocalizedError {
        let code: Int32
        var errorDescription: String? { "无法访问剪贴板数据库（SQLite \(code)）。" }
    }
}

#endif
