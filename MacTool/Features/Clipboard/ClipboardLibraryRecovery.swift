import Foundation

/// 剪贴板数据库的新版本兼容与自愈。
///
/// 高版本写入的库只要仍保留当前代码依赖的核心表结构就原地使用；结构确实
/// 不兼容时先备份原库，再把工作路径让给一个新库，避免剪贴板功能长期不可用。

extension ClipboardLibrary {
    /// 当前读写路径依赖的最小表结构。未来版本只新增表或列时不影响使用。
    ///
    /// 探测必须覆盖代码真正会读写的每一列（漏掉 `fingerprint` 会让 `record()`
    /// 在“兼容”库上失败），以及 FTS 表/触发器与去重约束：触发器存在而虚表缺失
    /// 会让每次写入报错，唯一索引缺失则 `record()` 的去重失效。
    static func hasUsableSchema(_ database: SQLiteDatabase) throws -> Bool {
        let required: [(String, Set<String>)] = [
            ("entry", ["id", "title", "origin", "created", "last_used", "pinned", "kind", "fingerprint", "search"]),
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

        let objects = try database.rows("SELECT name,type FROM sqlite_master") { ($0.string(0), $0.string(1)) }
        let tables = Set(objects.filter { $1 == "table" }.map(\.0))
        let triggers = Set(objects.filter { $1 == "trigger" }.map(\.0))
        guard tables.contains("entry_fts") else { return false }
        guard ["entry_ai", "entry_ad", "entry_au"].allSatisfy({ triggers.contains($0) }) else { return false }

        // record() 按 fingerprint 去重，依赖单列唯一索引。
        let indexes = try database.rows("PRAGMA index_list(entry)") { ($0.string(1), $0.integer(2) != 0) }
        var hasFingerprintUniqueness = false
        for (name, unique) in indexes where unique {
            let columns = try database.rows("PRAGMA index_info(\(name))") { $0.string(2) }
            if columns == ["fingerprint"] { hasFingerprintUniqueness = true; break }
        }
        return hasFingerprintUniqueness
    }

    /// 把不兼容的库移出工作路径，并尽量留下可手工恢复的快照。
    /// 返回是否确实生成了快照，调用方据此给出如实的恢复提示。
    @discardableResult
    static func quarantineIncompatibleDatabase(at location: URL, version: Int64) throws -> Bool {
        let manager = FileManager.default
        let directory = location.deletingLastPathComponent()
        let backups = directory.appending(path: "Clipboard Backups")
        try manager.createDirectory(at: backups, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        // 备份目录由本应用管理；权限被改动时先恢复，避免快照静默失败。
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backups.path)
        let suffix = "v\(version)-\(UUID().uuidString)"
        let quarantined = directory.appending(path: ".ClipboardLibrary-unsupported-\(suffix).sqlite")
        let snapshot = backups.appending(path: "Clipboard-unsupported-\(suffix).sqlite")

        // 直接搬动仍被连接持有的 WAL 库会丢失未 checkpoint 的数据，且缺同名 -wal
        // 时无法只读打开。先用 sqlite3_backup 生成含 WAL 数据的独立快照（DELETE
        // 日志模式、可单独读取），再让工作路径指向新库，原文件只作清理。
        let quarantinedCopy = (try? SQLiteBackup.create(from: location, at: quarantined)) != nil
        let backedUp = (try? SQLiteBackup.create(from: location, at: snapshot)) != nil
        if !quarantinedCopy {
            // 快照确实失败时退而保留原始文件三件套；搬动失败则中止，
            // 绝不删除尚未妥善保存的原库。
            try manager.moveItem(at: location, to: quarantined)
            for sidecar in ["-wal", "-shm"] {
                let source = URL(filePath: location.path + sidecar)
                if manager.fileExists(atPath: source.path) {
                    try? manager.moveItem(at: source, to: URL(filePath: quarantined.path + sidecar))
                }
            }
        }
        try? manager.removeItem(at: location)
        for sidecar in ["-wal", "-shm"] {
            try? manager.removeItem(at: URL(filePath: location.path + sidecar))
        }
        return backedUp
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
