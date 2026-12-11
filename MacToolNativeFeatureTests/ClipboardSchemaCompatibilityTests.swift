import Foundation
@testable import NativeFeatureRuntime
import SQLite3
import XCTest

@MainActor
final class ClipboardSchemaCompatibilityTests: XCTestCase {
    func testNewerDatabaseWithoutCollectionIDUniquenessIsRebuilt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appending(path: "ClipboardLibrary.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(current.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        // 高版本库保留所有探测过的对象，唯独 collection.id 缺少唯一约束；
        // saveCollection 的 ON CONFLICT(id) UPSERT 依赖该约束，必须隔离重建。
        let schema = """
            CREATE TABLE entry (
                id TEXT PRIMARY KEY, title TEXT NOT NULL, origin TEXT NOT NULL DEFAULT '',
                created REAL NOT NULL, last_used REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0,
                kind TEXT NOT NULL, fingerprint TEXT UNIQUE, search TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE format (
                entry_id TEXT NOT NULL REFERENCES entry(id) ON DELETE CASCADE,
                position INTEGER NOT NULL, uti TEXT NOT NULL, payload BLOB NOT NULL
            );
            CREATE TABLE collection (id TEXT NOT NULL, name TEXT NOT NULL);
            CREATE TABLE membership (
                collection_id TEXT REFERENCES collection(id) ON DELETE CASCADE,
                entry_id TEXT REFERENCES entry(id) ON DELETE CASCADE,
                PRIMARY KEY (collection_id, entry_id)
            );
            CREATE TABLE phrase (id TEXT PRIMARY KEY, trigger TEXT NOT NULL);
            CREATE TABLE phrase_value (
                phrase_id TEXT REFERENCES phrase(id) ON DELETE CASCADE, position INTEGER NOT NULL, value TEXT NOT NULL
            );
            CREATE VIRTUAL TABLE entry_fts USING fts5(
                search, content='entry', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER entry_ai AFTER INSERT ON entry BEGIN
                INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
            END;
            CREATE TRIGGER entry_ad AFTER DELETE ON entry BEGIN
                INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
            END;
            CREATE TRIGGER entry_au AFTER UPDATE OF search ON entry BEGIN
                INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
                INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
            END;
            PRAGMA user_version=9;
            """
        XCTAssertEqual(sqlite3_exec(connection, schema, nil, nil, nil), SQLITE_OK)

        let library = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNotNil(library.recoveryNotice, "collection.id without uniqueness must not be accepted")
        try library.saveCollection(id: "group", name: "分组")
        XCTAssertEqual(try library.collections().map(\.id), ["group"])
    }

    func testNewerDatabaseWithWrongFtsContentBindingIsRebuilt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try ClipboardLibrary(persistent: true, directory: root)
        // FTS5 虚表结构、列与触发器都保留，但内容绑定到另一张表；搜索无法命中
        // entry 数据，必须隔离重建。
        try original.database.exec("""
            DROP TRIGGER entry_ai;
            DROP TRIGGER entry_ad;
            DROP TRIGGER entry_au;
            DROP TABLE entry_fts;
            CREATE VIRTUAL TABLE entry_fts USING fts5(
                search, content='future_content', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER entry_ai AFTER INSERT ON entry BEGIN
                INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
            END;
            CREATE TRIGGER entry_ad AFTER DELETE ON entry BEGIN
                INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
            END;
            CREATE TRIGGER entry_au AFTER UPDATE OF search ON entry BEGIN
                INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
                INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
            END;
            PRAGMA user_version=9;
            """)

        let library = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNotNil(library.recoveryNotice, "FTS5 bound to another content table must be rejected")
        try library.record(title: "fresh", source: "test", kind: .text,
                           formats: [["public.utf8-plain-text": Data("fresh".utf8)]],
                           fingerprint: "fresh", limit: 10, retentionDays: 0)
        XCTAssertEqual(try library.database.scalar("SELECT count(*) FROM entry_fts WHERE entry_fts MATCH 'fresh'"), 1)
    }

    func testNewerDatabaseWithPartialUniqueCollectionIDMustBeRebuilt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appending(path: "ClipboardLibrary.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(current.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        // collection.id 只有 partial unique index（带 WHERE），不能满足
        // saveCollection 的 ON CONFLICT(id)，必须隔离重建后再写入。
        let schema = """
            CREATE TABLE entry (
                id TEXT PRIMARY KEY, title TEXT NOT NULL, origin TEXT NOT NULL DEFAULT '',
                created REAL NOT NULL, last_used REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0,
                kind TEXT NOT NULL, fingerprint TEXT UNIQUE, search TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE format (
                entry_id TEXT NOT NULL REFERENCES entry(id) ON DELETE CASCADE,
                position INTEGER NOT NULL, uti TEXT NOT NULL, payload BLOB NOT NULL
            );
            CREATE TABLE collection (id TEXT NOT NULL, name TEXT NOT NULL);
            CREATE UNIQUE INDEX collection_partial_id ON collection(id) WHERE name <> '';
            CREATE TABLE membership (
                collection_id TEXT REFERENCES collection(id) ON DELETE CASCADE,
                entry_id TEXT REFERENCES entry(id) ON DELETE CASCADE,
                PRIMARY KEY (collection_id, entry_id)
            );
            CREATE TABLE phrase (id TEXT PRIMARY KEY, trigger TEXT NOT NULL);
            CREATE TABLE phrase_value (
                phrase_id TEXT REFERENCES phrase(id) ON DELETE CASCADE, position INTEGER NOT NULL, value TEXT NOT NULL
            );
            CREATE VIRTUAL TABLE entry_fts USING fts5(
                search, content='entry', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER entry_ai AFTER INSERT ON entry BEGIN
                INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
            END;
            CREATE TRIGGER entry_ad AFTER DELETE ON entry BEGIN
                INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
            END;
            CREATE TRIGGER entry_au AFTER UPDATE OF search ON entry BEGIN
                INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
                INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
            END;
            PRAGMA user_version=9;
            """
        XCTAssertEqual(sqlite3_exec(connection, schema, nil, nil, nil), SQLITE_OK)

        let library = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNotNil(library.recoveryNotice, "A partial unique index cannot satisfy ON CONFLICT(id)")
        try library.saveCollection(id: "group", name: "分组")
        XCTAssertEqual(try library.collections().map(\.id), ["group"])
    }

    func testNewerDatabaseWithoutForeignKeyCascadeMustBeRebuilt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appending(path: "ClipboardLibrary.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(current.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        // format.entry_id 外键无 ON DELETE CASCADE：delete(entry)/trim 只删父行，
        // 子行会残留并触发外键约束错误，必须隔离重建。
        let schema = """
            CREATE TABLE entry (
                id TEXT PRIMARY KEY, title TEXT NOT NULL, origin TEXT NOT NULL DEFAULT '',
                created REAL NOT NULL, last_used REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0,
                kind TEXT NOT NULL, fingerprint TEXT UNIQUE, search TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE format (
                entry_id TEXT NOT NULL REFERENCES entry(id),
                position INTEGER NOT NULL, uti TEXT NOT NULL, payload BLOB NOT NULL
            );
            CREATE INDEX format_entry ON format(entry_id);
            CREATE TABLE collection (id TEXT PRIMARY KEY, name TEXT NOT NULL);
            CREATE TABLE membership (
                collection_id TEXT REFERENCES collection(id) ON DELETE CASCADE,
                entry_id TEXT REFERENCES entry(id) ON DELETE CASCADE,
                PRIMARY KEY (collection_id, entry_id)
            );
            CREATE TABLE phrase (id TEXT PRIMARY KEY, trigger TEXT NOT NULL);
            CREATE TABLE phrase_value (
                phrase_id TEXT REFERENCES phrase(id) ON DELETE CASCADE, position INTEGER NOT NULL, value TEXT NOT NULL
            );
            CREATE VIRTUAL TABLE entry_fts USING fts5(
                search, content='entry', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER entry_ai AFTER INSERT ON entry BEGIN
                INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
            END;
            CREATE TRIGGER entry_ad AFTER DELETE ON entry BEGIN
                INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
            END;
            CREATE TRIGGER entry_au AFTER UPDATE OF search ON entry BEGIN
                INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
                INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
            END;
            PRAGMA user_version=9;
            """
        XCTAssertEqual(sqlite3_exec(connection, schema, nil, nil, nil), SQLITE_OK)

        let library = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNotNil(library.recoveryNotice, "A non-cascading format foreign key breaks entry deletion")
        try library.record(title: "fresh", source: "test", kind: .text,
                           formats: [["public.utf8-plain-text": Data("fresh".utf8)]],
                           fingerprint: "fresh", limit: 10, retentionDays: 0)
        let entry = try XCTUnwrap(library.entries().first)
        try library.delete(entry)
        XCTAssertTrue(try library.entries().isEmpty)
    }

    func testNewerDatabaseWithoutEntryIDUniquenessMustBeRebuilt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appending(path: "ClipboardLibrary.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(current.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        // format/membership 的外键都引用 entry.id。id 没有 PRIMARY KEY/UNIQUE 时，
        // SQLite 会把库视为可用，但任何 INSERT 都报 foreign key mismatch，
        // 必须隔离重建。
        let schema = """
            CREATE TABLE entry (
                id TEXT NOT NULL, title TEXT NOT NULL, origin TEXT NOT NULL DEFAULT '',
                created REAL NOT NULL, last_used REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0,
                kind TEXT NOT NULL, fingerprint TEXT UNIQUE, search TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE format (
                entry_id TEXT NOT NULL REFERENCES entry(id) ON DELETE CASCADE,
                position INTEGER NOT NULL, uti TEXT NOT NULL, payload BLOB NOT NULL
            );
            CREATE INDEX format_entry ON format(entry_id);
            CREATE TABLE collection (id TEXT PRIMARY KEY, name TEXT NOT NULL);
            CREATE TABLE membership (
                collection_id TEXT REFERENCES collection(id) ON DELETE CASCADE,
                entry_id TEXT REFERENCES entry(id) ON DELETE CASCADE,
                PRIMARY KEY (collection_id, entry_id)
            );
            CREATE TABLE phrase (id TEXT PRIMARY KEY, trigger TEXT NOT NULL);
            CREATE TABLE phrase_value (
                phrase_id TEXT REFERENCES phrase(id) ON DELETE CASCADE, position INTEGER NOT NULL, value TEXT NOT NULL
            );
            CREATE VIRTUAL TABLE entry_fts USING fts5(
                search, content='entry', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER entry_ai AFTER INSERT ON entry BEGIN
                INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
            END;
            CREATE TRIGGER entry_ad AFTER DELETE ON entry BEGIN
                INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
            END;
            CREATE TRIGGER entry_au AFTER UPDATE OF search ON entry BEGIN
                INSERT INTO entry_fts(entry_fts, rowid, search) VALUES ('delete', old.rowid, old.search);
                INSERT INTO entry_fts(rowid, search) VALUES (new.rowid, new.search);
            END;
            PRAGMA user_version=9;
            """
        XCTAssertEqual(sqlite3_exec(connection, schema, nil, nil, nil), SQLITE_OK)

        let library = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNotNil(library.recoveryNotice, "entry.id must be unique because child foreign keys reference it")
        try library.record(title: "fresh", source: "test", kind: .text,
                           formats: [["public.utf8-plain-text": Data("fresh".utf8)]],
                           fingerprint: "fresh", limit: 10, retentionDays: 0)
        XCTAssertEqual(try library.entries().map(\.title), ["fresh"])
    }

    func testNewerDatabaseWithWrongForeignKeyParentColumnMustBeRebuilt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try ClipboardLibrary(persistent: true, directory: root)
        // format.entry_id 指向 entry(fingerprint) 而非 entry(id)：父表、子列和级联
        // 动作都没变，但唯一列 fingerprint 不是主外键目标，INSERT 子行会按该列
        // 查找父键而失败（code 19），事务回滚后剪贴板无法采集，必须隔离重建。
        try original.database.exec("""
            PRAGMA foreign_keys=OFF;
            BEGIN IMMEDIATE;
            CREATE TABLE format_new (
                entry_id TEXT NOT NULL REFERENCES entry(fingerprint) ON DELETE CASCADE,
                position INTEGER NOT NULL, uti TEXT NOT NULL, payload BLOB NOT NULL
            );
            INSERT INTO format_new SELECT entry_id, position, uti, payload FROM format;
            DROP TABLE format;
            ALTER TABLE format_new RENAME TO format;
            CREATE INDEX format_entry ON format(entry_id);
            COMMIT;
            PRAGMA foreign_keys=ON;
            PRAGMA user_version=9;
            """)

        let library = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNotNil(library.recoveryNotice,
                        "format.entry_id must reference entry.id, not another unique entry column")
        try library.record(title: "fresh", source: "test", kind: .text,
                           formats: [["public.utf8-plain-text": Data("fresh".utf8)]],
                           fingerprint: "fresh", limit: 10, retentionDays: 0)
        XCTAssertEqual(try library.entries().map(\.title), ["fresh"])
    }
}
