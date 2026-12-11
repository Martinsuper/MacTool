#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import Foundation

/// 剪贴板数据库的新版本兼容与自愈。
///
/// 高版本写入的库只要仍保留当前代码依赖的核心表结构就原地使用；结构确实
/// 不兼容时先备份原库，再把工作路径让给一个新库，避免剪贴板功能长期不可用。

extension ClipboardLibrary {
    /// 当前读写路径依赖的最小表结构。未来版本只新增表或列时不影响使用。
    ///
    /// 探测必须覆盖代码真正会读写的每一列（漏掉 `fingerprint` 会让 `record()`
    /// 在“兼容”库上失败）、FTS 表/触发器及其到 entry 的内容绑定、UPSERT 与去重
    /// 依赖的单列唯一约束，以及子表外键引用的父键唯一性与指向（如 `entry.id`
    /// 不唯一会让任何 INSERT 报 "foreign key mismatch"，指向 `entry.fingerprint`
    /// 则让子行 INSERT 报 constraint failed）：结构名称相同但语义不符的库
    /// 必须隔离重建，不能接受后再让正常写入或搜索失败。
    private struct RequiredForeignKey {
        let table: String
        let column: String
        let parentTable: String
        let parentColumn: String
    }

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

        let objects = try database.rows("SELECT name,type,sql FROM sqlite_master") { ($0.string(0), $0.string(1), $0.string(2)) }
        func definition(_ name: String, type: String) -> String? {
            objects.first { $0.0 == name && $0.1 == type }?.2
        }

        // FTS5 虚表必须真实存在、暴露 search 列，并且外部内容绑定到 entry 的 rowid：
        // 只认名称会把结构不兼容的库误判为可用（写入时报 "no column named search"），
        // 绑定到别的内容表则 search() 查不到 entry 的数据。
        guard let fts = definition("entry_fts", type: "table")?.lowercased(),
              fts.contains("virtual table"), fts.contains("fts5"),
              try database.rows("PRAGMA table_info(entry_fts)") { $0.string(1) }.contains("search"),
              Self.ftsOption(fts, is: "content", setTo: "entry"),
              Self.ftsOption(fts, is: "content_rowid", setTo: "rowid") else {
            return false
        }

        // 三个触发器的 SQL 必须确实操作 entry_fts 与 search，不能只看名字存在。
        let triggerFragments: [String: [String]] = [
            "entry_ai": ["insert into entry_fts", "new.search"],
            "entry_ad": ["entry_fts", "old.search"],
            "entry_au": ["entry_fts", "old.search", "new.search"]
        ]
        for (name, fragments) in triggerFragments {
            guard let sql = definition(name, type: "trigger")?.lowercased() else { return false }
            guard fragments.allSatisfy({ sql.contains($0) }) else { return false }
        }

        // 外键关系与当前读写路径一致，级联删除/收藏关系才不会失效。
        // 仅核对父表/列不够：delete(entry) 与 trim() 只删父行，子表清理依赖
        // ON DELETE CASCADE。无级联的库会被接受，随后删除报 foreign key
        // constraint failed（code 19），必须隔离重建。
        // 被引用的父列（foreign_key_list 第 4 列）也必须核对：指向另一个唯一列
        // （如 entry(fingerprint) 而非 entry(id)）的库看似兼容，但 INSERT 子行
        // 会按该列查找父键而失败（code 19），事务回滚后剪贴板仍无法采集。
        let foreignKeys = [
            RequiredForeignKey(table: "format", column: "entry_id", parentTable: "entry", parentColumn: "id"),
            RequiredForeignKey(table: "membership", column: "collection_id", parentTable: "collection", parentColumn: "id"),
            RequiredForeignKey(table: "membership", column: "entry_id", parentTable: "entry", parentColumn: "id"),
            RequiredForeignKey(table: "phrase_value", column: "phrase_id", parentTable: "phrase", parentColumn: "id")
        ]
        for key in foreignKeys {
            let relations = try database.rows("PRAGMA foreign_key_list(\(key.table))") {
                ($0.string(2), $0.string(3), $0.string(4), $0.string(6).uppercased())
            }
            guard relations.contains(where: {
                $0.0 == key.parentTable && $0.1 == key.column && $0.2 == key.parentColumn && $0.3 == "CASCADE"
            }) else {
                return false
            }
        }

        // 单列唯一约束：saveCollection/savePhrase 的 ON CONFLICT(id) 遇到没有
        // 唯一约束的 id 会抛 "does not match any PRIMARY KEY or UNIQUE
        // constraint"；record() 依赖 fingerprint 去重。更关键的是 format 与
        // membership 的外键都指向 entry.id，父键不唯一时 SQLite 会直接报
        // "foreign key mismatch - membership referencing entry"，任何 INSERT
        // 都失败。缺任一约束都必须隔离重建，不能接受后再让正常写入失败。
        guard try hasUniqueColumn(in: "collection", named: "id", database: database),
              try hasUniqueColumn(in: "phrase", named: "id", database: database),
              try hasUniqueColumn(in: "entry", named: "id", database: database),
              try hasUniqueColumn(in: "entry", named: "fingerprint", database: database) else {
            return false
        }
        return true
    }

    /// FTS5 选项值在 SQL 中可能带引号、空格或不同大小写，归一化后再核对其绑定值。
    private static func ftsOption(_ definition: String, is key: String, setTo value: String) -> Bool {
        let normalized = definition.replacingOccurrences(of: "\"", with: "'")
                                   .replacingOccurrences(of: "`", with: "'")
                                   .filter { !$0.isWhitespace }
        return normalized.contains("\(key)='\(value)'")
    }

    /// 单列唯一约束存在时，SQLite 会为其生成唯一索引（含主键的自动索引）。
    /// 只认「唯一 + 单列」还不够：partial index（带 WHERE 子句）不能满足
    /// saveCollection/savePhrase 的 ON CONFLICT(id)，会把库误判为可用后在
    /// 正常写入时抛 "does not match any PRIMARY KEY or UNIQUE constraint"。
    /// index_list 的第 5 列为 partial，必须排除。
    private static func hasUniqueColumn(in table: String, named column: String, database: SQLiteDatabase) throws -> Bool {
        let indexes = try database.rows("PRAGMA index_list(\(table))") {
            ($0.string(1), $0.integer(2) != 0, $0.integer(4) == 0)
        }
        for (name, unique, nonPartial) in indexes where unique && nonPartial {
            let columns = try database.rows("PRAGMA index_info(\(name))") { $0.string(2) }
            if columns == [column] { return true }
        }
        return false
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

#endif
