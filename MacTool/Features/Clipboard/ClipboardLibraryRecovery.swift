import Foundation

/// 剪贴板数据库的新版本兼容与自愈。
///
/// 高版本写入的库只要仍保留当前代码依赖的核心表结构就原地使用；结构确实
/// 不兼容时先备份原库，再把工作路径让给一个新库，避免剪贴板功能长期不可用。

extension ClipboardLibrary {
    /// 当前读写路径依赖的最小表结构。未来版本只新增表或列时不影响使用。
    static func hasUsableSchema(_ database: SQLiteDatabase) throws -> Bool {
        let required: [(String, Set<String>)] = [
            ("entry", ["id", "title", "origin", "created", "last_used", "pinned", "kind", "search"]),
            ("format", ["entry_id", "position", "uti", "payload"]),
            ("collection", ["id", "name"]),
            ("membership", ["collection_id", "entry_id"]),
            ("phrase", ["id", "trigger"]),
            ("phrase_value", ["phrase_id", "position", "value"])
        ]
        for (table, columns) in required {
            let existing = try database.rows("PRAGMA table_info(\(table))") { $0.string(1) }
            guard Set(existing).isSuperset(of: columns) else { return false }
        }
        return true
    }

    /// 把不兼容的库移出工作路径，并在备份目录留下可手工恢复的快照。
    static func quarantineIncompatibleDatabase(at location: URL, version: Int64) throws {
        let manager = FileManager.default
        let directory = location.deletingLastPathComponent()
        let backups = directory.appending(path: "Clipboard Backups")
        try manager.createDirectory(at: backups, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let suffix = "v\(version)-\(UUID().uuidString)"
        // 快照失败也不能把用户锁在不可用状态：原库随后会被改名保留，可手工恢复。
        try? SQLiteBackup.create(from: location, at: backups.appending(path: "Clipboard-unsupported-\(suffix).sqlite"))
        let quarantined = directory.appending(path: ".ClipboardLibrary-unsupported-\(suffix).sqlite")
        try manager.moveItem(at: location, to: quarantined)
        for sidecar in ["-wal", "-shm"] {
            let url = URL(filePath: location.path + sidecar)
            if manager.fileExists(atPath: url.path) { try? manager.removeItem(at: url) }
        }
    }
}

enum ClipboardDataError: LocalizedError {
    case incompatibleVersion
    case unsupportedArchive
    var errorDescription: String? {
        switch self {
        case .incompatibleVersion: "剪贴板数据库版本不受支持。"
        case .unsupportedArchive: "剪贴板归档版本不受支持。"
        }
    }
}
