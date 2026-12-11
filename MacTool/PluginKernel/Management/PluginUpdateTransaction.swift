//
// PluginUpdateTransaction.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 更新与数据恢复事务（T33，docs/plugin-implementation-tasks.md T33；
// docs/plugin-architecture.md 第 10 节）：
// - 固定切换顺序：备份旧管理记录与旧目录清单（内存快照 + 恢复日志）
//   → 数据迁移（注入迁移器，失败拒绝切换）→ 记录切换 → 目录切换 →
//   健康检查（注入健康检查器，失败回滚）→ 提交（标记已提交后清日志）；
//   日志阶段在每个切换点后严格推进，日志落盘失败拒绝开始切换；
// - 崩溃恢复：注入崩溃检查点在每个已命名切换点同步触发专用崩溃
//   信号并停止事务（现状停留在该点）；`recoverPendingTransactions()`
//   在新服务实例上重复执行幂等收敛——未提交阶段回滚到备份快照
//   （记录字节、目录清单、启用意图、授权快照逐项一致），已提交阶段
//   向前收敛为新版本一致状态；无待办时零副作用，恢复后清除日志；
// - 不兼容数据不只回退二进制：回滚同时还原目录清单（活动版本）与
//   管理记录（模式版本与字段值，含迁移后的配置元数据），不存在新
//   二进制配旧不合规数据的中间态残留（恢复完成口径）；
// - 新增能力重新授权：新清单声明旧版本没有的能力时，启用意图置
//   false，已授权快照裁剪为旧授权 ∩ 新声明集，待 T32 首次激活精确
//   门禁重新授予后方可启用；无新增能力时意图与授权快照原样保留；
// - 记录写入以管理存储整份 `save` 保字节精确（回滚还原含时间戳的
//   旧记录字节）；同插件更新、安装与首次激活共用插件级串行口径
//   （与 T32 同源的 PluginInstallKeyedLock），恢复与进行中事务互斥。
//   候选包完整性/信任/依赖校验由宿主在调用本事务前经 T30/T32 完成，
//   本事务只负责备份/迁移/切换/健康/提交恢复编排。
//

import Foundation
import PluginSDK

// MARK: - 崩溃注入检查点

/// 已命名崩溃检查点：每个切换点后恰一次，由测试注入触发模拟崩溃。
public enum PluginUpdateCrashCheckpoint: String, Sendable, Hashable, Equatable, CaseIterable {
    /// 备份内存快照完成后（恢复日志尚未落盘）。
    case afterBackup
    /// 恢复日志已以「已准备」阶段落盘后（尚未迁移与切换）。
    case afterJournalPrepared
    /// 数据迁移完成且新记录意图已回写日志后（尚未切换记录）。
    case afterMigration
    /// 管理记录已切换并推进日志阶段后（目录仍为旧清单）。
    case afterRecordSwitch
    /// 目录清单已切换并推进日志阶段后（健康检查未完成）。
    case afterDirectorySwitch
    /// 健康检查通过后（提交标记尚未落盘）。
    case afterHealthCheck
    /// 提交标记已落盘后（日志尚未清除）。
    case afterCommit
}

/// 更新事务专用崩溃信号：检查点触发后抛出并停止事务，现状冻结在
/// 该检查点（不回滚、不清日志），供恢复流程在新实例上收敛。
public struct PluginUpdateCrashSignal: Error, Sendable, Equatable, CustomStringConvertible {
    /// 触发崩溃的切换点。
    public let checkpoint: PluginUpdateCrashCheckpoint

    /// 公开构造。
    public init(checkpoint: PluginUpdateCrashCheckpoint) {
        self.checkpoint = checkpoint
    }

    public var description: String {
        "PluginUpdateCrashSignal(checkpoint: \(checkpoint.rawValue))"
    }
}

/// 崩溃检查点缝隙（可注入）：在已命名切换点同步被调用；测试替身在
/// 目标检查点抛出 `PluginUpdateCrashSignal` 模拟崩溃（确定性触发，
/// 绝不使用真实等待）。
public protocol PluginUpdateCrashCheckpointing: Sendable {
    /// 到达指定切换点。
    /// - Throws: 测试替身以 `PluginUpdateCrashSignal` 模拟崩溃。
    func reachedUpdateCheckpoint(_ checkpoint: PluginUpdateCrashCheckpoint) throws
}

/// 无操作崩溃检查点：生产与正常测试路径使用（从不触发崩溃）。
public struct PluginUpdateNoCrashCheckpoint: PluginUpdateCrashCheckpointing {
    /// 公开构造。
    public init() {}

    public func reachedUpdateCheckpoint(_ checkpoint: PluginUpdateCrashCheckpoint) throws {}
}

// MARK: - 数据迁移与健康检查缝隙

/// 数据迁移器（可注入）：把旧管理记录迁移为新版本可用的字段形态。
/// 迁移失败抛错即拒绝切换（中文案不回显配置内容）。
public protocol PluginDataMigrating: Sendable {
    /// 迁移管理记录到目标版本。
    /// - Returns: 迁移后的记录：插件 ID 须与原记录一致；记录模式版本
    ///   与配置元数据以返回值为准，活动版本/启用意图/授权快照由更新
    ///   事务按新清单归一化（见 `PluginUpdateTransaction.update`）。
    func migrateManagedRecord(
        _ record: ManagedPluginRecord,
        toVersion: SemanticVersion
    ) throws -> ManagedPluginRecord
}

/// 恒等迁移器：不改记录字段（活动版本由事务归一化）。
public struct IdentityPluginDataMigrator: PluginDataMigrating {
    /// 公开构造。
    public init() {}

    public func migrateManagedRecord(
        _ record: ManagedPluginRecord,
        toVersion: SemanticVersion
    ) throws -> ManagedPluginRecord {
        record
    }
}

/// 健康检查器（可注入）：在目录与记录双切换后、提交前评估新版本健康。
/// 抛错即回滚二进制与数据两侧并清除日志。
public protocol PluginUpdateHealthChecking: Sendable {
    /// 评估更新后健康。
    /// - Parameters:
    ///   - manifest: 已切换的新清单；
    ///   - record: 已切换的新记录意图。
    func checkUpdateHealth(
        pluginID: PluginID,
        manifest: PluginManifest,
        record: ManagedPluginRecord
    ) async throws
}

/// 恒健康检查器：不做任何检查（测试/无健康门禁场景）。
public struct AlwaysHealthyPluginUpdateHealthChecker: PluginUpdateHealthChecking {
    /// 公开构造。
    public init() {}

    public func checkUpdateHealth(
        pluginID: PluginID,
        manifest: PluginManifest,
        record: ManagedPluginRecord
    ) async throws {}
}

// MARK: - 结果

/// 更新事务成功结果。
public struct PluginUpdateOutcome: Sendable {
    /// 本单事务标识（已完成提交，恢复日志已清除）。
    public let transactionID: String
    /// 落盘后的新管理记录（活动版本为候选版本）。
    public let record: ManagedPluginRecord
    /// 已登记入目录的新清单。
    public let manifest: PluginManifest
    /// 本单是否检出新增能力（检出时启用意图已置 false 且授权已裁剪）。
    public let hadNewCapabilities: Bool

    /// 公开构造。
    public init(
        transactionID: String,
        record: ManagedPluginRecord,
        manifest: PluginManifest,
        hadNewCapabilities: Bool
    ) {
        self.transactionID = transactionID
        self.record = record
        self.manifest = manifest
        self.hadNewCapabilities = hadNewCapabilities
    }
}

/// 恢复处置：未提交回滚或已提交向前收敛。
public enum PluginUpdateRecoveryDisposition: String, Sendable, Hashable, Equatable, CaseIterable {
    /// 未提交（或已标记回滚）：已回滚到备份快照并清除日志。
    case rolledBack
    /// 已提交：已向前收敛为新版本一致状态并清除日志。
    case committedForward
}

/// 单条待恢复事务的恢复结果。
public struct PluginUpdateRecoveryResult: Sendable, Equatable {
    /// 被恢复的事务标识。
    public let transactionID: String
    /// 插件稳定命名空间 ID。
    public let pluginID: PluginID
    /// 恢复处置（回滚或向前收敛）。
    public let disposition: PluginUpdateRecoveryDisposition

    /// 公开构造。
    public init(
        transactionID: String,
        pluginID: PluginID,
        disposition: PluginUpdateRecoveryDisposition
    ) {
        self.transactionID = transactionID
        self.pluginID = pluginID
        self.disposition = disposition
    }
}

// MARK: - 更新事务

/// 更新与数据恢复事务：绑定描述目录、管理存储与恢复日志账本。
/// 同插件的更新、恢复与本服务的在途事务互相串行（插件级锁）；
/// 健康/迁移/崩溃三类缝隙均为注入，全部判定确定性。
public final class PluginUpdateTransaction: @unchecked Sendable {
    private let catalog: PluginCatalog
    private let managementStore: PluginManagementStore
    private let journal: UpdateRecoveryJournal
    private let clock: any OperationClock
    private let crashCheckpoint: any PluginUpdateCrashCheckpointing

    /// 与 T32 同源的按插件异步键锁：同插件串行、不同插件并行；
    /// 锁不可重入，事务内部不嵌套获取同一插件锁。
    private let updateLocks = PluginInstallKeyedLock()

    /// 记录整份保存临界区：本服务内的记录读-改-写串行（保字节）。
    private let recordWriteLock = NSLock()

    /// 公开构造：装配目录、存储、日志账本与时钟，并注入崩溃检查点。
    public init(
        catalog: PluginCatalog,
        managementStore: PluginManagementStore,
        journal: UpdateRecoveryJournal,
        clock: any OperationClock,
        crashCheckpoint: any PluginUpdateCrashCheckpointing =
            PluginUpdateNoCrashCheckpoint()
    ) {
        self.catalog = catalog
        self.managementStore = managementStore
        self.journal = journal
        self.clock = clock
        self.crashCheckpoint = crashCheckpoint
    }

    /// 便捷构造：以日志后端代替账本（账本内部组装）。
    public convenience init(
        catalog: PluginCatalog,
        managementStore: PluginManagementStore,
        journalBackend: any PluginUpdateJournalBackend,
        clock: any OperationClock,
        crashCheckpoint: any PluginUpdateCrashCheckpointing =
            PluginUpdateNoCrashCheckpoint()
    ) {
        self.init(
            catalog: catalog,
            managementStore: managementStore,
            journal: UpdateRecoveryJournal(backend: journalBackend, clock: clock),
            clock: clock,
            crashCheckpoint: crashCheckpoint
        )
    }

    /// 当前待恢复日志条目（诊断观测面，转发恢复日志账本）。
    public func pendingJournalEntries() throws -> [PluginUpdateJournalEntry] {
        try journal.allEntries()
    }

    // MARK: - 更新事务

    /// 更新已安装插件到候选版本（候选包须已由宿主经 T30/T32 校验）。
    /// - Parameters:
    ///   - candidateManifest: 候选新版本清单（插件 ID 须与既有记录一致）；
    ///   - migrator: 数据迁移器（对旧管理记录做模式/字段级迁移）；
    ///   - healthChecker: 健康检查器（双切换后、提交前评估）。
    /// - Throws: 崩溃信号（`PluginUpdateCrashSignal`，检查点注入时现状
    ///   冻结待恢复）、迁移/健康/日志结构化错误（失败整单回滚到备份
    ///   快照并清日志）、既有待恢复事务冲突（须先恢复）；拒绝时启用
    ///   意图与授权快照除明确回滚语义外不变。
    public func update(
        candidateManifest: PluginManifest,
        migrator: any PluginDataMigrating,
        healthChecker: any PluginUpdateHealthChecking
    ) async throws -> PluginUpdateOutcome {
        let pluginID = candidateManifest.id
        try await updateLocks.acquire(pluginID)
        defer { updateLocks.release(pluginID) }
        if Task.isCancelled {
            throw PluginError.cancelled("更新事务已取消：\(pluginID.rawValue)")
        }

        // 待恢复事务冲突与现状校验（详见 validatedUpdateBase）。
        let (oldRecord, oldManifest) = try validatedUpdateBase(
            pluginID: pluginID, candidateVersion: candidateManifest.version
        )
        let oldSnapshotBytes = Data(StrictJSON.encode(oldRecord.jsonRepresentation))

        // 新增能力判定（基于新旧清单声明集差集）。
        let declaredOld = Set(oldManifest.capabilities.map(\.id))
        let declaredNew = Set(candidateManifest.capabilities.map(\.id))
        let hadNewCapabilities = !declaredNew.subtracting(declaredOld).isEmpty
        // A workflow file can change without changing its manifest path. Renew
        // node-command consent after every declarative update.
        let renewWorkflowConsent: Bool
        if case .declarative = candidateManifest.execution { renewWorkflowConsent = true }
        else { renewWorkflowConsent = false }

        // 新记录意图归一化：活动版本取候选版本；配置元数据与模式
        // 版本取迁移结果；启用意图/授权按新增能力规则归一化。
        func makeIntent(
            configurationMetadata: JSONValue,
            schemaVersion: Int
        ) throws -> ManagedPluginRecord {
            try ManagedPluginRecord(
                pluginID: pluginID,
                activeVersion: candidateManifest.version,
                enabledIntent: (hadNewCapabilities || renewWorkflowConsent) ? false : oldRecord.enabledIntent,
                grantedCapabilities: hadNewCapabilities
                    ? oldRecord.grantedCapabilities.intersection(declaredNew)
                    : oldRecord.grantedCapabilities,
                configurationMetadata: configurationMetadata,
                schemaVersion: schemaVersion,
                updatedAtMilliseconds: try nowMillisecondsChecked()
            )
        }

        // 迁移前意图先行组装（元数据为旧值），仅用于已准备日志落盘；
        // 迁移成功后以迁移结果回写同一已准备条目再开始切换。
        let preliminaryIntent = try makeIntent(
            configurationMetadata: oldRecord.configurationMetadata,
            schemaVersion: oldRecord.schemaVersion
        )
        let transactionID = UUID().uuidString
        let preparedEntry = PluginUpdateJournalEntry(
            transactionID: transactionID,
            pluginID: pluginID,
            oldVersion: oldRecord.activeVersion,
            newVersion: candidateManifest.version,
            oldRecordSnapshotBytes: oldSnapshotBytes,
            newRecordIntent: preliminaryIntent,
            oldManifest: oldManifest,
            newManifest: candidateManifest,
            phase: .prepared,
            updatedAtMilliseconds: try nowMillisecondsChecked()
        )

        // 切换点：备份完成（日志尚未落盘；崩溃信号直接透传且现状未动）。
        try crashCheckpoint.reachedUpdateCheckpoint(.afterBackup)

        // 日志落盘：失败拒绝开始切换——任一步切换均不发生，原样透传。
        try journal.put(preparedEntry)

        do {
            // 切换点：已准备日志落盘后。
            try crashCheckpoint.reachedUpdateCheckpoint(.afterJournalPrepared)
            if Task.isCancelled {
                throw PluginError.cancelled("更新事务已取消：\(pluginID.rawValue)")
            }

            // 数据迁移：失败拒绝切换（由下方通用失败路径回滚并清日志；
            // 此刻双侧现状仍为旧版，回滚为幂等还原）。
            let migrated = try migrator.migrateManagedRecord(
                oldRecord, toVersion: candidateManifest.version
            )
            guard migrated.pluginID == pluginID else {
                throw PluginError.invalidState(
                    "数据迁移结果插件 ID 与原记录不一致，拒绝切换",
                    details: .object(["pluginID": .string(pluginID.rawValue)])
                )
            }
            let finalIntent = try makeIntent(
                configurationMetadata: migrated.configurationMetadata,
                schemaVersion: migrated.schemaVersion
            )
            _ = try journal.advancePhase(
                transactionID: transactionID,
                to: .prepared,
                newRecordIntent: finalIntent
            )
            try crashCheckpoint.reachedUpdateCheckpoint(.afterMigration)

            // 记录切换 → 日志推进「已切换记录」。
            try persistRecord(finalIntent)
            _ = try journal.advancePhase(
                transactionID: transactionID, to: .recordSwitched
            )
            try crashCheckpoint.reachedUpdateCheckpoint(.afterRecordSwitch)

            // 目录切换 → 日志推进「已切换目录」。
            try replaceCatalogManifest(with: candidateManifest)
            _ = try journal.advancePhase(
                transactionID: transactionID, to: .directorySwitched
            )
            try crashCheckpoint.reachedUpdateCheckpoint(.afterDirectorySwitch)

            // 健康检查：失败整单回滚（下方通用失败路径）。
            if Task.isCancelled {
                throw PluginError.cancelled("更新事务已取消：\(pluginID.rawValue)")
            }
            try await healthChecker.checkUpdateHealth(
                pluginID: pluginID,
                manifest: candidateManifest,
                record: finalIntent
            )
            try crashCheckpoint.reachedUpdateCheckpoint(.afterHealthCheck)

            // 提交点：先标记「已提交」落盘，再清日志（崩溃窗口内恢复
            // 按已提交向前收敛）；清日志失败由通用失败路径回滚处置。
            _ = try journal.advancePhase(
                transactionID: transactionID, to: .committed
            )
            try crashCheckpoint.reachedUpdateCheckpoint(.afterCommit)
            try journal.remove(transactionID: transactionID)

            return PluginUpdateOutcome(
                transactionID: transactionID,
                record: finalIntent,
                manifest: candidateManifest,
                hadNewCapabilities: hadNewCapabilities
            )
        } catch let signal as PluginUpdateCrashSignal {
            // 模拟崩溃：不回滚、不清日志，现状冻结在检查点待恢复。
            throw signal
        } catch {
            // 通用失败（迁移/健康/切换/日志等）：标记已回滚意图后双侧
            // 还原备份快照并清日志；任一补偿失败时保留日志待恢复重试
            // （回滚已标记或原阶段条目均幂等）。原错误不被吞没。
            _ = try? journal.advancePhase(
                transactionID: transactionID, to: .rolledBack
            )
            do {
                try rollbackToSnapshot(
                    oldRecordSnapshotBytes: oldSnapshotBytes,
                    oldManifest: oldManifest
                )
                try journal.remove(transactionID: transactionID)
            } catch {
                // 保留日志供 recoverPendingTransactions 重试收敛。
            }
            throw error
        }
    }

    /// 更新前置校验与现状取得：待恢复事务冲突、旧记录/旧清单存在性、
    /// 活动版本一致性与候选版本相异性；任一失败结构化拒绝且不产生副作用。
    private func validatedUpdateBase(
        pluginID: PluginID,
        candidateVersion: SemanticVersion
    ) throws -> (oldRecord: ManagedPluginRecord, oldManifest: PluginManifest) {
        // 待恢复事务存在时拒绝新更新（先恢复收敛，避免双单叠加）。
        if let pending = try journal.entry(for: pluginID) {
            throw PluginError.invalidState(
                "插件存在未恢复的更新事务，拒绝开始新更新：\(pluginID.rawValue)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "transactionID": .string(pending.transactionID)
                ])
            )
        }

        // 备份：旧记录与旧清单现状快照（内存）+ 旧记录快照字节。
        guard let oldRecord = try managementStore.record(for: pluginID) else {
            throw PluginError.invalidState(
                "插件管理记录不存在，拒绝更新：\(pluginID.rawValue)",
                details: .object(["pluginID": .string(pluginID.rawValue)])
            )
        }
        guard let oldManifest = catalog.manifest(for: pluginID) else {
            throw PluginError.invalidState(
                "插件目录清单不存在，拒绝更新：\(pluginID.rawValue)",
                details: .object(["pluginID": .string(pluginID.rawValue)])
            )
        }
        guard oldRecord.activeVersion == oldManifest.version else {
            throw PluginError.invalidState(
                "管理记录活动版本与目录清单版本不一致，拒绝更新",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "recordVersion": .string(oldRecord.activeVersion.description),
                    "catalogVersion": .string(oldManifest.version.description)
                ])
            )
        }
        guard candidateVersion != oldRecord.activeVersion else {
            throw PluginError.invalidState(
                "候选版本与当前活动版本相同，拒绝更新：\(pluginID.rawValue)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "version": .string(candidateVersion.description)
                ])
            )
        }

        return (oldRecord: oldRecord, oldManifest: oldManifest)
    }

    // MARK: - 崩溃恢复

    /// 恢复全部待处理更新事务：未提交者回滚到备份快照，已提交者向前
    /// 收敛为新版本一致状态；每条恢复完成后清除其日志。
    /// 重复执行幂等：已恢复（日志已清除）的事务再次调用为零副作用，
    /// 无待办时返回空结果。
    /// - Throws: 日志损坏诊断、恢复写失败（该条日志保留，可重试）；
    ///   与进行中更新事务以同一插件锁互斥（等待其收敛后按新现状处置）。
    @discardableResult
    public func recoverPendingTransactions() async throws
        -> [PluginUpdateRecoveryResult] {
        let snapshotEntries = try journal.allEntries()
        var results: [PluginUpdateRecoveryResult] = []
        for snapshot in snapshotEntries {
            try await updateLocks.acquire(snapshot.pluginID)
            do {
                // 锁内复读：等待期间可能已被在途事务提交并清日志。
                guard let entry = try journal.entry(
                    transactionID: snapshot.transactionID
                ) else {
                    updateLocks.release(snapshot.pluginID)
                    continue
                }
                let result = try recoverEntry(entry)
                results.append(result)
            } catch {
                updateLocks.release(snapshot.pluginID)
                throw error
            }
            updateLocks.release(snapshot.pluginID)
        }
        return results
    }

    /// 单条恢复（调用方须持有该插件锁）：按阶段向前收敛或回滚并清日志。
    private func recoverEntry(
        _ entry: PluginUpdateJournalEntry
    ) throws -> PluginUpdateRecoveryResult {
        switch entry.phase {
        case .committed:
            // 已提交：向前收敛——目录与记录双侧还原为新意图（已是新版
            // 时为幂等重放，字节与清单逐项一致）。
            try replaceCatalogManifest(with: entry.newManifest)
            try persistRecord(entry.newRecordIntent)
            try journal.remove(transactionID: entry.transactionID)
            return PluginUpdateRecoveryResult(
                transactionID: entry.transactionID,
                pluginID: entry.pluginID,
                disposition: .committedForward
            )
        case .prepared, .recordSwitched, .directorySwitched, .rolledBack:
            // 未提交（含回滚中）：双侧还原备份快照——先目录清单后管理
            // 记录模式与字段；还原完成才清日志，失败保留可重试。
            try rollbackToSnapshot(
                oldRecordSnapshotBytes: entry.oldRecordSnapshotBytes,
                oldManifest: entry.oldManifest
            )
            try journal.remove(transactionID: entry.transactionID)
            return PluginUpdateRecoveryResult(
                transactionID: entry.transactionID,
                pluginID: entry.pluginID,
                disposition: .rolledBack
            )
        }
    }

    // MARK: - 切换与回滚原语

    /// 回滚到备份快照：目录清单与管理记录双侧还原（含迁移前字段值）。
    private func rollbackToSnapshot(
        oldRecordSnapshotBytes: Data,
        oldManifest: PluginManifest
    ) throws {
        let oldRecord = try Self.decodeSnapshotRecord(oldRecordSnapshotBytes)
        try replaceCatalogManifest(with: oldManifest)
        try persistRecord(oldRecord)
    }

    /// 目录切换（幂等重放）：移除同 ID 旧清单后登记目标清单。
    private func replaceCatalogManifest(with manifest: PluginManifest) throws {
        _ = catalog.remove(pluginID: manifest.id)
        try catalog.register(manifest)
    }

    /// 记录切换（保字节）：以管理存储整份保存替换目标记录——保存不
    /// 重打时间戳，故回滚可逐字节还原含时间戳的旧记录、新记录意图
    /// 在向前收敛时亦可精确重放。读-改-写在本服务临界区内串行。
    private func persistRecord(_ target: ManagedPluginRecord) throws {
        recordWriteLock.lock()
        defer { recordWriteLock.unlock() }
        var records = try managementStore.allRecords()
        if let index = records.firstIndex(where: { $0.pluginID == target.pluginID }) {
            records[index] = target
        } else {
            records.append(target)
        }
        _ = try managementStore.save(records: records)
    }

    /// 由快照字节解码旧记录（回滚还原的唯一来源，逐字段含时间戳）。
    private static func decodeSnapshotRecord(_ bytes: Data) throws -> ManagedPluginRecord {
        try ManagedPluginRecord.decode(json: StrictJSON.parse(bytes))
    }

    /// 读取注入时钟并校验非负（负读数视为时钟实现非法）。
    private func nowMillisecondsChecked() throws -> Int64 {
        let now = clock.nowMilliseconds
        guard now >= 0 else {
            throw PluginError.invalidState("注入时钟读数非法（负毫秒）")
        }
        return now
    }
}
