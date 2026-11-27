import AppKit
import SQLite3

struct ClipEntry: Identifiable, Equatable {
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

struct ClipCollection: Identifiable, Equatable {
    var id: String
    var name: String
}

struct ClipPhrase: Identifiable, Equatable {
    var id: String
    var trigger: String
    var values: [String]
}

@MainActor
final class ClipboardLibrary {
    static let directory = URL.applicationSupportDirectory.appending(path: "MacTool")

    private let database: SQLiteDatabase
    private let location: URL?

    init(persistent: Bool, directory requestedDirectory: URL? = nil) throws {
        let directory = requestedDirectory ?? Self.directory
        let current = directory.appending(path: "ClipboardLibrary.sqlite")
        location = persistent ? current : nil
        if persistent {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: current.path) {
                try Self.prepare(directory: directory, destination: current)
            }
            database = try SQLiteDatabase(path: current.path, flags: SQLITE_OPEN_READWRITE)
            let version = try database.scalar("PRAGMA user_version")
            guard version <= Self.schemaVersion else { throw ClipboardDataError.incompatibleVersion }
            try database.exec("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")
            if version < Self.schemaVersion { try Self.upgrade(database, from: version) }
        } else {
            database = try SQLiteDatabase(path: ":memory:", flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            try database.exec(Self.schema)
        }
    }

    static let schemaVersion: Int64 = 2

    var databaseURL: URL? { location }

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

    private static func importLibrary(_ source: URL, into target: SQLiteDatabase) throws {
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
                INSERT INTO format
                SELECT 'import-' || f.ZITEM,
                    row_number() OVER (PARTITION BY f.ZITEM, f.ZTYPE ORDER BY f.Z_PK) - 1, f.ZTYPE, f.ZVALUE
                FROM legacy.ZHISTORYITEMCONTENT f JOIN legacy.ZHISTORYITEM h ON h.Z_PK=f.ZITEM
                WHERE f.ZVALUE IS NOT NULL AND f.ZTYPE IS NOT NULL;
                """)
            if try exists("ZCLIPBOARDCOLLECTION"), try exists("ZCLIPBOARDCOLLECTIONMEMBERSHIP") {
                try target.exec("""
                    INSERT INTO collection SELECT 'import-' || Z_PK, COALESCE(ZNAME,'') FROM legacy.ZCLIPBOARDCOLLECTION;
                    INSERT OR IGNORE INTO membership SELECT 'import-' || m.ZCOLLECTION, 'import-' || m.ZHISTORYITEM
                    FROM legacy.ZCLIPBOARDCOLLECTIONMEMBERSHIP m
                    JOIN legacy.ZCLIPBOARDCOLLECTION c ON c.Z_PK=m.ZCOLLECTION
                    JOIN legacy.ZHISTORYITEM h ON h.Z_PK=m.ZHISTORYITEM;
                    """)
            }
            if try exists("ZSHORTCUTPHRASE"), try exists("ZSHORTCUTPHRASECANDIDATE") {
                try target.exec("""
                    INSERT INTO phrase SELECT 'import-' || Z_PK, COALESCE(ZTRIGGER,'') FROM legacy.ZSHORTCUTPHRASE;
                    INSERT INTO phrase_value SELECT 'import-' || v.ZPHRASE, v.Z_PK, COALESCE(v.ZCONTENT,'')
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

    private static func entry(from row: SQLiteDatabase.Row) -> ClipEntry {
        ClipEntry(id: row.string(0), title: row.string(1), source: row.string(2),
                  date: Date(timeIntervalSinceReferenceDate: row.double(3)), pinned: row.integer(4) != 0,
                  kind: ClipEntry.Kind(rawValue: row.string(5)) ?? .text)
    }

    /// FTS5 powered search: Chinese substring and latin prefix matching in a
    /// single indexed query. Falls back to a substring scan if SQLite refuses
    /// the MATCH expression, so a search never fails silently.
    func search(_ query: String, limit: Int = 500) throws -> [ClipEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try entries() }
        let match = ClipboardSearchTokenizer.matchExpression(for: trimmed)
        guard !match.isEmpty else { return [] }
        do {
            return try database.rows("""
                SELECT e.id,e.title,e.origin,e.last_used,e.pinned,e.kind
                FROM entry_fts JOIN entry AS e ON e.rowid=entry_fts.rowid
                WHERE entry_fts MATCH ?
                ORDER BY e.pinned DESC, e.last_used DESC LIMIT ?
                """, [.text(match), .integer(Int64(max(1, limit)))]) { Self.entry(from: $0) }
        } catch {
            return try database.rows("""
                SELECT id,title,origin,last_used,pinned,kind FROM entry
                WHERE instr(lower(title), lower(?)) > 0
                ORDER BY pinned DESC,last_used DESC LIMIT ?
                """, [.text(trimmed), .integer(Int64(max(1, limit)))]) { Self.entry(from: $0) }
        }
    }

    /// Snapshot of the whole library, including pasteboard payloads, pins,
    /// collections and quick phrases, ready to be serialized.
    func makeArchive() throws -> ClipboardArchive {
        var entryRows = try database.rows("""
            SELECT id,title,origin,created,last_used,pinned,kind,fingerprint FROM entry ORDER BY created
            """) { row in
            ClipboardArchive.Entry(id: row.string(0), title: row.string(1), source: row.string(2),
                                   created: row.double(3), lastUsed: row.double(4), pinned: row.integer(5) != 0,
                                   kind: row.string(6), fingerprint: row.string(7).isEmpty ? nil : row.string(7),
                                   formats: [])
        }
        let payloads = try database.rows("SELECT entry_id,position,uti,payload FROM format ORDER BY entry_id,position,rowid") {
            ($0.string(0), Int($0.integer(1)), $0.string(2), $0.data(3))
        }
        var grouped: [String: [Int: [String: Data]]] = [:]
        for (entry, position, uti, payload) in payloads {
            grouped[entry, default: [:]][position, default: [:]][uti] = payload
        }
        for index in entryRows.indices {
            guard let items = grouped[entryRows[index].id] else { continue }
            entryRows[index].formats = items.keys.sorted().compactMap { items[$0] }
        }
        let collections = try collections().map { ClipboardArchive.Collection(id: $0.id, name: $0.name) }
        let links = try database.rows("SELECT collection_id,entry_id FROM membership") {
            ClipboardArchive.Membership(collection: $0.string(0), entry: $0.string(1))
        }
        let phrases = try phrases().map { ClipboardArchive.Phrase(id: $0.id, trigger: $0.trigger, values: $0.values) }
        return ClipboardArchive(entries: entryRows, collections: collections, membership: links, phrases: phrases)
    }

    func writeArchive(to url: URL) throws {
        try makeArchive().encoded().write(to: url, options: .atomic)
    }

    @discardableResult
    func importArchive(_ archive: ClipboardArchive) throws -> ClipboardImportSummary {
        guard archive.isSupported else { throw ClipboardDataError.unsupportedArchive }
        var summary = ClipboardImportSummary()
        try database.transaction {
            for entry in archive.entries {
                if let fingerprint = entry.fingerprint {
                    try database.run("UPDATE entry SET fingerprint=NULL WHERE fingerprint=? AND id<>?",
                                     [.text(fingerprint), .text(entry.id)])
                }
                try database.run("""
                    INSERT INTO entry (id,title,origin,created,last_used,pinned,kind,fingerprint,search)
                    VALUES (?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET title=excluded.title, origin=excluded.origin,
                        created=excluded.created, last_used=excluded.last_used, pinned=excluded.pinned,
                        kind=excluded.kind, fingerprint=excluded.fingerprint, search=excluded.search
                    """,
                                 [.text(entry.id), .text(entry.title), .text(entry.source), .real(entry.created),
                                  .real(entry.lastUsed), .integer(entry.pinned ? 1 : 0), .text(entry.kind),
                                  entry.fingerprint.map(SQLiteDatabase.Value.text) ?? .null,
                                  .text(ClipboardSearchTokenizer.indexed(entry.title))])
                try database.run("DELETE FROM format WHERE entry_id=?", [.text(entry.id)])
                for (position, item) in entry.formats.enumerated() {
                    for type in item.keys.sorted() {
                        guard let data = item[type] else { continue }
                        try database.run("INSERT INTO format VALUES (?,?,?,?)",
                                         [.text(entry.id), .integer(Int64(position)), .text(type), .blob(data)])
                    }
                }
                summary.entries += 1
            }
            for collection in archive.collections {
                try database.run("INSERT INTO collection VALUES (?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name",
                                 [.text(collection.id), .text(collection.name)])
                summary.collections += 1
            }
            for link in archive.membership {
                try database.run("""
                    INSERT OR IGNORE INTO membership SELECT ?,? WHERE EXISTS(SELECT 1 FROM entry WHERE id=?)
                    AND EXISTS(SELECT 1 FROM collection WHERE id=?)
                    """, [.text(link.collection), .text(link.entry), .text(link.entry), .text(link.collection)])
            }
            for phrase in archive.phrases {
                try database.run("INSERT INTO phrase VALUES (?,?) ON CONFLICT(id) DO UPDATE SET trigger=excluded.trigger",
                                 [.text(phrase.id), .text(phrase.trigger)])
                try database.run("DELETE FROM phrase_value WHERE phrase_id=?", [.text(phrase.id)])
                for (index, value) in phrase.values.enumerated() {
                    try database.run("INSERT INTO phrase_value VALUES (?,?,?)",
                                     [.text(phrase.id), .integer(Int64(index)), .text(value)])
                }
                summary.phrases += 1
            }
        }
        return summary
    }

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
            } else {                let id = UUID().uuidString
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
                            try database.run("INSERT INTO format VALUES (?,?,?,?)",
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
        try database.run("INSERT INTO collection VALUES (?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name",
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
                try database.run("INSERT INTO membership VALUES (?,?)", arguments)
            }
        }
    }

    func phrases() throws -> [ClipPhrase] {
        var records = try database.rows("SELECT id,trigger FROM phrase ORDER BY trigger COLLATE NOCASE") {
            ClipPhrase(id: $0.string(0), trigger: $0.string(1), values: [])
        }
        let values = try database.rows("SELECT phrase_id,value FROM phrase_value ORDER BY position") { ($0.string(0), $0.string(1)) }
        var byID: [String: [String]] = [:]
        for (id, value) in values { byID[id, default: []].append(value) }
        for i in records.indices { records[i].values = byID[records[i].id] ?? [] }
        return records
    }

    func savePhrase(_ phrase: ClipPhrase) throws {
        try database.transaction {
            try database.run("INSERT INTO phrase VALUES (?,?) ON CONFLICT(id) DO UPDATE SET trigger=excluded.trigger",
                             [.text(phrase.id), .text(phrase.trigger)])
            try database.run("DELETE FROM phrase_value WHERE phrase_id=?", [.text(phrase.id)])
            for (index, value) in phrase.values.enumerated() {
                try database.run("INSERT INTO phrase_value VALUES (?,?,?)",
                                 [.text(phrase.id), .integer(Int64(index)), .text(value)])
            }
        }
    }

    func deletePhrase(_ id: String) throws {
        try database.run("DELETE FROM phrase WHERE id=?", [.text(id)])
    }
}

private enum ClipboardDataError: LocalizedError {
    case incompatibleVersion
    case unsupportedArchive
    var errorDescription: String? {
        switch self {
        case .incompatibleVersion: "剪贴板数据库版本不受支持。"
        case .unsupportedArchive: "剪贴板归档版本不受支持。"
        }
    }
}

@MainActor
private final class SQLiteDatabase {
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

    init(path: String, flags: Int32) throws {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_URI, nil)
        guard status == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw Failure(code: status)
        }
        handle = db
        sqlite3_busy_timeout(db, 1200)
    }

    deinit { sqlite3_close(handle) }

    func validate() throws {
        let checks = try rows("PRAGMA quick_check") { $0.string(0) }
        guard checks == ["ok"], try scalar("SELECT count(*) FROM pragma_foreign_key_check") == 0 else {
            throw Failure(code: SQLITE_CORRUPT)
        }
    }

    func exec(_ sql: String) throws {
        try require(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    func transaction(_ operation: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try operation()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    func scalar(_ sql: String, _ values: [Value] = []) throws -> Int64 {
        try rows(sql, values) { $0.integer(0) }.first ?? 0
    }

    func run(_ sql: String, _ values: [Value] = []) throws {
        _ = try rows(sql, values) { _ in () }
    }

    func rows<T>(_ sql: String, _ values: [Value] = [], _ transform: (Row) -> T) throws -> [T] {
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
