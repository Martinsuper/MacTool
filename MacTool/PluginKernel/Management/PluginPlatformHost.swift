//
// PluginPlatformHost.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 宿主组装核心（T39，docs/plugin-implementation-tasks.md T39）：
// - 构造注入：平台目录、描述目录、管理存储、依赖解析器、完整性
//   核验缝隙与模式、激活缝隙（原生生命周期管理器与外部协调器由
//   注入实现承担）、诊断汇与时钟缝隙；核心只依赖缝隙协议，不查
//   找任何宿主业务 Controller；
// - bootstrap() 有界且不抛：读取管理记录（损坏时按 T31 诊断降级
//   为空集并记录诊断，绝不崩溃启动）→ 对启用意图记录定位包目录
//   （布局与 T34 删除实现一致）加载清单并做 T30 完整性核验（失败
//   仅跳过该插件并记录）→ 目录注册 → 依赖计划排序（不可用依赖/
//   循环按消费方逐个跳过重试）→ 逐插件激活（单插件失败隔离，依
//   赖它的后续插件按计划口径跳过并记录）；无任何插件时空完成；
// - shutdown(deadlineMilliseconds:) 有界关闭屏障：按依赖逆序停
//   用，总等待不超期限（期限经注入时钟睡眠竞速；超时未停完者记
//   录为强行放弃并保留诊断，函数必在期限内返回）；重复关闭幂等；
//   关闭后不再激活。
// 全部公共入口不抛错；诊断与报告只携带插件 ID、阶段与错误类别
// 令牌，绝不回显文件路径、正文或凭据。

import Foundation
import PluginSDK

/// 单次停用与期限睡眠的竞速盒：首个到达者胜出恰一次，其余到达
/// 静默丢弃（超时放弃后迟到的停用完成不得再改判汇总）。
private final class PluginPlatformDeactivationRaceBox: @unchecked Sendable {
    /// 竞速结果。
    enum Outcome: Sendable {
        /// 停用成功完成。
        case completed
        /// 停用抛错（携带脱敏错误类别令牌）。
        case failed(category: String)
        /// 期限先到达。
        case timedOut
    }

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var outcome: Outcome?

    /// 登记等待 continuation；若结果已先到达则立即恢复。
    func setContinuation(_ continuation: CheckedContinuation<Outcome, Never>) {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(returning: outcome)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// 首个到达者写入结果并恢复等待者；之后到达者无副作用。
    func resolve(_ newOutcome: Outcome) {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = newOutcome
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: newOutcome)
    }
}

// MARK: - 宿主组装核心

/// 插件平台宿主组装核心：由测试直接驱动，也由生产 App 接线在应用
/// 生命周期中调用（启动组装与有界关闭屏障）。actor 隔离全部组装
/// 状态；公共入口不抛错，失败一律降级为跳过并记录诊断。
public actor PluginPlatformHost {
    private let platformDirectory: URL
    let catalog: PluginCatalog
    let managementStore: PluginManagementStore
    private let dependencyResolver: DependencyResolver
    private let packageVerifier: any PluginPackageVerifying
    private let verificationMode: PackageVerificationMode
    let activator: any PluginPlatformActivator
    let diagnostics: any PluginPlatformDiagnosticsSink
    private let clock: any PluginPlatformClock
    private let builtInManifests: [PluginID: PluginManifest]
    private let recoverUpdates: @Sendable () async throws -> Void

    /// 已关闭标记：关闭开始后 bootstrap 不再激活任何插件。
    var isShutdown = false
    let lifecycleLocks = PluginInstallKeyedLock()
    var maintenancePlugins: Set<PluginID> = []
    /// 已缓存的启动报告（bootstrap 幂等返回同一报告）。
    private var cachedBootstrapReport: PluginPlatformBootstrapReport?
    /// 在途启动任务（并发 bootstrap 单飞合并）。
    private var bootstrapInFlightTask: Task<PluginPlatformBootstrapReport, Never>?
    /// 已缓存的关闭报告（重复 shutdown 幂等返回）。
    private var cachedShutdownReport: PluginPlatformShutdownReport?
    /// 在途关闭任务（并发 shutdown 单飞合并）。
    private var shutdownInFlightTask: Task<PluginPlatformShutdownReport, Never>?
    /// 启用意图插件集合（关闭后装配拒绝报告的跳过来源）。
    private var enabledIntentPluginIDs: [PluginID] = []
    /// 已激活插件（激活次序）。
    var activatedPluginIDsInOrder: [PluginID] = []
    /// 依赖计划逆序停止次序（shutdown 的停用次序来源）。
    var plannedShutdownOrder: [PluginID] = []

    /// 构造注入全部组装依赖（核心只依赖缝隙协议）。
    public init(
        platformDirectory: URL,
        catalog: PluginCatalog,
        managementStore: PluginManagementStore,
        dependencyResolver: DependencyResolver,
        packageVerifier: any PluginPackageVerifying,
        verificationMode: PackageVerificationMode,
        activator: any PluginPlatformActivator,
        diagnostics: any PluginPlatformDiagnosticsSink,
        clock: any PluginPlatformClock,
        builtInManifests: [PluginManifest] = [],
        recoverUpdates: @escaping @Sendable () async throws -> Void = {}
    ) {
        self.platformDirectory = platformDirectory
        self.catalog = catalog
        self.managementStore = managementStore
        self.dependencyResolver = dependencyResolver
        self.packageVerifier = packageVerifier
        self.verificationMode = verificationMode
        self.activator = activator
        self.diagnostics = diagnostics
        self.clock = clock
        self.builtInManifests = Dictionary(uniqueKeysWithValues: builtInManifests.map { ($0.id, $0) })
        self.recoverUpdates = recoverUpdates
    }

    func dependencyResolverPlan(enabledPluginIDs: [PluginID]) throws -> DependencyResolutionPlan {
        try dependencyResolver.plan(enabledPluginIDs: enabledPluginIDs)
    }

    // MARK: - 启动组装

    /// 有界启动组装（不抛）：管理数据损坏降级为空集；单插件包/
    /// 核验/注册/规划/激活失败仅跳过该插件并记录诊断，其余继续；
    /// 无任何插件时空完成。重复调用幂等返回同一报告；关闭后调用
    /// 返回宿主已关闭报告且不再激活。
    public func bootstrap() async -> PluginPlatformBootstrapReport {
        if let inFlight = bootstrapInFlightTask {
            return await inFlight.value
        }
        if isShutdown {
            return syntheticShutdownBootstrapReport()
        }
        if let cached = cachedBootstrapReport {
            return cached
        }
        let task = Task { await self.performBootstrap() }
        bootstrapInFlightTask = task
        let report = await task.value
        bootstrapInFlightTask = nil
        if cachedBootstrapReport == nil {
            cachedBootstrapReport = report
        }
        return cachedBootstrapReport ?? report
    }

    /// 执行一次启动组装（仅经 bootstrap() 单飞入口调用）。
    private func performBootstrap() async -> PluginPlatformBootstrapReport {
        diagnostics.record(PluginPlatformDiagnosticEvent(
            stage: .bootstrapStarted,
            message: "宿主启动组装开始"
        ))

        // ① 管理记录：损坏/读失败降级为空集并记录诊断，绝不抛错。
        let records: [ManagedPluginRecord]
        do {
            _ = try managementStore.load()
            try await recoverUpdates()
            records = try managementStore.allRecords()
        } catch {
            let category = managementCorruptionCategory(of: error)
            diagnostics.record(PluginPlatformDiagnosticEvent(
                stage: .managementDataCorrupted,
                category: category,
                message: "插件管理数据不可用（类别 \(category)），已降级为空集启动"
            ))
            return PluginPlatformBootstrapReport(
                activatedPluginIDs: [],
                skippedPlugins: [],
                managementDataCorrupted: true,
                corruptionCategory: category,
                isHostShutdown: false
            )
        }

        var skipped: [PluginPlatformSkippedPlugin] = []
        enabledIntentPluginIDs = records
            .filter(\.enabledIntent)
            .map(\.pluginID)

        // ② 停用意图：不定位包、不核验、不激活（用户意图，非故障）。
        for record in records where !record.enabledIntent {
            // Disabled plugins still contribute static descriptions and settings.
            if let manifest = loadVerifiedManifest(for: record, skipped: &skipped) {
                try? catalog.register(manifest)
            }
            skipped.append(PluginPlatformSkippedPlugin(
                pluginID: record.pluginID, category: .disabledByUserIntent
            ))
        }

        // ③ 逐启用意图记录：定位包 → 加载清单 → 身份核对 → 加载
        //    完整性清单 → T30 核验 → 目录注册。任一失败仅跳过该
        //    插件并记录，其余继续。
        var registeredPluginIDs: [PluginID] = []
        for record in records where record.enabledIntent {
            if isShutdown {
                skipped.append(PluginPlatformSkippedPlugin(
                    pluginID: record.pluginID, category: .hostAlreadyShutdown
                ))
                continue
            }
            guard let manifest = loadVerifiedManifest(
                for: record, skipped: &skipped
            ) else {
                continue
            }
            do {
                if let existing = catalog.manifest(for: manifest.id) {
                    guard existing == manifest else { throw PluginError.invalidState("目录清单与已恢复版本不一致") }
                } else { try catalog.register(manifest) }
                registeredPluginIDs.append(record.pluginID)
            } catch {
                let category = Self.errorCategory(of: error)
                skipped.append(PluginPlatformSkippedPlugin(
                    pluginID: record.pluginID,
                    category: .catalogRegistrationFailed
                ))
                diagnostics.record(PluginPlatformDiagnosticEvent(
                    stage: .catalogRegistrationFailed,
                    pluginID: record.pluginID,
                    category: category,
                    executionKind: Self.executionKind(of: manifest.execution),
                    message: "插件 \(record.pluginID.rawValue) 目录注册失败"
                        + "（类别 \(category)），已跳过"
                ))
            }
        }

        // ④ 依赖计划：不可用依赖按消费方逐个跳过重试；循环移除
        //    环成员重试；其余规划错误跳过剩余并记录。
        let plan = resolvePlan(
            registeredPluginIDs: registeredPluginIDs, skipped: &skipped
        )
        plannedShutdownOrder = plan?.shutdownOrder ?? []

        // ⑤ 逐插件激活（计划启动次序）：必需提供者未激活的消费方
        //    跳过并记录；单插件激活失败隔离，其余继续。
        var activated: [PluginID] = []
        let requiredProviders = requiredProvidersByConsumer(from: plan)
        for pluginID in plan?.startupOrder ?? [] {
            if isShutdown {
                skipped.append(PluginPlatformSkippedPlugin(
                    pluginID: pluginID, category: .hostAlreadyShutdown
                ))
                continue
            }
            let manifest = catalog.manifest(for: pluginID)
            let providers = requiredProviders[pluginID] ?? []
            let hasUnavailableProvider = providers.contains { !activated.contains($0) }
            guard let manifest, !hasUnavailableProvider else {
                let category: PluginPlatformSkipCategory = manifest == nil
                    ? .activationFailed
                    : .dependencyActivationFailed
                skipped.append(PluginPlatformSkippedPlugin(
                    pluginID: pluginID, category: category
                ))
                diagnostics.record(PluginPlatformDiagnosticEvent(
                    stage: .pluginSkipped,
                    pluginID: pluginID,
                    category: category.rawValue,
                    executionKind: manifest.map {
                        Self.executionKind(of: $0.execution)
                    },
                    message: "插件 \(pluginID.rawValue) 已跳过"
                        + "（\(category.rawValue)）：必需依赖提供者未激活"
                ))
                continue
            }
            do {
                try await activator.activate(
                    pluginID: pluginID, manifest: manifest
                )
                activated.append(pluginID)
            } catch {
                let category = Self.errorCategory(of: error)
                skipped.append(PluginPlatformSkippedPlugin(
                    pluginID: pluginID, category: .activationFailed
                ))
                diagnostics.record(PluginPlatformDiagnosticEvent(
                    stage: .activationFailed,
                    pluginID: pluginID,
                    category: category,
                    executionKind: Self.executionKind(of: manifest.execution),
                    message: "插件 \(pluginID.rawValue) 激活失败"
                        + "（类别 \(category)），已跳过并隔离"
                ))
            }
        }

        activatedPluginIDsInOrder = activated
        return PluginPlatformBootstrapReport(
            activatedPluginIDs: activated,
            skippedPlugins: Self.sortedSkipped(skipped),
            managementDataCorrupted: false,
            corruptionCategory: nil,
            isHostShutdown: false
        )
    }

    /// 定位并核验单个插件包，成功返回清单；失败已记录诊断与跳过
    /// 条目，返回 nil。未签名开发报告会额外记录一条标记诊断。
    func loadVerifiedManifest(
        for record: ManagedPluginRecord,
        skipped: inout [PluginPlatformSkippedPlugin]
    ) -> PluginManifest? {
        let pluginID = record.pluginID
        if let manifest = builtInManifests[pluginID], manifest.version == record.activeVersion {
            return manifest
        }
        let packageDirectory = PluginPlatformPackageLayout.packageDirectory(
            platformDirectory: platformDirectory,
            pluginID: pluginID,
            version: record.activeVersion
        )
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: packageDirectory.path, isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            skipped.append(PluginPlatformSkippedPlugin(
                pluginID: pluginID, category: .packageDirectoryMissing
            ))
            diagnostics.record(PluginPlatformDiagnosticEvent(
                stage: .packageLoadFailed,
                pluginID: pluginID,
                category: PluginPlatformSkipCategory.packageDirectoryMissing.rawValue,
                message: "插件 \(pluginID.rawValue) 包目录缺失，已跳过"
            ))
            return nil
        }

        // 自愈稳定软链：启动扫描时把 `current` 对齐到管理记录的活动版本
        // （旧安装此前没有该软链，更新/回滚在崩溃恢复后也由此收敛）。
        _ = PluginPlatformPackageLayout.updateCurrentSymlink(
            platformDirectory: platformDirectory,
            pluginID: pluginID,
            version: record.activeVersion
        )

        let manifest: PluginManifest
        do {
            manifest = try loadManifest(
                at: packageDirectory.appendingPathComponent(
                    PluginPlatformPackageLayout.manifestFileName
                )
            )
        } catch {
            let category = Self.errorCategory(of: error)
            skipped.append(PluginPlatformSkippedPlugin(
                pluginID: pluginID, category: .manifestLoadFailed
            ))
            diagnostics.record(PluginPlatformDiagnosticEvent(
                stage: .packageLoadFailed,
                pluginID: pluginID,
                category: category,
                message: "插件 \(pluginID.rawValue) 清单加载失败"
                    + "（类别 \(category)），已跳过"
            ))
            return nil
        }

        guard manifest.id == pluginID,
            manifest.version == record.activeVersion else {
            skipped.append(PluginPlatformSkippedPlugin(
                pluginID: pluginID, category: .pluginIdentityMismatch
            ))
            diagnostics.record(PluginPlatformDiagnosticEvent(
                stage: .packageLoadFailed,
                pluginID: pluginID,
                category: PluginPlatformSkipCategory.pluginIdentityMismatch.rawValue,
                executionKind: Self.executionKind(of: manifest.execution),
                message: "插件 \(pluginID.rawValue) 清单身份与管理记录不一致，已跳过"
            ))
            return nil
        }

        let integrityManifest: PackageIntegrityManifest
        do {
            let data = try Data(contentsOf: packageDirectory.appendingPathComponent(
                PluginPlatformPackageLayout.integrityFileName
            ))
            integrityManifest = try PluginPlatformIntegrityManifestDecoder.decode(data)
        } catch {
            let category = Self.errorCategory(of: error)
            skipped.append(PluginPlatformSkippedPlugin(
                pluginID: pluginID, category: .integrityManifestLoadFailed
            ))
            diagnostics.record(PluginPlatformDiagnosticEvent(
                stage: .packageLoadFailed,
                pluginID: pluginID,
                category: category,
                executionKind: Self.executionKind(of: manifest.execution),
                message: "插件 \(pluginID.rawValue) 完整性清单加载失败"
                    + "（类别 \(category)），已跳过"
            ))
            return nil
        }

        let report: PackageVerificationReport
        do {
            report = try packageVerifier.verifyPackage(
                packageDirectory: packageDirectory,
                manifest: manifest,
                integrityManifest: integrityManifest,
                mode: verificationMode
            )
        } catch {
            let category = Self.errorCategory(of: error)
            skipped.append(PluginPlatformSkippedPlugin(
                pluginID: pluginID, category: .integrityVerificationFailed
            ))
            diagnostics.record(PluginPlatformDiagnosticEvent(
                stage: .integrityVerificationFailed,
                pluginID: pluginID,
                category: category,
                executionKind: Self.executionKind(of: manifest.execution),
                message: "插件 \(pluginID.rawValue) 完整性核验失败"
                    + "（类别 \(category)），已跳过"
            ))
            return nil
        }

        if report.signatureStatus.isUnsignedDevelopment {
            diagnostics.record(PluginPlatformDiagnosticEvent(
                stage: .integrityVerifiedUnsigned,
                pluginID: pluginID,
                executionKind: Self.executionKind(of: manifest.execution),
                message: "插件 \(pluginID.rawValue) 完整性通过但为开发未签名"
                    + "状态（已标记，不冒充已验签）"
            ))
        }
        return manifest
    }

    /// 加载并校验清单文件（严格 JSON 解析 → 冻结结构校验 → 强类型
    /// 解码）。失败只抛结构化类别错误，不回显文件内容。
    private func loadManifest(at url: URL) throws -> PluginManifest {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PluginError.invalidState("清单文件不可读")
        }
        let parsed: JSONValue
        do {
            parsed = try StrictJSON.parse(data)
        } catch {
            throw PluginError.invalidState("清单 JSON 不可解码")
        }
        guard ManifestValidator.validateManifest(json: parsed).isEmpty else {
            throw PluginError.invalidState("清单结构校验未通过")
        }
        do {
            return try PluginManifest(json: parsed, path: .root)
        } catch {
            throw PluginError.invalidState("清单类型解码失败")
        }
    }

    /// 依赖计划解析：逐个移除不可用依赖的消费方与循环成员并重试，
    /// 直到得出计划或剩余为空；其余规划错误跳过剩余并记录诊断。
    private func resolvePlan(
        registeredPluginIDs: [PluginID],
        skipped: inout [PluginPlatformSkippedPlugin]
    ) -> DependencyResolutionPlan? {
        var remaining = registeredPluginIDs
            .sorted { $0.rawValue < $1.rawValue }
        while !remaining.isEmpty {
            do {
                return try dependencyResolver.plan(enabledPluginIDs: remaining)
            } catch let error as PluginError {
                if error.kind == .dependencyUnavailable,
                    let consumer = Self.consumerPluginID(from: error),
                    remaining.contains(consumer) {
                    skipped.append(PluginPlatformSkippedPlugin(
                        pluginID: consumer, category: .dependencyUnavailable
                    ))
                    diagnostics.record(PluginPlatformDiagnosticEvent(
                        stage: .dependencyPlanFailed,
                        pluginID: consumer,
                        category: PluginPlatformSkipCategory.dependencyUnavailable.rawValue,
                        executionKind: catalog.manifest(for: consumer).map {
                            Self.executionKind(of: $0.execution)
                        },
                        message: "插件 \(consumer.rawValue) 必需依赖不可用，已跳过"
                    ))
                    remaining.removeAll { $0 == consumer }
                    continue
                }
                if let cycle = Self.cyclePluginIDs(from: error),
                    let victim = cycle
                        .filter({ remaining.contains($0) })
                        .min(by: { $0.rawValue < $1.rawValue }) {
                    skipped.append(PluginPlatformSkippedPlugin(
                        pluginID: victim, category: .cyclicDependency
                    ))
                    diagnostics.record(PluginPlatformDiagnosticEvent(
                        stage: .dependencyPlanFailed,
                        pluginID: victim,
                        category: PluginPlatformSkipCategory.cyclicDependency.rawValue,
                        executionKind: catalog.manifest(for: victim).map {
                            Self.executionKind(of: $0.execution)
                        },
                        message: "插件 \(victim.rawValue) 处于循环依赖，已跳过"
                    ))
                    remaining.removeAll { $0 == victim }
                    continue
                }
                // 其余规划错误：跳过剩余并记录（不带病激活）。
                diagnostics.record(PluginPlatformDiagnosticEvent(
                    stage: .dependencyPlanFailed,
                    category: Self.errorCategory(of: error),
                    message: "依赖计划解析失败（类别 \(Self.errorCategory(of: error))），"
                        + "剩余插件已跳过"
                ))
                for pluginID in remaining {
                    skipped.append(PluginPlatformSkippedPlugin(
                        pluginID: pluginID, category: .dependencyPlanningFailed
                    ))
                }
                return nil
            } catch {
                diagnostics.record(PluginPlatformDiagnosticEvent(
                    stage: .dependencyPlanFailed,
                    category: Self.errorCategory(of: error),
                    message: "依赖计划解析失败（类别 \(Self.errorCategory(of: error))），"
                        + "剩余插件已跳过"
                ))
                for pluginID in remaining {
                    skipped.append(PluginPlatformSkippedPlugin(
                        pluginID: pluginID, category: .dependencyPlanningFailed
                    ))
                }
                return nil
            }
        }
        return nil
    }

    /// 必需依赖边索引：消费方 → 必需提供者插件集合。
    private func requiredProvidersByConsumer(
        from plan: DependencyResolutionPlan?
    ) -> [PluginID: [PluginID]] {
        var result: [PluginID: [PluginID]] = [:]
        for edge in plan?.orderingEdges ?? [] {
            result[edge.consumerPluginID, default: []].append(edge.providerPluginID)
        }
        return result
    }

    /// 关闭后的 bootstrap 合成报告：零激活，启用意图插件全部记为
    /// 宿主已关闭跳过（不抛错，不再激活）。
    private func syntheticShutdownBootstrapReport() -> PluginPlatformBootstrapReport {
        PluginPlatformBootstrapReport(
            activatedPluginIDs: [],
            skippedPlugins: Self.sortedSkipped(
                enabledIntentPluginIDs.map {
                    PluginPlatformSkippedPlugin(
                        pluginID: $0, category: .hostAlreadyShutdown
                    )
                }
            ),
            managementDataCorrupted: cachedBootstrapReport?.managementDataCorrupted ?? false,
            corruptionCategory: cachedBootstrapReport?.corruptionCategory,
            isHostShutdown: true
        )
    }

    // MARK: - 有界关闭

    /// 有界关闭屏障（不抛）：按依赖逆序停用已激活插件，总等待不
    /// 超过期限（经注入时钟睡眠竞速）；超时未停完的插件记录为强
    /// 行放弃并保留诊断，函数必在期限内返回。重复关闭幂等返回同
    /// 一报告（alreadyShutdown 标记）；关闭后不再激活。
    public func shutdown(
        deadlineMilliseconds: Int64
    ) async -> PluginPlatformShutdownReport {
        if let inFlight = shutdownInFlightTask {
            let report = await inFlight.value
            return Self.markedAlreadyShutdown(report)
        }
        if let cached = cachedShutdownReport {
            return Self.markedAlreadyShutdown(cached)
        }
        let task = Task { await self.performShutdown(deadlineMilliseconds: deadlineMilliseconds) }
        shutdownInFlightTask = task
        let report = await task.value
        shutdownInFlightTask = nil
        if cachedShutdownReport == nil {
            cachedShutdownReport = report
        }
        return cachedShutdownReport ?? report
    }

    /// 执行一次关闭屏障（仅经 shutdown() 单飞入口调用）。
    private func performShutdown(
        deadlineMilliseconds: Int64
    ) async -> PluginPlatformShutdownReport {
        // 先置关闭标记：并发/后续 bootstrap 立即停止激活；若启动
        // 组装在途，先等其收敛（受关闭标记约束只会提前结束），再
        // 快照已激活集合，避免快照后新激活泄漏出屏障。
        isShutdown = true
        if let inFlight = bootstrapInFlightTask {
            _ = await inFlight.value
        }
        let activeSet = Set(activatedPluginIDsInOrder)
        let pending = plannedShutdownOrder.filter { activeSet.contains($0) }
        let deadline = Self.deadline(
            millisecondsFromNow: deadlineMilliseconds, clock: clock
        )

        var deactivated: [PluginID] = []
        var failed: [PluginID] = []
        var abandoned: [PluginID] = []
        var timedOut = false

        var index = 0
        while index < pending.count {
            let pluginID = pending[index]
            if clock.nowMilliseconds >= deadline {
                timedOut = true
                recordShutdownTimeouts(
                    for: Array(pending[index...]), abandoned: &abandoned
                )
                break
            }
            let outcome = await deactivateWithDeadline(
                pluginID: pluginID, deadlineMilliseconds: deadline
            )
            switch outcome {
            case .completed:
                deactivated.append(pluginID)
            case .failed(let category):
                failed.append(pluginID)
                diagnostics.record(PluginPlatformDiagnosticEvent(
                    stage: .deactivationFailed,
                    pluginID: pluginID,
                    category: category,
                    executionKind: catalog.manifest(for: pluginID).map {
                        Self.executionKind(of: $0.execution)
                    },
                    message: "插件 \(pluginID.rawValue) 停用失败"
                        + "（类别 \(category)），已记录并继续关闭其余插件"
                ))
            case .timedOut:
                timedOut = true
                recordShutdownTimeouts(
                    for: Array(pending[index...]), abandoned: &abandoned
                )
            }
            if timedOut { break }
            index += 1
        }

        activatedPluginIDsInOrder = []
        diagnostics.record(PluginPlatformDiagnosticEvent(
            stage: .shutdownCompleted,
            category: timedOut
                ? PluginPlatformDiagnosticStage.shutdownTimedOut.rawValue
                : nil,
            message: "宿主关闭屏障完成：已停用 \(deactivated.count) 个，"
                + "失败 \(failed.count) 个，放弃 \(abandoned.count) 个"
        ))
        return PluginPlatformShutdownReport(
            deactivatedPluginIDs: deactivated,
            failedPluginIDs: failed,
            abandonedPluginIDs: abandoned,
            timedOut: timedOut,
            alreadyShutdown: false
        )
    }

    /// 为超时未停完的插件逐个记录强行放弃诊断。
    private func recordShutdownTimeouts(
        for pluginIDs: [PluginID],
        abandoned: inout [PluginID]
    ) {
        for pluginID in pluginIDs {
            abandoned.append(pluginID)
            diagnostics.record(PluginPlatformDiagnosticEvent(
                stage: .shutdownTimedOut,
                pluginID: pluginID,
                executionKind: catalog.manifest(for: pluginID).map {
                    Self.executionKind(of: $0.execution)
                },
                message: "插件 \(pluginID.rawValue) 关闭期限内未停完，已强行放弃"
            ))
        }
    }

    /// 单次停用的期限竞速：停用任务与时钟睡眠任务并发，首个到达
    /// 胜出；胜出后取消另一任务（协作式，忽略取消的停用视为已
    /// 放弃，由汇总与诊断承载）。竞速盒保证恰一次恢复。
    private func deactivateWithDeadline(
        pluginID: PluginID,
        deadlineMilliseconds: Int64
    ) async -> PluginPlatformDeactivationRaceBox.Outcome {
        let box = PluginPlatformDeactivationRaceBox()
        let activator = self.activator
        let clock = self.clock
        let deactivationTask = Task.detached {
            do {
                try await activator.deactivate(
                    pluginID: pluginID, reason: .shutdown
                )
                box.resolve(.completed)
            } catch {
                box.resolve(.failed(category: Self.errorCategory(of: error)))
            }
        }
        let sleeperTask = Task.detached {
            await clock.sleep(untilMilliseconds: deadlineMilliseconds)
            box.resolve(.timedOut)
        }
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<PluginPlatformDeactivationRaceBox.Outcome, Never>) in
            box.setContinuation(continuation)
        }
        deactivationTask.cancel()
        sleeperTask.cancel()
        return outcome
    }
}
