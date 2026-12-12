//
// PluginUninstallTransaction.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 卸载与数据保留事务（T34，docs/plugin-implementation-tasks.md T34；
// docs/plugin-architecture.md 第 8、10 节「卸载先处理依赖，再删除包与
// 贡献，数据按用户选择保留或清除」）：
// - 依赖门禁（卸载前）：目标须同时存在于目录与管理记录中；已启用
//   （启用意图 true）的其他插件若以非可选 requires 必需依赖目标
//   provides 所满足的契约（契约相同且版本落入范围，与 T14
//   DependencyResolver 的兼容口径一致），卸载拒绝且现状零变更。
//   仅被已停用插件依赖时允许卸载（停用插件不运行，其悬空依赖在
//   再次启用前由宿主处理）；可选依赖不阻塞；
// - 数据处置为必填枚举（无默认静默清除）：retainData 先把卸载前的
//   管理记录写入独立保留存储（RetainedPluginDataStore），供重新
//   安装后经恢复入口还原（恢复再次通过 T31 记录校验、损坏条目以
//   结构化诊断拒绝）；purgeData 调用注入的凭据清除与设置清除缝隙，
//   并移除该插件的既有保留条目；
// - 执行顺序：依赖门禁 → 停用意图落盘 → 目录移除（清单与全部贡献
//   绑定一并解除）→ 数据处置（保留模式写保留条目 / 清除模式调用
//   清除缝隙并移除保留条目）→ 管理记录移除 → 包文件删除（注入删除
//   后端）。任一步失败整单回滚：目录重新注册原清单、管理记录经
//   整份保存恢复事务前值（含启用意图与时间戳）、保留条目恢复事务
//   前快照；包删除失败时保留条目不产生（刚写入的条目被回滚移除）；
// - 外部清除缝隙无事务回滚能力：purgeData 的缝隙调用发生在数据
//   处置步，其失败只回滚内核状态（目录/记录/保留条目）；缝隙实现
//   须幂等，允许在重试卸载时再次调用；
// - 并发：复用 T32 的 PluginInstallKeyedLock 类实现同插件级串行
//   （卸载与恢复共用同一把键锁，与安装/激活同口径）。锁实例由本
//   事务持有；与 PluginInstallTransaction 共用同一锁实例需其接受
//   注入（本波次不修改该文件，留待宿主组装层接线），同一卸载事务
//   实例内的卸载/恢复严格串行，杜绝记录与目录不一致的中间态被
//   并发恢复观察到。
//

import Foundation
import PluginSDK

// MARK: - 数据处置选项

/// 卸载数据处置（必填，无默认）：用户必须显式选择保留或清除，
/// 卸载入口不提供默认处置，杜绝静默清除用户数据。
public enum PluginUninstallDataDisposition: String, Sendable, Equatable,
    CaseIterable, CustomStringConvertible {
    /// 保留数据：卸载前管理记录写入独立保留存储，供重新安装后恢复。
    case retainData
    /// 清除数据：调用凭据/设置清除缝隙并移除保留条目。
    case purgeData

    public var description: String { rawValue }
}

// MARK: - 清除缝隙与包删除后端

/// 凭据清除缝隙（可注入）：清除归属指定插件的全部凭据。
/// 实现须幂等（重复调用安全），失败抛错触发整单回滚。
public protocol PluginCredentialPurgeSeam: Sendable {
    /// 清除指定插件的凭据。
    func purgeCredentials(for pluginID: PluginID) async throws
}

/// 设置清除缝隙（可注入）：清除归属指定插件的设置数据。
/// 实现须幂等（重复调用安全），失败抛错触发整单回滚。
public protocol PluginSettingsPurgeSeam: Sendable {
    /// 清除指定插件的设置。
    func purgeSettings(for pluginID: PluginID) async throws
}

/// 包文件删除后端（可注入）：删除指定插件版本的包文件。
/// 实现须幂等（文件已不存在时成功），失败抛错触发整单回滚。
public protocol PluginPackageDeleting: Sendable {
    /// 删除指定插件活动版本的包文件目录。
    func deletePackageFiles(pluginID: PluginID, version: SemanticVersion) throws
}

/// 文件包删除实现：删除 `<packagesDirectory>/<PluginID>/<版本>/`
/// 目录（与 docs/plugin-architecture.md 第 8 节 packages 布局一致）；
/// 目录不存在时视为已删除（幂等成功）。PluginID 与版本描述均不含
/// 路径分隔符（命名空间与语义版本格式保证），不会逃逸注入根目录。
public final class FilePluginPackageDeleting: PluginPackageDeleting, @unchecked Sendable {
    /// 调用方注入的包根目录（如 platform 同级 packages 目录；
    /// 测试注入临时存储内的子目录）。
    public let packagesDirectory: URL

    /// 公开构造：仅接受包根目录。
    public init(packagesDirectory: URL) {
        self.packagesDirectory = packagesDirectory
    }

    public func deletePackageFiles(pluginID: PluginID, version: SemanticVersion) throws {
        let fm = FileManager.default
        let url = packagesDirectory
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
            .appendingPathComponent(version.description)
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        // 稳定软链 `current` 归卸载一并移除（卸载语义是删除整个插件，
        // 管理记录同步消失，不存在“切到其他版本继续对外”的情形）。
        let current = packagesDirectory
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
            .appendingPathComponent(PluginPlatformPackageLayout.currentVersionAlias)
        if (try? fm.destinationOfSymbolicLink(atPath: current.path)) != nil {
            try? fm.removeItem(at: current)
        }
    }
}

// MARK: - 卸载结果

/// 卸载事务成功结果：被卸载清单、卸载前管理记录、数据处置与
/// 本次写入的保留条目（仅 retainData 时非 nil）。
public struct PluginUninstallOutcome: Sendable {
    /// 被卸载插件 ID。
    public let pluginID: PluginID
    /// 卸载前的目录清单。
    public let manifest: PluginManifest
    /// 卸载前的管理记录（保留条目的来源值，逐项一致）。
    public let record: ManagedPluginRecord
    /// 本次数据处置。
    public let dataDisposition: PluginUninstallDataDisposition
    /// 本次写入的保留条目（purgeData 时为 nil）。
    public let retainedEntry: RetainedPluginDataEntry?

    /// 公开构造。
    public init(
        pluginID: PluginID,
        manifest: PluginManifest,
        record: ManagedPluginRecord,
        dataDisposition: PluginUninstallDataDisposition,
        retainedEntry: RetainedPluginDataEntry?
    ) {
        self.pluginID = pluginID
        self.manifest = manifest
        self.record = record
        self.dataDisposition = dataDisposition
        self.retainedEntry = retainedEntry
    }
}

// MARK: - 卸载事务

/// 卸载与数据保留事务：绑定描述目录、管理存储、保留存储与各注入
/// 缝隙（凭据清除、设置清除、包删除）。全部失败路径均回滚目录、
/// 记录与保留条目至事务前快照；错误只携带插件 ID、契约 ID 与
/// 计数，绝不回显配置内容。
public final class PluginUninstallTransaction: @unchecked Sendable {
    private let catalog: PluginCatalog
    private let managementStore: PluginManagementStore
    private let retainedStore: RetainedPluginDataStore
    private let credentialPurge: any PluginCredentialPurgeSeam
    private let settingsPurge: any PluginSettingsPurgeSeam
    private let packageDeleter: any PluginPackageDeleting
    /// 同插件级键锁（复用 T32 PluginInstallKeyedLock 类；见文件头
    /// 并发说明）。卸载与恢复在同一实例内严格串行。
    private let keyedLock: PluginInstallKeyedLock

    /// 公开构造：装配目录、存储与各注入缝隙（清除缝隙与删除后端
    /// 均为必填注入，不提供静默无操作默认实现）。
    public init(
        catalog: PluginCatalog,
        managementStore: PluginManagementStore,
        retainedStore: RetainedPluginDataStore,
        credentialPurge: any PluginCredentialPurgeSeam,
        settingsPurge: any PluginSettingsPurgeSeam,
        packageDeleter: any PluginPackageDeleting
    ) {
        self.catalog = catalog
        self.managementStore = managementStore
        self.retainedStore = retainedStore
        self.credentialPurge = credentialPurge
        self.settingsPurge = settingsPurge
        self.packageDeleter = packageDeleter
        self.keyedLock = PluginInstallKeyedLock()
    }

    /// 内部构造：注入既有键锁（模块内组装层预留，用于与安装事务
    /// 共用同一锁实例实现跨事务串行；公开装配走上行构造）。
    init(
        catalog: PluginCatalog,
        managementStore: PluginManagementStore,
        retainedStore: RetainedPluginDataStore,
        credentialPurge: any PluginCredentialPurgeSeam,
        settingsPurge: any PluginSettingsPurgeSeam,
        packageDeleter: any PluginPackageDeleting,
        keyedLock: PluginInstallKeyedLock
    ) {
        self.catalog = catalog
        self.managementStore = managementStore
        self.retainedStore = retainedStore
        self.credentialPurge = credentialPurge
        self.settingsPurge = settingsPurge
        self.packageDeleter = packageDeleter
        self.keyedLock = keyedLock
    }

    // MARK: - 保留条目查询

    /// 按插件 ID 查询保留条目（重新安装后恢复的入口数据）；
    /// 不存在返回 nil；保留数据损坏时抛结构化诊断错误。
    public func retainedEntry(for pluginID: PluginID) throws -> RetainedPluginDataEntry? {
        try retainedStore.entry(for: pluginID)
    }

    // MARK: - 卸载事务

    /// 卸载指定插件：依赖门禁 → 停用意图落盘 → 目录移除 → 数据
    /// 处置 → 管理记录移除 → 包文件删除；任一步失败整单回滚
    /// （目录、记录、保留条目恢复事务前状态，包删除失败时保留
    /// 条目不产生）。
    /// - Parameters:
    ///   - pluginID: 待卸载插件；
    ///   - dataDisposition: 数据处置（必填，无默认静默清除）。
    /// - Throws: 目标不在目录/无管理记录为 `invalidState`；已启用
    ///   依赖者阻塞为 `dependencyUnavailable`（details 含阻塞依赖
    ///   插件数与契约 ID）；其余步骤错误原样透传各缝隙/后端错误。
    /// - Returns: 卸载结果（retainedEntry 仅 retainData 时非 nil）。
    public func uninstall(
        pluginID: PluginID,
        dataDisposition: PluginUninstallDataDisposition
    ) async throws -> PluginUninstallOutcome {
        try await keyedLock.acquire(pluginID)
        defer { keyedLock.release(pluginID) }
        if Task.isCancelled {
            throw PluginError.cancelled("卸载事务已取消：\(pluginID.rawValue)")
        }

        // 门禁前置快照（只读，零变更）：目标须同时在目录与管理
        // 记录中；保留存储损坏在此中止，现状保持不变。
        guard let manifest = catalog.manifest(for: pluginID) else {
            throw PluginError.invalidState(
                "插件不在目录中，拒绝卸载：\(pluginID.rawValue)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "reason": .string("catalogMissing")
                ])
            )
        }
        guard let record = try managementStore.record(for: pluginID) else {
            throw PluginError.invalidState(
                "插件无管理记录，拒绝卸载：\(pluginID.rawValue)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "reason": .string("recordMissing")
                ])
            )
        }
        let allRecordsBefore = try managementStore.allRecords()
        let retainedBefore = try retainedStore.allEntries()

        // 步骤 0：依赖门禁。口径：仅已启用（启用意图 true）的其他
        // 插件以非可选 requires 必需依赖目标 provides 的契约时阻塞；
        // 已停用插件的必需依赖不阻塞（其不运行，启用前由宿主重新
        // 校验依赖）；可选依赖不阻塞；版本须落入需求范围。
        var blockingDependentIDs = Set<PluginID>()
        var blockingContractIDs = Set<String>()
        for candidate in allRecordsBefore
        where candidate.pluginID != pluginID && candidate.enabledIntent {
            guard let dependentManifest = catalog.manifest(for: candidate.pluginID)
            else { continue }
            for requirement in dependentManifest.requires where !requirement.optional {
                let satisfiedByTarget = manifest.provides.contains {
                    $0.contract == requirement.contract
                        && requirement.versionRange.contains($0.contractVersion)
                }
                if satisfiedByTarget {
                    blockingDependentIDs.insert(candidate.pluginID)
                    blockingContractIDs.insert(requirement.contract.rawValue)
                }
            }
        }
        guard blockingDependentIDs.isEmpty else {
            let sortedDependents = blockingDependentIDs
                .map(\.rawValue).sorted()
            let sortedContracts = blockingContractIDs.sorted()
            throw PluginError(
                kind: .dependencyUnavailable,
                message: "卸载被已启用插件的必需依赖阻塞：目标插件 "
                    + "\(pluginID.rawValue) 仍被 \(sortedDependents.count) "
                    + "个已启用插件必需依赖，拒绝卸载",
                retry: .afterUserAction,
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "blockingDependentCount": .number(
                        .int(Int64(sortedDependents.count))
                    ),
                    "blockingDependentIDs": .array(
                        sortedDependents.map { .string($0) }
                    ),
                    "blockingContractIDs": .array(
                        sortedContracts.map { .string($0) }
                    )
                ])
            )
        }

        var mutationStarted = false
        var catalogRemoved = false
        var retainedMutated = false
        do {
            // 步骤 1：停用意图落盘（记录随后被移除；失败时由回滚
            // 经整份保存恢复事务前记录值，含原时间戳）。
            _ = try managementStore.setEnabledIntent(false, for: pluginID)
            mutationStarted = true
            if Task.isCancelled {
                throw PluginError.cancelled(
                    "卸载事务已取消：\(pluginID.rawValue)"
                )
            }

            // 步骤 2：目录移除（清单与全部贡献绑定一并解除）。
            _ = catalog.remove(pluginID: pluginID)
            catalogRemoved = true

            // 步骤 3：数据处置。保留模式先把卸载前记录（门禁快照
            // 值）写入保留条目；清除模式调用凭据与设置清除缝隙并
            // 移除既有保留条目。任一缝隙失败触发整单回滚。
            var retainedEntry: RetainedPluginDataEntry?
            switch dataDisposition {
            case .retainData:
                retainedEntry = try retainedStore.save(record: record)
                retainedMutated = true
            case .purgeData:
                try await credentialPurge.purgeCredentials(for: pluginID)
                try await settingsPurge.purgeSettings(for: pluginID)
                try retainedStore.removeEntry(for: pluginID)
                retainedMutated = true
            }

            // 步骤 4：管理记录移除（以此刻新鲜快照整份保存，
            // 排除目标记录、其余记录原样保留）。
            let remaining = try managementStore.allRecords()
                .filter { $0.pluginID != pluginID }
            _ = try managementStore.save(records: remaining)

            // 步骤 5：包文件删除（注入后端；失败回滚目录与记录，
            // 保留模式下刚写入的保留条目一并回滚不产生）。
            try packageDeleter.deletePackageFiles(
                pluginID: pluginID,
                version: record.activeVersion
            )

            return PluginUninstallOutcome(
                pluginID: pluginID,
                manifest: manifest,
                record: record,
                dataDisposition: dataDisposition,
                retainedEntry: retainedEntry
            )
        } catch {
            // 整单回滚（尽力逐项执行，互不短路）：目录重新注册原
            // 清单、保留条目恢复事务前快照、管理记录整份恢复事务
            // 前值。原错误原样抛出（回滚失败不改写原错误类别）。
            if catalogRemoved, catalog.manifest(for: pluginID) == nil {
                _ = try? catalog.register(manifest)
            }
            if retainedMutated {
                _ = try? retainedStore.replaceAll(entries: retainedBefore)
            }
            if mutationStarted {
                _ = try? managementStore.save(records: allRecordsBefore)
            }
            throw error
        }
    }

    // MARK: - 恢复入口

    /// 恢复保留数据：仅当目标插件尚无管理记录时生效（存在时拒绝
    /// 覆盖）；恢复前再次通过 T31 记录校验（模式版本与配置元数据
    /// 密钥形态），保留条目损坏时以结构化诊断拒绝且不产生记录。
    /// 恢复后记录与卸载前逐项一致，时间戳除外——以恢复时刻的注入
    /// 时钟读数刷新（管理存储 upsert 统一落盘）。恢复成功后保留
    /// 条目仍保留在保留存储中（后续 purge 卸载时清除、retain
    /// 卸载时以新记录覆盖），不阻断再次卸载。
    /// - Parameters:
    ///   - pluginID: 待恢复插件（通常为重新安装后的同 ID 插件，先
    ///     以目录注册完成重新安装、管理记录尚未建立时调用）。
    /// - Throws: 记录已存在/无保留条目为 `invalidState`；保留数据
    ///   损坏透传保留存储结构化诊断；校验失败透传 T31 记录错误。
    @discardableResult
    public func restoreRetainedData(
        for pluginID: PluginID
    ) async throws -> ManagedPluginRecord {
        try await keyedLock.acquire(pluginID)
        defer { keyedLock.release(pluginID) }
        if Task.isCancelled {
            throw PluginError.cancelled("保留数据恢复已取消：\(pluginID.rawValue)")
        }

        guard try managementStore.record(for: pluginID) == nil else {
            throw PluginError.invalidState(
                "插件管理记录已存在，拒绝恢复覆盖：\(pluginID.rawValue)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "reason": .string("recordExists")
                ])
            )
        }
        guard let entry = try retainedStore.entry(for: pluginID) else {
            throw PluginError.invalidState(
                "无保留数据，拒绝恢复：\(pluginID.rawValue)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "reason": .string("retainedEntryMissing")
                ])
            )
        }

        // 再次通过 T31 存储校验：以公开构造复核模式版本、时间戳与
        // 配置元数据密钥形态（保留条目被篡改时在此拒绝）。
        let original = entry.record
        let revalidated = try ManagedPluginRecord(
            pluginID: original.pluginID,
            activeVersion: original.activeVersion,
            enabledIntent: original.enabledIntent,
            grantedCapabilities: original.grantedCapabilities,
            configurationMetadata: original.configurationMetadata,
            schemaVersion: original.schemaVersion,
            updatedAtMilliseconds: original.updatedAtMilliseconds
        )
        // 落盘时管理存储以其注入时钟刷新时间戳为恢复时刻。
        return try managementStore.upsert(revalidated)
    }
}
