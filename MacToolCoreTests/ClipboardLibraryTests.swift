import Foundation
@testable import MacTool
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
}
