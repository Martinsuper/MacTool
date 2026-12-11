import Foundation
@testable import NativeFeatureRuntime
import SQLite3
import XCTest

final class ClipboardSearchTests: XCTestCase {
    func testIndexedFormSplitsIdeographsAndKeepsLatinWords() {
        XCTAssertEqual(ClipboardSearchTokenizer.indexed("中文搜索 Hello World"),
                       "中 文 搜 索 hello world")
        XCTAssertEqual(ClipboardSearchTokenizer.indexed("剪贴板：效率！"),
                       "剪 贴 板 效 率")
        XCTAssertEqual(ClipboardSearchTokenizer.indexed("abc-DEF_123"),
                       "abc def 123")
        XCTAssertEqual(ClipboardSearchTokenizer.indexed("😀 emoji"),
                       "emoji")
    }

    func testMatchExpressionBuildsPhrasesAndPrefixes() {
        XCTAssertEqual(ClipboardSearchTokenizer.matchExpression(for: "剪贴板"),
                       "\"剪 贴 板\"*")
        XCTAssertEqual(ClipboardSearchTokenizer.matchExpression(for: "clip"),
                       "\"clip\"*")
        XCTAssertEqual(ClipboardSearchTokenizer.matchExpression(for: "FTS5 中文"),
                       "\"fts5\"* \"中 文\"*")
        // FTS5 syntax characters must never reach the MATCH expression.
        XCTAssertEqual(ClipboardSearchTokenizer.matchExpression(for: "\"quote OR * NEAR("),
                       "\"quote\"* \"or\"* \"near\"*")
        XCTAssertEqual(ClipboardSearchTokenizer.matchExpression(for: "  "), "")
    }

    @MainActor
    func testChineseSubstringAndLatinPrefixSearch() throws {
        let library = try ClipboardLibrary(persistent: false)
        try record(library, title: "剪贴板效率闭环第一次评审", fingerprint: "a")
        try record(library, title: "周会纪要：拖动排序", fingerprint: "b")
        try record(library, title: "release notes v1.0.6", fingerprint: "c")
        try record(library, title: "设计稿评审 界面间距", fingerprint: "d")

        XCTAssertEqual(try library.search("效率").map(\.title), ["剪贴板效率闭环第一次评审"])
        XCTAssertEqual(try library.search("纪要").map(\.title), ["周会纪要：拖动排序"])
        // The character right before a match must also work (substring, not prefix of the title).
        XCTAssertEqual(try library.search("评审").count, 2)
        XCTAssertEqual(try library.search("rele").map(\.title), ["release notes v1.0.6"])
        XCTAssertEqual(try library.search("NOTES").map(\.title), ["release notes v1.0.6"])
        XCTAssertEqual(try library.search("不存在的词"), [])
        XCTAssertEqual(try library.search("效率 评审").count, 1)
        XCTAssertEqual(try library.search("").count, 4)
    }

    @MainActor
    func testSearchResultsPreferPinnedEntriesAndRespectLimit() throws {
        let library = try ClipboardLibrary(persistent: false)
        try record(library, title: "批量粘贴 一", fingerprint: "1")
        try record(library, title: "批量粘贴 二", fingerprint: "2")
        let pinned = try XCTUnwrap(try library.entries().first { $0.title == "批量粘贴 二" })
        try library.pin(pinned)

        XCTAssertEqual(try library.search("批量").first?.title, "批量粘贴 二")
        XCTAssertEqual(try library.search("批量", limit: 1).count, 1)
    }

    @MainActor
    func testDeletingAndTrimmingEntriesRemovesThemFromTheIndex() throws {
        let library = try ClipboardLibrary(persistent: false)
        try record(library, title: "临时索引条目 alpha", fingerprint: "x")
        try record(library, title: "临时索引条目 beta", fingerprint: "y")
        XCTAssertEqual(try library.search("索引").count, 2)

        let alpha = try XCTUnwrap(try library.search("alpha").first)
        try library.delete(alpha)
        XCTAssertEqual(try library.search("索引").map(\.title), ["临时索引条目 beta"])

        try record(library, title: "临时索引条目 gamma", fingerprint: "z")
        try library.trim(limit: 1, retentionDays: 0)
        XCTAssertEqual(try library.search("索引").count, 1)
    }

    /// Entries imported from the legacy MacTool database must be searchable too.
    @MainActor
    func testLegacyImportBackfillsTheSearchIndex() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appending(path: "Clipboard.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(old.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let schema = """
            CREATE TABLE ZHISTORYITEM(Z_PK, ZTITLE, ZAPPLICATION, ZFIRSTCOPIEDAT, ZLASTCOPIEDAT, ZPIN);
            CREATE TABLE ZHISTORYITEMCONTENT(Z_PK, ZITEM, ZTYPE, ZVALUE);
            INSERT INTO ZHISTORYITEM VALUES (1, '导入的中文剪贴板内容', 'test', 40, 80, NULL);
            INSERT INTO ZHISTORYITEMCONTENT VALUES (1, 1, 'public.utf8-plain-text', x'74657874');
            """
        XCTAssertEqual(sqlite3_exec(connection, schema, nil, nil, nil), SQLITE_OK)

        let library = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertEqual(try library.search("中文剪贴").count, 1)
        XCTAssertEqual(try library.search("导入").count, 1)
    }

    /// A database created by the previous release (user_version 1) must gain the
    /// FTS index on first open without losing rows.
    @MainActor
    func testVersionOneLibraryMigratesToFullTextSearch() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appending(path: "ClipboardLibrary.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &connection), SQLITE_OK)
        let schema = """
            CREATE TABLE entry (
                id TEXT PRIMARY KEY, title TEXT NOT NULL, origin TEXT NOT NULL DEFAULT '',
                created REAL NOT NULL, last_used REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0,
                kind TEXT NOT NULL, fingerprint TEXT UNIQUE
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
            INSERT INTO entry VALUES ('legacy','迁移前的剪贴板条目','test',40,80,0,'text','fp');
            INSERT INTO format VALUES ('legacy',0,'public.utf8-plain-text',x'74657874');
            PRAGMA user_version=1;
            """
        XCTAssertEqual(sqlite3_exec(connection, schema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)

        let library = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertEqual(try library.entries().count, 1)
        XCTAssertEqual(try library.search("剪贴板").map(\.id), ["legacy"])
        XCTAssertEqual(try library.search("迁移前").count, 1)
        let reopened = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertEqual(try reopened.search("剪贴板").count, 1)
    }

    @MainActor
    private func record(_ library: ClipboardLibrary, title: String, fingerprint: String) throws {
        try library.record(title: title, source: "test", kind: .text,
                           formats: [["public.utf8-plain-text": Data(title.utf8)]],
                           fingerprint: fingerprint, limit: 100, retentionDays: 0)
    }
}
