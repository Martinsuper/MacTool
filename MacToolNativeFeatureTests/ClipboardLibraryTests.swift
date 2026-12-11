import Foundation
@testable import NativeFeatureRuntime
import SQLite3
import XCTest

final class ClipboardLibraryTests: XCTestCase {
    @MainActor
    func testCopiesRetainVariantsAndProtectCollectedItems() async throws {
        let library = try ClipboardLibrary(persistent: false)
        let bytes = Data("first payload".utf8)
        let variants = [["public.utf8-plain-text": bytes, "public.html": Data("<b>first payload</b>".utf8)]]
        try library.record(title: "first", source: "test", kind: .text, formats: variants,
                           fingerprint: "first", limit: 1, retentionDays: 0)
        try library.record(title: "first", source: "test", kind: .text, formats: variants,
                           fingerprint: "first", limit: 1, retentionDays: 0)
        XCTAssertEqual(try library.entries().count, 1)
        let first = try XCTUnwrap(library.entries().first)
        XCTAssertEqual(try library.formats(id: first.id), variants)

        try library.saveCollection(id: "collection", name: "保存")
        try library.toggleMembership(entry: first.id, collection: "collection")
        for title in ["second", "third"] {
            try library.record(title: title, source: "", kind: .text, formats: variants,
                               fingerprint: title, limit: 1, retentionDays: 0)
        }
        XCTAssertEqual(Set(try library.entries().map(\.title)), ["first", "third"])
        try library.clear(includePinned: false)
        XCTAssertEqual(try library.entries().map(\.id), [first.id])
        try library.clear(includePinned: true)
        XCTAssertTrue(try library.membership().isEmpty)
    }

    @MainActor
    func testUpgradeUsesWALSnapshotAndPreservesSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appending(path: "Clipboard.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(old.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let schema = """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE ZHISTORYITEM(Z_PK, ZTITLE, ZAPPLICATION, ZFIRSTCOPIEDAT, ZLASTCOPIEDAT, ZPIN);
            CREATE TABLE ZHISTORYITEMCONTENT(Z_PK, ZITEM, ZTYPE, ZVALUE);
            CREATE TABLE ZCLIPBOARDCOLLECTION(Z_PK, ZNAME);
            CREATE TABLE ZCLIPBOARDCOLLECTIONMEMBERSHIP(ZCOLLECTION, ZHISTORYITEM);
            CREATE TABLE ZSHORTCUTPHRASE(Z_PK, ZTRIGGER);
            CREATE TABLE ZSHORTCUTPHRASECANDIDATE(Z_PK, ZPHRASE, ZCONTENT);
            INSERT INTO ZHISTORYITEM VALUES (1, 'clipboard content', 'test', 40, 80, '1');
            INSERT INTO ZHISTORYITEMCONTENT VALUES (1, 1, 'public.utf8-plain-text', x'74657874');
            INSERT INTO ZCLIPBOARDCOLLECTION VALUES (2, 'test group');
            INSERT INTO ZCLIPBOARDCOLLECTIONMEMBERSHIP VALUES (2, 1);
            INSERT INTO ZSHORTCUTPHRASE VALUES (3, 'trigger');
            INSERT INTO ZSHORTCUTPHRASECANDIDATE VALUES (4, 3, 'one'), (5, 3, 'two');
            """
        XCTAssertEqual(sqlite3_exec(connection, schema, nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path + "-wal"))

        let library = try ClipboardLibrary(persistent: true, directory: root)
        let item = try XCTUnwrap(library.entries().first)
        XCTAssertEqual(item.title, "clipboard content")
        XCTAssertTrue(item.pinned)
        XCTAssertEqual(try library.formats(id: item.id), [["public.utf8-plain-text": Data("text".utf8)]])
        XCTAssertEqual(try library.membership(), ["import-2": [item.id]])
        XCTAssertEqual(try library.phrases().first?.values, ["one", "two"])

        let backups = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Clipboard Backups").path)
        XCTAssertEqual(backups.count, 1, "Backup directory contents: \(backups)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path + "-wal"))
        let reopened = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertEqual(try reopened.entries().map(\.id), [item.id])
    }

    @MainActor
    func testNewerCompatibleDatabaseKeepsHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ClipboardLibrary(persistent: true, directory: root)
        let variants = [["public.utf8-plain-text": Data("kept".utf8)]]
        try library.record(title: "kept", source: "test", kind: .text, formats: variants,
                           fingerprint: "kept", limit: 10, retentionDays: 0)

        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(try XCTUnwrap(library.databaseURL).path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, "PRAGMA user_version=9;", nil, nil, nil), SQLITE_OK)

        let reopened = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNil(reopened.recoveryNotice)
        let kept = try XCTUnwrap(reopened.entries().first)
        XCTAssertEqual(kept.title, "kept")
        XCTAssertEqual(try reopened.formats(id: kept.id), variants)
        try reopened.record(title: "added", source: "test", kind: .text, formats: variants,
                            fingerprint: "added", limit: 10, retentionDays: 0)
        XCTAssertEqual(Set(try reopened.entries().map(\.title)), ["kept", "added"])
    }

    @MainActor
    func testIncompatibleNewerDatabaseIsBackedUpAndRebuilt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appending(path: "ClipboardLibrary.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(current.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let schema = "CREATE TABLE future_only(x); PRAGMA user_version=9;"
        XCTAssertEqual(sqlite3_exec(connection, schema, nil, nil, nil), SQLITE_OK)

        let library = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNotNil(library.recoveryNotice)
        XCTAssertTrue(try library.entries().isEmpty)
        let backups = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Clipboard Backups").path)
        XCTAssertEqual(backups.count, 1, "Backup directory contents: \(backups)")
        XCTAssertTrue(backups.first?.contains("unsupported") == true)
        try library.record(title: "fresh", source: "test", kind: .text,
                           formats: [["public.utf8-plain-text": Data("fresh".utf8)]],
                           fingerprint: "fresh", limit: 10, retentionDays: 0)
        XCTAssertEqual(try library.entries().map(\.title), ["fresh"])
        let reopened = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNil(reopened.recoveryNotice)
        XCTAssertEqual(try reopened.entries().map(\.title), ["fresh"])
    }

    @MainActor
    func testBrokenSourceDoesNotCreateAnEmptyReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appending(path: "Clipboard.sqlite")
        let original = Data("invalid sqlite bytes".utf8)
        try original.write(to: old)

        XCTAssertThrowsError(try ClipboardLibrary(persistent: true, directory: root))
        XCTAssertEqual(try Data(contentsOf: old), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "ClipboardLibrary.sqlite").path))
    }

    @MainActor
    func testNewerDatabaseMissingFingerprintIsRebuilt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appending(path: "ClipboardLibrary.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(current.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let schema = """
            CREATE TABLE entry (
                id TEXT PRIMARY KEY, title TEXT NOT NULL, origin TEXT NOT NULL DEFAULT '',
                created REAL NOT NULL, last_used REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0,
                kind TEXT NOT NULL, search TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE format (
                entry_id TEXT NOT NULL REFERENCES entry(id) ON DELETE CASCADE,
                position INTEGER NOT NULL, uti TEXT NOT NULL, payload BLOB NOT NULL
            );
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
            PRAGMA user_version=9;
            """
        XCTAssertEqual(sqlite3_exec(connection, schema, nil, nil, nil), SQLITE_OK)

        let library = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNotNil(library.recoveryNotice)
        try library.record(title: "fresh", source: "test", kind: .text,
                           formats: [["public.utf8-plain-text": Data("fresh".utf8)]],
                           fingerprint: "fresh", limit: 10, retentionDays: 0)
        XCTAssertEqual(try library.entries().map(\.title), ["fresh"])
    }

    @MainActor
    func testFailedBackupStillPreservesCommittedWalData() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try ClipboardLibrary(persistent: true, directory: root)
        try original.database.exec("PRAGMA wal_autocheckpoint=0")
        try original.record(title: "wal-only", source: "test", kind: .text,
                            formats: [["public.utf8-plain-text": Data("wal-only".utf8)]],
                            fingerprint: "wal-only", limit: 10, retentionDays: 0)
        let current = try XCTUnwrap(original.databaseURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path + "-wal"))
        try original.database.exec("DROP TABLE phrase; PRAGMA user_version=9;")

        let backups = root.appending(path: "Clipboard Backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: backups.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backups.path)
            try? FileManager.default.removeItem(at: root)
        }

        try withExtendedLifetime(original) {
            _ = try ClipboardLibrary(persistent: true, directory: root)
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: backups.path).isEmpty,
                           "A recoverable snapshot must exist even when the backup path is constrained")
            let quarantinedName = try FileManager.default.contentsOfDirectory(atPath: root.path)
                .first { $0.hasPrefix(".ClipboardLibrary-unsupported-") }
            let quarantined = root.appending(path: try XCTUnwrap(quarantinedName))
            let database = try SQLiteDatabase(path: quarantined.path, flags: SQLITE_OPEN_READONLY)
            XCTAssertEqual(try database.scalar("SELECT count(*) FROM entry"), 1,
                           "The quarantined database must retain the committed WAL row")
        }
    }

    @MainActor
    func testNewerDatabaseWithIncompatibleFtsIsRebuilt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appending(path: "ClipboardLibrary.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(current.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        // 高版本库保留所有探测过的名称（表、列、触发器、唯一索引），但 FTS5 表缺少
        // 写入依赖的 search 列——只按名称探测会误判兼容，record() 随后必然失败。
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
            CREATE VIRTUAL TABLE entry_fts USING fts5(body, content='entry', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2');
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
        XCTAssertNotNil(library.recoveryNotice, "An FTS5 table without `search` must be rejected as incompatible")
        try library.record(title: "fresh", source: "test", kind: .text,
                           formats: [["public.utf8-plain-text": Data("fresh".utf8)]],
                           fingerprint: "fresh", limit: 10, retentionDays: 0)
        XCTAssertEqual(try library.entries().map(\.title), ["fresh"])
    }

    @MainActor
    func testNewerDatabaseWithAddedColumnsKeepsAllWritePathsUsable() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ClipboardLibrary(persistent: true, directory: root)
        let variants = [["public.utf8-plain-text": Data("kept".utf8)]]
        try library.record(title: "kept", source: "test", kind: .text, formats: variants,
                           fingerprint: "kept", limit: 10, retentionDays: 0)

        // 前向迁移给每张表增加带默认值的新列。探测接受“必需列超集”，因此
        // 所有写入必须显式声明目标列，让新增列自动取默认值。
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(try XCTUnwrap(library.databaseURL).path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let migrations = """
            ALTER TABLE entry ADD COLUMN future_entry TEXT NOT NULL DEFAULT '';
            ALTER TABLE format ADD COLUMN future_metadata TEXT NOT NULL DEFAULT '';
            ALTER TABLE collection ADD COLUMN future_label TEXT NOT NULL DEFAULT '';
            ALTER TABLE membership ADD COLUMN future_flag TEXT NOT NULL DEFAULT '';
            ALTER TABLE phrase ADD COLUMN future_hint TEXT NOT NULL DEFAULT '';
            ALTER TABLE phrase_value ADD COLUMN future_note TEXT NOT NULL DEFAULT '';
            PRAGMA user_version=9;
            """
        XCTAssertEqual(sqlite3_exec(connection, migrations, nil, nil, nil), SQLITE_OK)

        let reopened = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNil(reopened.recoveryNotice, "A forward-migrated superset schema must stay compatible")
        XCTAssertEqual(try reopened.entries().map(\.title), ["kept"])

        // 采集：entry + format（验收复现用例）。
        try reopened.record(title: "added", source: "test", kind: .text, formats: variants,
                            fingerprint: "added", limit: 10, retentionDays: 0)
        let added = try XCTUnwrap(reopened.entries().first { $0.title == "added" })
        XCTAssertEqual(try reopened.formats(id: added.id), variants)

        // 收藏：collection + membership。
        try reopened.saveCollection(id: "group", name: "分组")
        try reopened.toggleMembership(entry: added.id, collection: "group")
        XCTAssertEqual(try reopened.membership(), ["group": [added.id]])

        // 短语：phrase + phrase_value。
        try reopened.savePhrase(ClipPhrase(id: "phrase", trigger: "hi", values: ["one", "two"]))
        XCTAssertEqual(try reopened.phrases().first?.values, ["one", "two"])

        // 归档恢复：一次覆盖全部写入表。
        let archive = ClipboardArchive(
            entries: [.init(id: "archive-entry", title: "archive", source: "test", created: 1,
                            lastUsed: 2, pinned: false, kind: "text", fingerprint: "archive", formats: variants)],
            collections: [.init(id: "archive-group", name: "归档分组")],
            membership: [.init(collection: "archive-group", entry: "archive-entry")],
            phrases: [.init(id: "archive-phrase", trigger: "archive-hi", values: ["value"])]
        )
        let summary = try reopened.importArchive(archive)
        XCTAssertEqual(summary.entries, 1)
        XCTAssertEqual(summary.collections, 1)
        XCTAssertEqual(summary.phrases, 1)
        let imported = try XCTUnwrap(reopened.entries().first { $0.title == "archive" })
        XCTAssertEqual(try reopened.formats(id: imported.id), variants)
        XCTAssertEqual(try reopened.membership()["archive-group"], Set([imported.id]))
        XCTAssertEqual(try reopened.phrases().first { $0.id == "archive-phrase" }?.values, ["value"])

        let final = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertNil(final.recoveryNotice)
        XCTAssertTrue(Set(try final.entries().map(\.title)).isSuperset(of: ["kept", "added", "archive"]))
    }

    @MainActor
    func testImportLibraryWithAddedColumnsInTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appending(path: "Clipboard.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(legacy.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let schema = """
            CREATE TABLE ZHISTORYITEM(Z_PK, ZTITLE, ZAPPLICATION, ZFIRSTCOPIEDAT, ZLASTCOPIEDAT, ZPIN);
            CREATE TABLE ZHISTORYITEMCONTENT(Z_PK, ZITEM, ZTYPE, ZVALUE);
            CREATE TABLE ZCLIPBOARDCOLLECTION(Z_PK, ZNAME);
            CREATE TABLE ZCLIPBOARDCOLLECTIONMEMBERSHIP(ZCOLLECTION, ZHISTORYITEM);
            CREATE TABLE ZSHORTCUTPHRASE(Z_PK, ZTRIGGER);
            CREATE TABLE ZSHORTCUTPHRASECANDIDATE(Z_PK, ZPHRASE, ZCONTENT);
            INSERT INTO ZHISTORYITEM VALUES (1, 'legacy content', 'test', 40, 80, NULL);
            INSERT INTO ZHISTORYITEMCONTENT VALUES (1, 1, 'public.utf8-plain-text', x'74657874');
            INSERT INTO ZCLIPBOARDCOLLECTION VALUES (2, 'legacy group');
            INSERT INTO ZCLIPBOARDCOLLECTIONMEMBERSHIP VALUES (2, 1);
            INSERT INTO ZSHORTCUTPHRASE VALUES (3, 'legacy trigger');
            INSERT INTO ZSHORTCUTPHRASECANDIDATE VALUES (4, 3, 'one'), (5, 3, 'two');
            """
        XCTAssertEqual(sqlite3_exec(connection, schema, nil, nil, nil), SQLITE_OK)

        let targetRoot = root.appending(path: "target")
        try FileManager.default.createDirectory(at: targetRoot, withIntermediateDirectories: false)
        _ = try ClipboardLibrary(persistent: true, directory: targetRoot)
        let target = try SQLiteDatabase(path: targetRoot.appending(path: "ClipboardLibrary.sqlite").path,
                                        flags: SQLITE_OPEN_READWRITE)
        try target.exec("""
            ALTER TABLE entry ADD COLUMN future_entry TEXT NOT NULL DEFAULT '';
            ALTER TABLE format ADD COLUMN future_metadata TEXT NOT NULL DEFAULT '';
            ALTER TABLE collection ADD COLUMN future_label TEXT NOT NULL DEFAULT '';
            ALTER TABLE membership ADD COLUMN future_flag TEXT NOT NULL DEFAULT '';
            ALTER TABLE phrase ADD COLUMN future_hint TEXT NOT NULL DEFAULT '';
            ALTER TABLE phrase_value ADD COLUMN future_note TEXT NOT NULL DEFAULT '';
            """)
        try ClipboardLibrary.importLibrary(legacy, into: target)

        XCTAssertEqual(try target.scalar("SELECT count(*) FROM entry"), 1)
        XCTAssertEqual(try target.scalar("SELECT count(*) FROM format"), 1)
        XCTAssertEqual(try target.scalar("SELECT count(*) FROM collection"), 1)
        XCTAssertEqual(try target.scalar("SELECT count(*) FROM membership"), 1)
        XCTAssertEqual(try target.scalar("SELECT count(*) FROM phrase"), 1)
        XCTAssertEqual(try target.scalar("SELECT count(*) FROM phrase_value"), 2)
    }
}
