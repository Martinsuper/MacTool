//
// PluginUpdateJournal.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 更新恢复日志（T33，docs/plugin-implementation-tasks.md T33；
// docs/plugin-architecture.md 第 10 节「活动版本与数据切换写入恢复
// 日志」）：
// - 日志后端沿 T31 PluginManagementBackend 形态：只负责原始字节的
//   读取与写入（nil 表示清除），内存与文件双实现，文件实现原子落盘；
// - 每条日志覆盖整单更新事务：事务标识、插件 ID、旧/新版本、旧管理
//   记录快照字节、新记录意图、新旧清单、阶段与注入时钟时间戳；
// - 日志文件为带模式版本的单对象（StrictJSON 编码，条目按插件 ID 与
//   事务标识确定性排序）；解码失败统一抛仅含字节数的结构化诊断，
//   绝不回显日志原文、绝不静默覆盖损坏日志；
// - 阶段推进与切换点严格对应（已准备 → 已切换记录 → 已切换目录 →
//   已提交；失败回滚标记已回滚后由事务清除整条日志）。本文件只负责
//   日志的账本语义，切换与回滚编排见 PluginUpdateTransaction.swift。
//

import Foundation
import PluginSDK

// MARK: - 阶段

/// 更新事务日志阶段：与备份/记录切换/目录切换/提交里程碑一一对应。
public enum PluginUpdateJournalPhase: String, Sendable, Hashable, Equatable, CaseIterable {
    /// 已准备：备份快照与新记录意图已落盘，尚未切换任何现状。
    case prepared
    /// 已切换记录：管理记录已切换为新记录意图（目录仍为旧清单）。
    case recordSwitched
    /// 已切换目录：目录清单已切换为新清单（健康检查/提交未完成）。
    case directorySwitched
    /// 已提交：健康检查通过且提交点已标记；恢复时向前收敛为新版本。
    case committed
    /// 已回滚：失败路径已发起回滚；恢复时继续回滚到备份快照。
    case rolledBack
}

// MARK: - 日志条目

/// 单条更新事务日志：可独立恢复旧/新两侧现状所需的全部快照事实。
public struct PluginUpdateJournalEntry: Sendable, Equatable {
    /// 事务标识（事务内唯一，由事务生成）。
    public let transactionID: String
    /// 插件稳定命名空间 ID。
    public let pluginID: PluginID
    /// 旧活动版本（与旧记录及旧清单版本一致）。
    public let oldVersion: SemanticVersion
    /// 新活动版本（与新记录意图及新清单版本一致）。
    public let newVersion: SemanticVersion
    /// 旧管理记录快照字节：旧记录 `jsonRepresentation` 的 StrictJSON
    /// 编码字节，恢复回滚时逐字段（含时间戳）还原。
    public let oldRecordSnapshotBytes: Data
    /// 新记录意图：数据迁移与新增能力裁剪后的目标管理记录。
    public let newRecordIntent: ManagedPluginRecord
    /// 旧目录清单（回滚目标）。
    public let oldManifest: PluginManifest
    /// 新目录清单（提交后向前收敛目标）。
    public let newManifest: PluginManifest
    /// 当前阶段（随切换点推进整体重写）。
    public let phase: PluginUpdateJournalPhase
    /// 阶段更新时间（注入时钟毫秒）。
    public let updatedAtMilliseconds: Int64

    /// 序列化键集白名单（精确集合；解码时多余或缺失键均视为损坏）。
    static let serializedKeys: Set<String> = [
        "newManifest",
        "newRecordIntent",
        "newVersion",
        "oldManifest",
        "oldRecordSnapshotBytes",
        "oldVersion",
        "phase",
        "pluginID",
        "transactionID",
        "updatedAtMilliseconds"
    ]

    /// 公开构造：只组装字段（一致性由日志写入前校验把关）。
    public init(
        transactionID: String,
        pluginID: PluginID,
        oldVersion: SemanticVersion,
        newVersion: SemanticVersion,
        oldRecordSnapshotBytes: Data,
        newRecordIntent: ManagedPluginRecord,
        oldManifest: PluginManifest,
        newManifest: PluginManifest,
        phase: PluginUpdateJournalPhase,
        updatedAtMilliseconds: Int64
    ) {
        self.transactionID = transactionID
        self.pluginID = pluginID
        self.oldVersion = oldVersion
        self.newVersion = newVersion
        self.oldRecordSnapshotBytes = oldRecordSnapshotBytes
        self.newRecordIntent = newRecordIntent
        self.oldManifest = oldManifest
        self.newManifest = newManifest
        self.phase = phase
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }

    /// 复制并推进阶段（新记录意图可同步替换；时间戳由调用方注入新值）。
    func advancing(
        to phase: PluginUpdateJournalPhase,
        newRecordIntent: ManagedPluginRecord? = nil,
        updatedAtMilliseconds: Int64
    ) -> PluginUpdateJournalEntry {
        PluginUpdateJournalEntry(
            transactionID: transactionID,
            pluginID: pluginID,
            oldVersion: oldVersion,
            newVersion: newVersion,
            oldRecordSnapshotBytes: oldRecordSnapshotBytes,
            newRecordIntent: newRecordIntent ?? self.newRecordIntent,
            oldManifest: oldManifest,
            newManifest: newManifest,
            phase: phase,
            updatedAtMilliseconds: updatedAtMilliseconds
        )
    }

    /// 解码旧记录快照字节为管理记录（回滚还原的唯一来源）。
    func decodedOldRecord() throws -> ManagedPluginRecord {
        let json = try StrictJSON.parse(oldRecordSnapshotBytes)
        return try ManagedPluginRecord.decode(json: json)
    }

    /// JSON 表示（唯一序列化来源）：快照字节以 Base64 字符串承载。
    var jsonRepresentation: JSONValue {
        .object([
            "transactionID": .string(transactionID),
            "pluginID": .string(pluginID.rawValue),
            "oldVersion": .string(oldVersion.description),
            "newVersion": .string(newVersion.description),
            "oldRecordSnapshotBytes": .string(
                oldRecordSnapshotBytes.base64EncodedString()
            ),
            "newRecordIntent": newRecordIntent.jsonRepresentation,
            "oldManifest": oldManifest.jsonRepresentation,
            "newManifest": newManifest.jsonRepresentation,
            "phase": .string(phase.rawValue),
            "updatedAtMilliseconds": .number(.int(updatedAtMilliseconds))
        ])
    }

    /// 从持久化 JSON 解码单条日志：键集精确匹配、逐字段校验，并核对
    /// 插件 ID 与新旧版本在记录/清单/日志三侧一致；任一不一致视为
    /// 损坏（内部类别），由日志层组装不回显原文的诊断。
    static func decode(json: JSONValue) throws -> PluginUpdateJournalEntry {
        guard case .object(let object) = json,
            Set(object.keys) == serializedKeys else {
            throw PluginUpdateJournalDecodeFailure.corrupt
        }
        guard case .string(let transactionID) = object["transactionID"],
            !transactionID.isEmpty,
            case .string(let pluginIDRaw) = object["pluginID"],
            let pluginID = try? PluginID(pluginIDRaw),
            case .string(let oldVersionRaw) = object["oldVersion"],
            let oldVersion = try? SemanticVersion(parsing: oldVersionRaw),
            case .string(let newVersionRaw) = object["newVersion"],
            let newVersion = try? SemanticVersion(parsing: newVersionRaw),
            case .string(let snapshotBase64) = object["oldRecordSnapshotBytes"],
            let snapshotBytes = Data(base64Encoded: snapshotBase64),
            !snapshotBytes.isEmpty,
            let newRecordIntentJSON = object["newRecordIntent"],
            let oldManifestJSON = object["oldManifest"],
            let newManifestJSON = object["newManifest"],
            case .string(let phaseRaw) = object["phase"],
            let phase = PluginUpdateJournalPhase(rawValue: phaseRaw),
            case .number(let updatedNumber) = object["updatedAtMilliseconds"],
            let updatedAtMilliseconds = updatedNumber.intValue,
            updatedAtMilliseconds >= 0 else {
            throw PluginUpdateJournalDecodeFailure.corrupt
        }
        let newRecordIntent: ManagedPluginRecord
        let oldManifest: PluginManifest
        let newManifest: PluginManifest
        let oldRecord: ManagedPluginRecord
        do {
            newRecordIntent = try ManagedPluginRecord.decode(json: newRecordIntentJSON)
            oldRecord = try ManagedPluginRecord.decode(
                json: StrictJSON.parse(snapshotBytes)
            )
            oldManifest = try PluginManifest(json: oldManifestJSON, path: .root)
            newManifest = try PluginManifest(json: newManifestJSON, path: .root)
        } catch {
            throw PluginUpdateJournalDecodeFailure.corrupt
        }
        guard newRecordIntent.pluginID == pluginID,
            newRecordIntent.activeVersion == newVersion,
            oldRecord.pluginID == pluginID,
            oldRecord.activeVersion == oldVersion,
            oldManifest.id == pluginID,
            oldManifest.version == oldVersion,
            newManifest.id == pluginID,
            newManifest.version == newVersion else {
            throw PluginUpdateJournalDecodeFailure.corrupt
        }
        return PluginUpdateJournalEntry(
            transactionID: transactionID,
            pluginID: pluginID,
            oldVersion: oldVersion,
            newVersion: newVersion,
            oldRecordSnapshotBytes: snapshotBytes,
            newRecordIntent: newRecordIntent,
            oldManifest: oldManifest,
            newManifest: newManifest,
            phase: phase,
            updatedAtMilliseconds: updatedAtMilliseconds
        )
    }
}

/// 日志条目解码失败（内部）：统一归为损坏，不携带原文。
enum PluginUpdateJournalDecodeFailure: Error {
    case corrupt
}

// MARK: - 日志后端（沿 T31 后端协议形态）

/// 更新恢复日志存储后端：读取/写入整份日志的原始字节。
/// `writeUpdateJournalData(nil)` 表示清除整份日志（无待恢复事务）。
public protocol PluginUpdateJournalBackend: Sendable {
    /// 读取当前原始字节；从未写入或已清除时返回 nil。
    func readUpdateJournalData() throws -> Data?

    /// 写入整份原始字节；nil 表示清除（单次替换语义）。
    func writeUpdateJournalData(_ data: Data?) throws
}

/// 内存日志后端：整份字节保存在内存中（测试与无持久化场景）。
public final class InMemoryPluginUpdateJournalBackend:
    PluginUpdateJournalBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?

    /// 以可选初始字节构造（便于注入损坏日志做诊断测试）。
    public init(initialData: Data? = nil) {
        storedData = initialData
    }

    /// 当前原始字节快照（诊断观测面）。
    public func currentData() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedData
    }

    public func readUpdateJournalData() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedData
    }

    public func writeUpdateJournalData(_ data: Data?) throws {
        lock.lock()
        defer { lock.unlock() }
        storedData = data
    }
}

/// 文件日志后端：字节落盘到注入目录下的固定文件（原子写）；
/// 清除即删除该文件，目录不存在时在首次写入创建。
public final class FilePluginUpdateJournalBackend:
    PluginUpdateJournalBackend, @unchecked Sendable {
    /// 日志数据文件名（固定，避免调用方拼接任意路径）。
    public static let fileName = "plugin-update-journal.json"

    /// 调用方注入的目录（由宿主装配时给出，如 Application Support
    /// 下的 platform 目录；测试注入临时存储根目录）。
    public let directory: URL

    /// 日志文件完整 URL。
    public var fileURL: URL {
        directory.appendingPathComponent(Self.fileName)
    }

    /// 公开构造：仅接受目录，文件名固定。
    public init(directory: URL) {
        self.directory = directory
    }

    public func readUpdateJournalData() throws -> Data? {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
    }

    public func writeUpdateJournalData(_ data: Data?) throws {
        let url = fileURL
        if let data {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: [.atomic])
        } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}

// MARK: - 恢复日志账本

/// 更新恢复日志：整单事务日志的账本层（内存/文件双后端经注入缝隙
/// 工作，序列化与一致性校验由本层承担）。
/// 全部操作以内部锁串行（读-改-写整份字节）；后端写失败原样透传且
/// 已落盘字节不变——事务据此在开始切换前拒绝（落盘失败拒绝切换）。
public final class UpdateRecoveryJournal: @unchecked Sendable {
    /// 当前支持的日志序列化模式版本。
    public static let currentSchemaVersion = 1

    private let backend: any PluginUpdateJournalBackend
    private let clock: any OperationClock
    private let lock = NSLock()

    /// 以后端与时钟构造（宿主装配入口）。
    public init(backend: any PluginUpdateJournalBackend, clock: any OperationClock) {
        self.backend = backend
        self.clock = clock
    }

    /// 以文件目录与时钟构造（与 T31 的目录注入同序，由宿主装配）。
    public convenience init(directory: URL, clock: any OperationClock) {
        self.init(
            backend: FilePluginUpdateJournalBackend(directory: directory),
            clock: clock
        )
    }

    // MARK: 查询

    /// 全部日志条目（按插件 ID、事务标识确定性排序）。
    /// 无日志时为空数组；损坏时抛仅含字节数的结构化诊断。
    public func allEntries() throws -> [PluginUpdateJournalEntry] {
        lock.lock()
        defer { lock.unlock() }
        return try readEntriesLocked()
    }

    /// 按事务标识查询条目；不存在返回 nil。
    public func entry(transactionID: String) throws -> PluginUpdateJournalEntry? {
        lock.lock()
        defer { lock.unlock() }
        return try readEntriesLocked().first { $0.transactionID == transactionID }
    }

    /// 按插件 ID 查询待恢复条目（同插件至多一条在途，事务锁保证）；
    /// 不存在返回 nil。
    public func entry(for pluginID: PluginID) throws -> PluginUpdateJournalEntry? {
        lock.lock()
        defer { lock.unlock() }
        return try readEntriesLocked().first { $0.pluginID == pluginID }
    }

    // MARK: 变更

    /// 登记一条新日志（事务标识冲突即拒绝）；落盘成功才视为生效，
    /// 后端失败原样透传且原字节不变。
    public func put(_ entry: PluginUpdateJournalEntry) throws {
        try Self.validateConsistency(of: entry)
        lock.lock()
        defer { lock.unlock() }
        var entries = try readEntriesLocked()
        guard !entries.contains(where: { $0.transactionID == entry.transactionID }) else {
            throw PluginError.invalidState(
                "更新恢复日志事务标识重复登记：\(entry.transactionID)",
                details: .object(["transactionID": .string(entry.transactionID)])
            )
        }
        entries.append(entry)
        try writeEntriesLocked(entries)
    }

    /// 推进条目阶段（可同步替换新记录意图），刷新注入时钟时间戳并
    /// 返回新条目；条目不存在时拒绝。
    @discardableResult
    public func advancePhase(
        transactionID: String,
        to phase: PluginUpdateJournalPhase,
        newRecordIntent: ManagedPluginRecord? = nil
    ) throws -> PluginUpdateJournalEntry {
        lock.lock()
        defer { lock.unlock() }
        var entries = try readEntriesLocked()
        guard let index = entries.firstIndex(where: {
            $0.transactionID == transactionID
        }) else {
            throw PluginError.invalidState(
                "更新恢复日志条目不存在：\(transactionID)",
                details: .object(["transactionID": .string(transactionID)])
            )
        }
        let updated = entries[index].advancing(
            to: phase,
            newRecordIntent: newRecordIntent,
            updatedAtMilliseconds: try nowMillisecondsChecked()
        )
        try Self.validateConsistency(of: updated)
        entries[index] = updated
        try writeEntriesLocked(entries)
        return updated
    }

    /// 删除一条日志（恢复完成或回滚完成后清除）；不存在时无操作。
    /// 全部条目删除后整份日志清除（后端写入 nil）。
    public func remove(transactionID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = try readEntriesLocked()
        entries.removeAll { $0.transactionID == transactionID }
        try writeEntriesLocked(entries)
    }

    // MARK: 内部管线（调用方须持有 lock）

    private func readEntriesLocked() throws -> [PluginUpdateJournalEntry] {
        let data = try backend.readUpdateJournalData()
        guard let data else {
            return []
        }
        return try Self.decodeSnapshot(data)
    }

    private func writeEntriesLocked(_ entries: [PluginUpdateJournalEntry]) throws {
        let sorted = Self.sorted(entries)
        guard !sorted.isEmpty else {
            try backend.writeUpdateJournalData(nil)
            return
        }
        try backend.writeUpdateJournalData(Self.encodeSnapshot(sorted))
    }

    /// 读取注入时钟并校验非负（负读数视为时钟实现非法）。
    private func nowMillisecondsChecked() throws -> Int64 {
        let now = clock.nowMilliseconds
        guard now >= 0 else {
            throw PluginError.invalidState("注入时钟读数非法（负毫秒）")
        }
        return now
    }

    private static func sorted(
        _ entries: [PluginUpdateJournalEntry]
    ) -> [PluginUpdateJournalEntry] {
        entries.sorted {
            if $0.pluginID.rawValue != $1.pluginID.rawValue {
                return $0.pluginID.rawValue < $1.pluginID.rawValue
            }
            return $0.transactionID < $1.transactionID
        }
    }

    /// 条目内部一致性：插件 ID 与新旧版本三侧（条目、记录、清单）一致，
    /// 且旧快照字节可解码为旧版本记录；不一致拒绝落盘。
    private static func validateConsistency(
        of entry: PluginUpdateJournalEntry
    ) throws {
        guard !entry.transactionID.isEmpty,
            entry.newRecordIntent.pluginID == entry.pluginID,
            entry.newRecordIntent.activeVersion == entry.newVersion,
            entry.oldManifest.id == entry.pluginID,
            entry.oldManifest.version == entry.oldVersion,
            entry.newManifest.id == entry.pluginID,
            entry.newManifest.version == entry.newVersion,
            entry.updatedAtMilliseconds >= 0 else {
            throw PluginError.invalidState(
                "更新恢复日志条目不一致，拒绝落盘：\(entry.pluginID.rawValue)",
                details: .object(["pluginID": .string(entry.pluginID.rawValue)])
            )
        }
        // 快照字节必须可解码回旧记录（回滚还原的唯一来源）。
        do {
            let snapshotRecord = try entry.decodedOldRecord()
            guard snapshotRecord.pluginID == entry.pluginID,
                snapshotRecord.activeVersion == entry.oldVersion else {
                throw PluginError.invalidState(
                    "更新恢复日志旧记录快照与条目不一致，拒绝落盘：\(entry.pluginID.rawValue)",
                    details: .object(["pluginID": .string(entry.pluginID.rawValue)])
                )
            }
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.invalidState(
                "更新恢复日志旧记录快照不可解码，拒绝落盘：\(entry.pluginID.rawValue)",
                details: .object(["pluginID": .string(entry.pluginID.rawValue)])
            )
        }
    }

    /// 编码整份日志为带模式版本的单对象字节（条目确定性排序）。
    private static func encodeSnapshot(
        _ entries: [PluginUpdateJournalEntry]
    ) -> Data {
        let json: JSONValue = .object([
            "schemaVersion": .number(.int(Int64(currentSchemaVersion))),
            "entries": .array(entries.map(\.jsonRepresentation))
        ])
        return Data(StrictJSON.encode(json))
    }

    /// 解码整份日志字节；失败统一抛仅含字节数的损坏诊断（不回显内容，
    /// 不覆盖损坏原字节）。
    private static func decodeSnapshot(
        _ data: Data
    ) throws -> [PluginUpdateJournalEntry] {
        func corrupt() -> PluginError {
            PluginError.invalidState(
                "更新恢复日志已损坏（字节数 \(data.count)），拒绝覆盖",
                details: .object(["byteCount": .number(.int(Int64(data.count)))])
            )
        }
        let json: JSONValue
        do {
            json = try StrictJSON.parse(data)
        } catch {
            throw corrupt()
        }
        guard case .object(let object) = json,
            Set(object.keys) == ["entries", "schemaVersion"] else {
            throw corrupt()
        }
        guard case .number(let schemaNumber) = object["schemaVersion"],
            let schemaVersion = schemaNumber.intValue,
            schemaVersion == Int64(currentSchemaVersion),
            case .array(let elements) = object["entries"] else {
            throw corrupt()
        }
        var entries: [PluginUpdateJournalEntry] = []
        var seenTransactionIDs = Set<String>()
        for element in elements {
            let entry: PluginUpdateJournalEntry
            do {
                entry = try PluginUpdateJournalEntry.decode(json: element)
            } catch {
                throw corrupt()
            }
            guard seenTransactionIDs.insert(entry.transactionID).inserted else {
                throw corrupt()
            }
            entries.append(entry)
        }
        return sorted(entries)
    }
}
