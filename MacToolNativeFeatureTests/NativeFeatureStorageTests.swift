import Foundation
@testable import NativeFeatureRuntime
import SQLite3
import XCTest

final class NativeFeatureStorageTests: XCTestCase {
    func testMigrationCopiesSQLiteWithoutOverwritingPluginPreferences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let legacy = root.appendingPathComponent("legacy")
        let destination = root.appendingPathComponent("plugin")
        let suite = "mactool.migration.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(legacy.appendingPathComponent("ClipboardLibrary.sqlite").path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, "PRAGMA journal_mode=WAL; CREATE TABLE sample(value TEXT); INSERT INTO sample VALUES ('kept');", nil, nil, nil), SQLITE_OK)
        defaults.set(12, forKey: "historySize")
        try NativeFeatureStorage.migrate(.clipboard, root: destination, legacy: legacy, defaults: defaults,
            legacyValues: ["historySize": 50, "pasteByDefault": true, "unrelated.setting": true], allowImport: true)
        XCTAssertEqual(defaults.integer(forKey: "historySize"), 12)
        XCTAssertTrue(defaults.bool(forKey: "pasteByDefault"))
        XCTAssertNil(defaults.object(forKey: "unrelated.setting"))
        var copied: OpaquePointer?
        XCTAssertEqual(sqlite3_open(destination.appendingPathComponent("ClipboardLibrary.sqlite").path, &copied), SQLITE_OK)
        defer { sqlite3_close(copied) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(copied, "SELECT value FROM sample", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(statement, 0)), "kept")
    }

    func testPurgedPluginDoesNotReimportLegacyData() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "mactool.migration.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        try NativeFeatureStorage.migrate(.launcher, root: root, legacy: root, defaults: defaults,
            legacyValues: ["EnableShortcut": true], allowImport: false)
        try NativeFeatureStorage.migrate(.launcher, root: root, legacy: root, defaults: defaults,
            legacyValues: ["EnableShortcut": true], allowImport: true)
        XCTAssertNil(defaults.object(forKey: "EnableShortcut"))
    }
}
