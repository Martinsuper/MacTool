#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import Foundation
import SQLite3

enum SQLiteBackup {
    static func create(from source: URL, at destination: URL) throws {
        let stagingDirectory = destination.deletingLastPathComponent().appending(path: ".backup-\(UUID())")
        let staged = stagingDirectory.appending(path: "snapshot.sqlite")
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stagingDirectory) }

        guard FileManager.default.createFile(atPath: staged.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try copyDatabase(source, to: staged)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        try FileManager.default.moveItem(at: staged, to: destination)
    }

    private static func copyDatabase(_ source: URL, to destination: URL) throws {
        let input = try open(source, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(input) }
        let output = try open(destination, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        defer { sqlite3_close(output) }
        sqlite3_busy_timeout(input, 1_500)
        sqlite3_busy_timeout(output, 1_500)

        guard let backup = sqlite3_backup_init(output, "main", input, "main") else {
            throw DatabaseError(code: sqlite3_errcode(output))
        }
        let stepResult = sqlite3_backup_step(backup, -1)
        let finishResult = sqlite3_backup_finish(backup)
        guard stepResult == SQLITE_DONE else { throw DatabaseError(code: stepResult) }
        guard finishResult == SQLITE_OK else { throw DatabaseError(code: finishResult) }

        // Backups are standalone SQLite files, including data still in the source WAL.
        let checkpoint = sqlite3_wal_checkpoint_v2(output, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        guard checkpoint == SQLITE_OK else { throw DatabaseError(code: checkpoint) }
        var pragma: OpaquePointer?
        let status = sqlite3_prepare_v2(output, "PRAGMA journal_mode=DELETE", -1, &pragma, nil)
        guard status == SQLITE_OK, let pragma else { throw DatabaseError(code: status) }
        defer { sqlite3_finalize(pragma) }
        let step = sqlite3_step(pragma)
        guard step == SQLITE_ROW, let mode = sqlite3_column_text(pragma, 0),
              String(cString: mode).lowercased() == "delete" else { throw DatabaseError(code: step) }
    }

    private static func open(_ url: URL, flags: Int32) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw DatabaseError(code: status)
        }
        return handle
    }

    private struct DatabaseError: LocalizedError {
        let code: Int32
        var errorDescription: String? {
            String(localized: "无法创建剪贴板数据库备份（SQLite \(code)）。")
        }
    }
}

#endif
