import Foundation
import SQLite3
import XCTest
@testable import MacTool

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
}
