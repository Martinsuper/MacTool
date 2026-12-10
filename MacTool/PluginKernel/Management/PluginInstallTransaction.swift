//
// PluginInstallTransaction.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 安装与首次激活事务（T32，docs/plugin-implementation-tasks.md T32；
// docs/plugin-architecture.md 第 10 节）：
// - 固定步骤顺序：完整性验证（复用 T30 PackageIntegrityVerifier）→
//   信任裁决（注入 PackageTrustPolicy）→ 依赖校验（候选目录 +
//   DependencyResolver）→ 暂存登记（注入 StagedPackageRegistry）→
//   目录注册与管理记录落盘；任一步失败整单回滚，暂存登记清空，
//   目录快照与管理记录（含落盘字节口径的记录值）与事务开始时一致；
// - 目录与记录成对提交：先目录注册（含升级时旧清单替换，失败恢复
//   旧清单），再管理记录 upsert（失败回滚目录：移除新清单、恢复旧
//   清单）；管理存储 T31 自身保证写失败快照不变，故记录侧无二次写
//   回滚需求；安装阶段新记录启用意图恒为 false，授权快照保留既有
//   记录值（新装为空集）、配置元数据保留既有记录值（新装为空对象）；
// - 安装锁：按插件 ID 的异步键锁——同插件事务串行，不同插件可并行；
//   首次激活与安装共用同一把插件锁，互斥于在途安装；
// - 首次激活（独立步骤）：仅当管理记录存在、目录清单存在、记录活动
//   版本与目录版本一致、且传入授权集与清单声明能力集精确相等（全
//   覆盖且无放大）时置启用意图为 true 并保存授权快照；错误只携带
//   插件 ID 与计数，绝不回显配置内容。
//

import Foundation
import PluginSDK

// MARK: - 安装结果

/// 安装事务成功结果：落盘记录、安装清单、验证报告、依赖计划与信任裁决。
public struct PluginInstallOutcome: Sendable {
    /// 落盘后的管理记录（活动版本为候选版本、启用意图为 false）。
    public let record: ManagedPluginRecord
    /// 本次安装的候选清单（已登记入目录）。
    public let manifest: PluginManifest
    /// T30 完整性验证通过报告。
    public let verificationReport: PackageVerificationReport
    /// 依赖校验计划（「已启用集合 + 候选」的解析结果）。
    public let dependencyPlan: DependencyResolutionPlan
    /// 本次信任裁决结论（成功时为可信或已确认的需确认）。
    public let trustVerdict: PackageTrustVerdict

    /// 公开构造。
    public init(
        record: ManagedPluginRecord,
        manifest: PluginManifest,
        verificationReport: PackageVerificationReport,
        dependencyPlan: DependencyResolutionPlan,
        trustVerdict: PackageTrustVerdict
    ) {
        self.record = record
        self.manifest = manifest
        self.verificationReport = verificationReport
        self.dependencyPlan = dependencyPlan
        self.trustVerdict = trustVerdict
    }
}

// MARK: - 安装事务

/// 安装与首次激活事务：绑定描述目录、管理存储、信任策略、签名验证器
/// 与暂存登记缝隙。并发安装同一插件的不同版本由插件锁串行收敛为
/// 单一活动版本；全部判定确定性（无真实等待，等待仅为锁队列与注入
/// 策略的异步评估）。
public final class PluginInstallTransaction: @unchecked Sendable {
    private let catalog: PluginCatalog
    private let managementStore: PluginManagementStore
    private let trustPolicy: any PackageTrustPolicy
    private let signatureVerifier: any PackageSignatureVerifier
    private let stagingRegistry: any StagedPackageRegistry
    private let installLocks = PluginInstallKeyedLock()

    /// 公开构造：装配目录、存储与各注入缝隙。暂存登记缺省内存实现。
    public init(
        catalog: PluginCatalog,
        managementStore: PluginManagementStore,
        trustPolicy: any PackageTrustPolicy,
        signatureVerifier: any PackageSignatureVerifier,
        stagingRegistry: any StagedPackageRegistry = InMemoryStagedPackageRegistry()
    ) {
        self.catalog = catalog
        self.managementStore = managementStore
        self.trustPolicy = trustPolicy
        self.signatureVerifier = signatureVerifier
        self.stagingRegistry = stagingRegistry
    }

    /// 当前在途暂存登记（诊断观测面，转发注入登记缝隙）。
    public var stagedPackages: [StagedPackageRecord] {
        stagingRegistry.stagedPackages()
    }

    // MARK: - 安装事务

    /// 安装候选包并切换活动版本（启用意图在安装阶段恒为 false，
    /// 首次激活为独立步骤，见 `activateFirstTime`）。
    /// - Parameters:
    ///   - candidateManifest: 候选插件清单；
    ///   - integrityManifest: T30 完整性清单（身份须与候选清单一致）；
    ///   - fileSystem: 包文件系统后端（枚举与读取包文件）；
    ///   - mode: 验证模式（开发/发布）；
    ///   - hostArchitecture: 注入宿主架构标识（精确字符串比对）；
    ///   - trustConfirmation: 宿主信任确认值；仅信任裁决为「需确认」
    ///     时被要求与候选（插件 ID, 版本）精确匹配。
    /// - Throws: 透传各步结构化错误（完整性 `PluginError`、信任拒绝
    ///   `permissionDenied`、依赖不可用/循环、目录冲突、管理后端原错）；
    ///   任一步失败后目录、记录与暂存登记与事务开始时完全一致。
    public func install(
        candidateManifest: PluginManifest,
        integrityManifest: PackageIntegrityManifest,
        fileSystem: any PackageFileSystemBackend,
        mode: PackageVerificationMode,
        hostArchitecture: String,
        trustConfirmation: PackageTrustConfirmation? = nil
    ) async throws -> PluginInstallOutcome {
        let pluginID = candidateManifest.id
        try await installLocks.acquire(pluginID)
        defer { installLocks.release(pluginID) }
        if Task.isCancelled {
            throw PluginError.cancelled("安装事务已取消：\(pluginID.rawValue)")
        }

        // 步骤 1：完整性验证（复用 T30 验证器，含身份一致性）。
        let verifier = PackageIntegrityVerifier(
            fileSystem: fileSystem,
            signatureVerifier: signatureVerifier,
            hostArchitecture: hostArchitecture
        )
        let report = try verifier.verify(
            integrityManifest: integrityManifest,
            pluginManifest: candidateManifest,
            mode: mode
        )

        // 步骤 2：信任裁决（拒绝不触达暂存；需确认须精确确认值）。
        let identity = PluginIdentity(
            pluginID: pluginID, pluginVersion: candidateManifest.version
        )
        let verdict = await trustPolicy.evaluateTrust(
            for: identity, verificationReport: report
        )
        switch verdict {
        case .trusted:
            break
        case .confirmationRequired:
            guard let confirmation = trustConfirmation,
                confirmation.matches(identity) else {
                throw PluginError.permissionDenied(
                    "包信任需宿主确认，确认值缺失或与插件身份不匹配，拒绝安装",
                    details: .object([
                        "pluginID": .string(pluginID.rawValue),
                        "pluginVersion": .string(candidateManifest.version.description),
                        "reason": .string("trustConfirmationMismatch")
                    ])
                )
            }
        case .rejected:
            throw PluginError.permissionDenied(
                "包信任策略拒绝安装：\(pluginID.rawValue)"
                    + "@\(candidateManifest.version.description)",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "pluginVersion": .string(candidateManifest.version.description),
                    "reason": .string("trustRejected")
                ])
            )
        }
        if Task.isCancelled {
            throw PluginError.cancelled("安装事务已取消：\(pluginID.rawValue)")
        }

        // 步骤 3：依赖校验——以「现状目录 + 候选清单」构造候选目录
        // （升级时候选替换同 ID 旧清单），以「已启用集合 + 候选」
        // 求依赖计划；无法解析拒绝且不改变任何现状。启用集合取管理
        // 记录启用意图为 true 者与候选目录实际登记之交（候选恒在目录
        // 内）；记录与目录漂移出的启用 ID 不参与解析、不阻断无关安装。
        let currentManifests = catalog.allManifests
        let candidateManifests = currentManifests.filter { $0.id != pluginID }
            + [candidateManifest]
        let candidateCatalog = try PluginCatalog(manifests: candidateManifests)
        let allRecords = try managementStore.allRecords()
        let candidateIDs = Set(candidateCatalog.pluginIDs)
        let enabledPluginIDs = Set(
            allRecords.filter(\.enabledIntent).map(\.pluginID)
        ).union([pluginID]).intersection(candidateIDs)
        let plan = try DependencyResolver(catalog: candidateCatalog)
            .plan(enabledPluginIDs: Array(enabledPluginIDs))
        let previousManifest = currentManifests.first { $0.id == pluginID }
        let previousRecord = allRecords.first { $0.pluginID == pluginID }

        // 待落盘记录先行构造（纯计算）：启用意图恒 false，授权快照与
        // 配置元数据保留既有记录值，新装分别为空集与空对象；时间戳
        // 由管理存储 upsert 统一刷新，本处只满足构造下界。
        let newRecord = try ManagedPluginRecord(
            pluginID: pluginID,
            activeVersion: candidateManifest.version,
            enabledIntent: false,
            grantedCapabilities: previousRecord?.grantedCapabilities ?? [],
            configurationMetadata: previousRecord?.configurationMetadata ?? .object([:]),
            updatedAtMilliseconds: previousRecord?.updatedAtMilliseconds ?? 0
        )

        // 步骤 4：暂存登记（离场必注销：成功、失败、回滚均无残留）。
        let stagingRecord = StagedPackageRecord(
            stagingID: UUID().uuidString,
            pluginID: pluginID,
            pluginVersion: candidateManifest.version
        )
        try stagingRegistry.registerStagedPackage(stagingRecord)
        defer { stagingRegistry.removeStagedPackage(stagingID: stagingRecord.stagingID) }

        // 步骤 5a：目录注册（升级替换失败恢复旧清单且旧活动版本不变；
        // 新装注册由目录自身原子性保证无部分残留）。
        if let previousManifest {
            _ = catalog.remove(pluginID: pluginID)
            do {
                try catalog.register(candidateManifest)
            } catch {
                _ = try? catalog.register(previousManifest)
                throw error
            }
        } else {
            try catalog.register(candidateManifest)
        }

        // 步骤 5b：管理记录落盘（失败回滚目录；管理存储自身保证写
        // 失败时记录快照不变，目录侧以移除新清单、恢复旧清单回滚）。
        let storedRecord: ManagedPluginRecord
        do {
            storedRecord = try managementStore.upsert(newRecord)
        } catch {
            _ = catalog.remove(pluginID: pluginID)
            if let previousManifest {
                _ = try? catalog.register(previousManifest)
            }
            throw error
        }

        return PluginInstallOutcome(
            record: storedRecord,
            manifest: candidateManifest,
            verificationReport: report,
            dependencyPlan: plan,
            trustVerdict: verdict
        )
    }

    // MARK: - 首次激活

    /// 首次激活（独立步骤）：仅当管理记录存在、目录中存在清单、记录
    /// 活动版本与目录清单版本一致、且传入授权集覆盖清单声明的全部
    /// 能力时才置启用意图为 true 并保存授权快照；缺失任一声明能力或
    /// 含超出声明集的额外能力均拒绝（防放大），拒绝时意图不变。
    /// - Parameters:
    ///   - pluginID: 待激活插件；
    ///   - grantedCapabilities: 宿主授予的能力集，须与声明集精确相等。
    /// - Throws: 记录/清单缺失或版本漂移为 `invalidState`，授权集与
    ///   声明不精确匹配为 `permissionDenied`；错误只携带插件 ID、计数
    ///   与原因，绝不回显配置内容。
    @discardableResult
    public func activateFirstTime(
        pluginID: PluginID,
        grantedCapabilities: Set<CapabilityID>
    ) async throws -> ManagedPluginRecord {
        try await installLocks.acquire(pluginID)
        defer { installLocks.release(pluginID) }
        if Task.isCancelled {
            throw PluginError.cancelled("首次激活已取消：\(pluginID.rawValue)")
        }

        guard let record = try managementStore.record(for: pluginID) else {
            throw PluginError.invalidState(
                "插件管理记录不存在，拒绝首次激活：\(pluginID.rawValue)",
                details: .object(["pluginID": .string(pluginID.rawValue)])
            )
        }
        guard let manifest = catalog.manifest(for: pluginID) else {
            throw PluginError.invalidState(
                "插件目录清单不存在，拒绝首次激活：\(pluginID.rawValue)",
                details: .object(["pluginID": .string(pluginID.rawValue)])
            )
        }
        guard record.activeVersion == manifest.version else {
            throw PluginError.invalidState(
                "管理记录活动版本与目录清单版本不一致，拒绝首次激活",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "recordVersion": .string(record.activeVersion.description),
                    "catalogVersion": .string(manifest.version.description)
                ])
            )
        }

        let declared = Set(manifest.capabilities.map(\.id))
        let missing = declared.subtracting(grantedCapabilities)
        let extra = grantedCapabilities.subtracting(declared)
        guard missing.isEmpty, extra.isEmpty else {
            throw PluginError.permissionDenied(
                "首次激活授权集与清单声明不精确匹配，拒绝激活",
                details: .object([
                    "pluginID": .string(pluginID.rawValue),
                    "reason": .string(
                        missing.isEmpty ? "extraCapabilities" : "missingCapabilities"
                    ),
                    "declaredCapabilityCount": .number(.int(Int64(declared.count))),
                    "grantedCapabilityCount": .number(.int(Int64(grantedCapabilities.count))),
                    "missingCapabilityCount": .number(.int(Int64(missing.count))),
                    "extraCapabilityCount": .number(.int(Int64(extra.count)))
                ])
            )
        }

        let updated = try ManagedPluginRecord(
            pluginID: pluginID,
            activeVersion: record.activeVersion,
            enabledIntent: true,
            grantedCapabilities: grantedCapabilities,
            configurationMetadata: record.configurationMetadata,
            updatedAtMilliseconds: record.updatedAtMilliseconds
        )
        return try managementStore.upsert(updated)
    }
}

// MARK: - 按插件异步安装锁

/// 按插件 ID 的异步键锁：同插件串行（FIFO 交接），不同插件并行。
/// 等待以任务取消确定性唤醒（抛 `CancellationError`）；锁不可重入
/// （同插件同任务嵌套获取将自等待，事务内部不嵌套获取）。
final class PluginInstallKeyedLock: @unchecked Sendable {
    private let lock = NSLock()
    /// 当前持有锁的插件（交接期间保持持有，新等待者入队）。
    private var heldPluginIDs: Set<PluginID> = []
    /// 各插件 FIFO 等待队列（等待者标识）。
    private var queues: [PluginID: [UUID]] = [:]
    /// 等待者续延（被取消或获释时恰恢复一次，取出即注销）。
    private var continuations: [UUID: CheckedContinuation<Void, Error>] = [:]

    /// 公开构造（模块内使用）。
    init() {}

    /// 获取指定插件锁；任务取消时确定性抛 `CancellationError`。
    func acquire(_ pluginID: PluginID) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                defer { lock.unlock() }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let queueIsEmpty = queues[pluginID]?.isEmpty ?? true
                if !heldPluginIDs.contains(pluginID), queueIsEmpty {
                    heldPluginIDs.insert(pluginID)
                    continuation.resume(returning: ())
                    return
                }
                queues[pluginID, default: []].append(waiterID)
                continuations[waiterID] = continuation
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(waiterID, for: pluginID)
        }
    }

    /// 释放指定插件锁：队列非空时将持有权直接交给队首（FIFO，
    /// 持有集合保持不变），否则清除持有。
    func release(_ pluginID: PluginID) {
        lock.lock()
        var nextContinuation: CheckedContinuation<Void, Error>?
        if var queue = queues[pluginID], !queue.isEmpty {
            let nextID = queue.removeFirst()
            queues[pluginID] = queue.isEmpty ? nil : queue
            nextContinuation = continuations.removeValue(forKey: nextID)
        } else {
            heldPluginIDs.remove(pluginID)
        }
        lock.unlock()
        nextContinuation?.resume(returning: ())
    }

    /// 取消排队等待者（幂等）：仍在队列则摘除并以取消唤醒。
    private func cancelWaiter(_ waiterID: UUID, for pluginID: PluginID) {
        lock.lock()
        var cancelled: CheckedContinuation<Void, Error>?
        if var queue = queues[pluginID],
            let index = queue.firstIndex(of: waiterID) {
            queue.remove(at: index)
            queues[pluginID] = queue.isEmpty ? nil : queue
            cancelled = continuations.removeValue(forKey: waiterID)
        }
        lock.unlock()
        cancelled?.resume(throwing: CancellationError())
    }
}
