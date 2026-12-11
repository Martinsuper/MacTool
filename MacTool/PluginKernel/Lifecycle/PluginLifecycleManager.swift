//
// PluginLifecycleManager.swift
// MacTool 插件平台 · PluginKernel 模块 · Lifecycle
//
// 插件生命周期状态机（T10，docs/plugin-implementation-tasks.md T10；
// docs/plugin-architecture.md 第 4、5 节；docs/plugin-sdk-protocol.md
// 第 3、7、8 节）：
// - 按需延迟激活：目录只存描述；实例由状态机在 activate /
//   activateIfNeeded 时经注入工厂创建（并发激活合并后只创建一次）；
// - 单飞合并：同一 PluginID 的并发激活合并为同一次启动（同一在途
//   任务）；active 状态重复激活幂等返回同一结果；每次新激活尝试
//   严格单调递增 InstanceGeneration；
// - 激活事务（MainActor）：register(in:) → validateCompleteness /
//   commit() → activate(context:)；全部成功才发布 CommittedPluginBindings
//   并转入 active；任一步失败回滚暂存注册、调用实例 deactivate 统一
//   回收并关闭 ManagedPluginScope（回收期限可注入，默认期限来自
//   管理器注入值）；
// - 激活中停用：starting 收到 deactivate 时登记停止意图、取消激活
//   流程并等待展开；绑定不发布；清理干净进入 dormant（disable 意图
//   落 disabled），否则进入隔离失败态；
// - 原生残留隔离：作用域回收报告 isClean == false（residuals 非空）
//   时进入隔离失败态，此后 activate 一律抛 PluginError(kind:
//   .invalidState) 拒绝，直到宿主重启重建管理器或插件被卸载；
// - 停用 / 启用 / 卸载：active 停用先转 stopping 再回收；dormant 的
//   重复停用幂等；运行中的插件拒绝卸载；removed 为终态。
// 全部状态转换在 MainActor 上串行完成；等待一律以挂起表达（期限由
// 测试注入虚拟时钟），不轮询、不使用真实睡眠。激活流程必须在挂起
// 点响应取消；不响应取消的实例会阻塞停用展开，由宿主诊断处理。
//

import Foundation
import PluginSDK

/// 插件生命周期状态机：激活、休眠、停用、失败、代次切换与统一回收。
@MainActor
public final class PluginLifecycleManager {
    // MARK: - 内部类型

    /// 激活中停用的展开参数：原因、回收期限与清理干净后的落点状态。
    struct StopIntent {
        let reason: DeactivationReason
        let deadline: ScopeCleanupDeadline?
        let finalState: PluginLifecycleState
    }

    /// 单个插件的可变生命周期记录（快照经 PluginLifecycleRecord 发布）。
    /// 模块内可见：管理指令与查询扩展（同模块文件）共用存取辅助。
    struct Entry {
        var state: PluginLifecycleState = .disabled
        var generation: InstanceGeneration?
        var committedBindings: CommittedPluginBindings?
        var activationResult: PluginActivationResult?
        var isQuarantined = false
        var lastCloseReport: ScopeCloseReport?
        var failureMessage: String?
        /// active 期间的运行引用（stopping 回收与查询使用）。
        var instance: NativePluginInstance?
        var registrar: StagingPluginRegistrar?
        var scope: ManagedPluginScope?
    }

    // MARK: - 依赖

    private let sessionID: SessionID
    /// 描述目录（模块内可见：查询扩展读取登记清单）。
    let catalog: PluginCatalog
    private let environment: PluginActivationEnvironment
    private let makeInstance: @MainActor @Sendable (
        PluginManifest
    ) throws -> NativePluginInstance
    private let scopeObserver: (any ManagedScopeReclaimObserver)?
    private let defaultStopDeadline: ScopeCleanupDeadline?

    // MARK: - 状态存储

    private var entries: [PluginID: Entry] = [:]
    /// 激活中停用的意图（激活任务取消后的展开参数；先消费方生效）。
    private var pendingStops: [PluginID: StopIntent] = [:]
    /// 在途激活任务（单飞合并键；starting 状态必有对应任务）。
    private var inFlightActivations: [PluginID: Task<PluginActivationResult, Error>] = [:]
    /// 在途回收任务（停用与失败展开；以未取消任务执行，保证期限语义）。
    private var inFlightStops: [PluginID: Task<PluginLifecycleRecord, Never>] = [:]
    /// 全局代次序号（严格单调递增，从 1 开始）。
    private var generationSequence: Int64 = 0

    // MARK: - 初始化

    /// 创建生命周期管理器。
    /// - Parameters:
    ///   - sessionID: 宿主会话标识（进入每次激活的 RuntimeIdentity）。
    ///   - catalog: 已登记描述目录（只存描述；实例按需创建）。
    ///   - environment: 激活依赖环境（配置 / 服务 / 原生监听）。
    ///   - makeInstance: 本代次实例工厂；每次激活尝试调用一次（单飞
    ///     合并后也只调用一次），失败即本次激活事务失败。
    ///   - scopeObserver: 每个受管作用域的回收观察者（记账/诊断钩子）。
    ///   - defaultStopDeadline: 停用未显式提供期限时使用的默认清理期限。
    public init(
        sessionID: SessionID,
        catalog: PluginCatalog,
        environment: PluginActivationEnvironment,
        makeInstance: @escaping @MainActor @Sendable (PluginManifest) throws ->
            NativePluginInstance,
        scopeObserver: (any ManagedScopeReclaimObserver)? = nil,
        defaultStopDeadline: ScopeCleanupDeadline? = nil
    ) {
        self.sessionID = sessionID
        self.catalog = catalog
        self.environment = environment
        self.makeInstance = makeInstance
        self.scopeObserver = scopeObserver
        self.defaultStopDeadline = defaultStopDeadline
    }

    // MARK: - 激活

    /// 激活插件（幂等且单飞合并）。
    /// - active：返回已发布结果（不创建新实例、不递增代次）；
    /// - starting：等待在途激活，合并为同一次启动；
    /// - dormant / 清理干净的可重试 failed：发起新激活尝试（代次 +1）；
    /// - stopping：等待在途回收完成后按最新状态重新裁决；
    /// - disabled / removed / 隔离失败态：抛 PluginError(kind: .invalidState)。
    /// 激活任务被停用取消时，调用方收到 PluginError(kind: .cancelled)。
    public func activate(pluginID: PluginID) async throws -> PluginActivationResult {
        while true {
            guard catalog.manifest(for: pluginID) != nil else {
                throw Self.invalidState(
                    "插件未在目录登记：\(pluginID.rawValue)", pluginID: pluginID
                )
            }
            let entry = try requireEntry(pluginID)
            if entry.isQuarantined {
                throw Self.invalidState(
                    "插件处于原生残留隔离失败态，拒绝激活（需宿主重启重建管理器或卸载插件）："
                        + pluginID.rawValue,
                    pluginID: pluginID
                )
            }
            switch entry.state {
            case .active:
                guard let result = entry.activationResult else {
                    throw Self.invalidState(
                        "active 状态缺少已发布激活结果", pluginID: pluginID
                    )
                }
                return result
            case .starting:
                guard let activation = inFlightActivations[pluginID] else {
                    throw Self.invalidState(
                        "starting 状态缺少在途激活任务", pluginID: pluginID
                    )
                }
                // 单飞合并：成功返回同一结果；失败原样重抛（不自动重试）。
                return try await activation.value
            case .stopping:
                guard let stop = inFlightStops[pluginID] else {
                    throw Self.invalidState(
                        "stopping 状态缺少在途回收任务", pluginID: pluginID
                    )
                }
                // 启停按插件串行协调：等待回收完成后重新裁决。
                _ = await stop.value
                continue
            case .dormant, .failed:
                return try await beginActivation(pluginID: pluginID)
            case .disabled:
                throw Self.invalidState(
                    "插件未启用，拒绝激活：先 enable", pluginID: pluginID
                )
            case .removed:
                throw Self.invalidState("插件已卸载，拒绝激活", pluginID: pluginID)
            }
        }
    }

    /// 按需激活（命令 / 服务路由触发入口）：休眠 → 启动；active →
    /// 幂等返回；其余状态语义同 `activate(pluginID:)`。
    public func activateIfNeeded(pluginID: PluginID) async throws -> PluginActivationResult {
        try await activate(pluginID: pluginID)
    }

    /// 发起新激活尝试：转入 starting、分配代次并登记在途任务。
    private func beginActivation(
        pluginID: PluginID
    ) async throws -> PluginActivationResult {
        guard let manifest = catalog.manifest(for: pluginID) else {
            throw Self.invalidState(
                "插件未在目录登记：\(pluginID.rawValue)", pluginID: pluginID
            )
        }
        generationSequence += 1
        let generation = try InstanceGeneration(sequence: generationSequence)
        mutateEntry(pluginID) { entry in
            entry.state = .starting
            entry.generation = generation
            entry.committedBindings = nil
            entry.activationResult = nil
            entry.failureMessage = nil
        }
        let activation = Task {
            try await performActivation(
                pluginID: pluginID, manifest: manifest, generation: generation
            )
        }
        inFlightActivations[pluginID] = activation
        return try await activation.value
    }

    /// 激活事务执行体：register → commit → activate；全部成功发布绑定
    /// 并转 active；任一步失败把展开交给未取消的回收任务统一处理。
    private func performActivation(
        pluginID: PluginID,
        manifest: PluginManifest,
        generation: InstanceGeneration
    ) async throws -> PluginActivationResult {
        var instance: NativePluginInstance?
        var scope: ManagedPluginScope?
        var registrar: StagingPluginRegistrar?
        do {
            let made = try makeInstance(manifest)
            instance = made
            let freshScope = ManagedPluginScope(observer: scopeObserver)
            scope = freshScope
            let freshRegistrar = StagingPluginRegistrar(manifest: manifest)
            registrar = freshRegistrar
            let context = KernelPluginContext(
                identity: PluginIdentity(
                    pluginID: manifest.id, pluginVersion: manifest.version
                ),
                runtime: RuntimeIdentity(
                    sessionID: sessionID, generation: generation.token
                ),
                settings: environment.settings,
                services: environment.servicesProvider?(manifest, freshScope) ?? environment.services,
                scope: freshScope,
                nativeLifecycle: environment.nativeLifecycleProvider?(manifest)
            )
            try made.module.register(in: freshRegistrar)
            try requireNotCancelled()
            try freshRegistrar.validateCompleteness()
            let bindings = try freshRegistrar.commit()
            try requireNotCancelled()
            try await made.plugin.activate(context: context)
            try requireNotCancelled()

            // 全部成功：发布绑定并转入 active。
            let result = PluginActivationResult(
                pluginID: pluginID,
                generation: generation,
                bindings: bindings,
                scope: freshScope
            )
            mutateEntry(pluginID) { entry in
                entry.state = .active
                entry.instance = made
                entry.registrar = freshRegistrar
                entry.scope = freshScope
                entry.committedBindings = bindings
                entry.activationResult = result
                entry.failureMessage = nil
            }
            inFlightActivations[pluginID] = nil
            return result
        } catch {
            inFlightActivations[pluginID] = nil
            // 转入 stopping 并把展开交给未取消的回收任务执行：激活任务
            // 可能已处于取消状态，取消中执行回收会让期限语义失真。
            // （局部变量先固化为常量再交给 @Sendable 回收任务捕获。）
            mutateEntry(pluginID) { $0.state = .stopping }
            let intent = pendingStops[pluginID]
            let failedInstance = instance
            let failedScope = scope
            let failedRegistrar = registrar
            let unwind = Task {
                await self.unwindActivation(
                    pluginID: pluginID,
                    instance: failedInstance,
                    scope: failedScope,
                    registrar: failedRegistrar,
                    intent: intent,
                    failure: error
                )
            }
            inFlightStops[pluginID] = unwind
            if intent != nil {
                throw PluginError.cancelled(
                    "激活已被停用请求取消，回收完成后进入停用落点：\(pluginID.rawValue)",
                    details: .object(["pluginID": .string(pluginID.rawValue)])
                )
            }
            throw error
        }
    }

    /// 激活失败的统一展开：回滚暂存注册 → deactivate 统一回收 →
    /// 关闭作用域（期限可注入）→ 按报告落点。
    private func unwindActivation(
        pluginID: PluginID,
        instance: NativePluginInstance?,
        scope: ManagedPluginScope?,
        registrar: StagingPluginRegistrar?,
        intent: StopIntent?,
        failure: Error
    ) async -> PluginLifecycleRecord {
        registrar?.rollback()
        if let instance {
            await instance.plugin.deactivate(
                reason: intent?.reason ?? .activationFailed
            )
        }
        let report = await closeReport(
            scope: scope, deadline: intent?.deadline ?? defaultStopDeadline
        )
        mutateEntry(pluginID) { entry in
            entry.instance = nil
            entry.registrar = nil
            entry.scope = nil
            entry.lastCloseReport = report
            if report.isClean {
                if let intent {
                    // 激活中停用且清理干净：落到停用意图指定的状态。
                    entry.state = intent.finalState
                    entry.failureMessage = nil
                } else {
                    // 清理干净的激活失败：可重试故障态（不隔离）。
                    entry.state = .failed
                    entry.failureMessage = String(describing: failure)
                }
            } else {
                // 回收不干净：隔离失败态，阻止再激活。
                entry.state = .failed
                entry.isQuarantined = true
                entry.failureMessage = String(describing: failure)
            }
        }
        pendingStops[pluginID] = nil
        inFlightStops[pluginID] = nil
        return makeRecord(pluginID)
    }

    // MARK: - 停用

    /// 停用插件（幂等）：
    /// - starting：登记停止意图、取消激活流程并等待展开；清理干净
    ///   进入 dormant，否则进入隔离失败态；
    /// - active：转入 stopping，deactivate 统一回收后落 dormant；
    /// - stopping：等待在途回收完成（返回同一记录）；
    /// - dormant / disabled / failed / removed：无运行实例，幂等返回。
    /// 并发多次停用合并为同一次回收；清理期限未提供时使用注入默认值。
    public func deactivate(
        pluginID: PluginID,
        reason: DeactivationReason,
        deadline: ScopeCleanupDeadline? = nil
    ) async throws -> PluginLifecycleRecord {
        let entry = try requireEntry(pluginID)
        switch entry.state {
        case .starting:
            pendingStops[pluginID] = StopIntent(
                reason: reason,
                deadline: deadline ?? defaultStopDeadline,
                finalState: .dormant
            )
            let activation = inFlightActivations[pluginID]
            activation?.cancel()
            if let activation { _ = try? await activation.value }
            if let stop = inFlightStops[pluginID] { _ = await stop.value }
            return makeRecord(pluginID)
        case .stopping:
            if let stop = inFlightStops[pluginID] { _ = await stop.value }
            return makeRecord(pluginID)
        case .active:
            mutateEntry(pluginID) { $0.state = .stopping }
            let stop = Task {
                await self.performActiveStop(
                    pluginID: pluginID,
                    reason: reason,
                    deadline: deadline ?? defaultStopDeadline
                )
            }
            inFlightStops[pluginID] = stop
            return await stop.value
        case .dormant, .disabled, .failed, .removed:
            // 无运行实例：重复停用幂等返回当前记录。
            return makeRecord(pluginID)
        }
    }

    /// active 停用的执行体：deactivate 统一回收 → 关闭作用域 → 落点。
    /// 前置：状态已同步置为 stopping（拒绝并发重复回收）。
    private func performActiveStop(
        pluginID: PluginID,
        reason: DeactivationReason,
        deadline: ScopeCleanupDeadline?
    ) async -> PluginLifecycleRecord {
        let entry = entries[pluginID] ?? Entry()
        let instance = entry.instance
        let scope = entry.scope
        if let instance {
            await instance.plugin.deactivate(reason: reason)
        }
        let report = await closeReport(scope: scope, deadline: deadline)
        mutateEntry(pluginID) { entry in
            entry.instance = nil
            entry.registrar = nil
            entry.scope = nil
            entry.committedBindings = nil
            entry.activationResult = nil
            entry.lastCloseReport = report
            if report.isClean {
                entry.state = .dormant
                entry.failureMessage = nil
            } else {
                entry.state = .failed
                entry.isQuarantined = true
                entry.failureMessage = "停用回收存在未释放残留：\(report)"
            }
        }
        inFlightStops[pluginID] = nil
        return makeRecord(pluginID)
    }

    // MARK: - 内部实现

    /// 读取（或惰性创建 disabled 记录）；未在目录登记返回 nil。
    /// 模块内可见：管理指令与查询扩展（同模块文件）共用。
    @discardableResult
    func ensureEntry(_ pluginID: PluginID) -> Entry? {
        if let existing = entries[pluginID] { return existing }
        guard catalog.manifest(for: pluginID) != nil else { return nil }
        let fresh = Entry()
        entries[pluginID] = fresh
        return fresh
    }

    /// 读取记录；未在目录登记抛 PluginError(kind: .invalidState)。
    func requireEntry(_ pluginID: PluginID) throws -> Entry {
        guard let entry = ensureEntry(pluginID) else {
            throw Self.invalidState(
                "插件未在目录登记：\(pluginID.rawValue)", pluginID: pluginID
            )
        }
        return entry
    }

    /// 就地修改记录（MainActor 上原子完成）。
    func mutateEntry(_ pluginID: PluginID, _ body: (inout Entry) -> Void) {
        var entry = entries[pluginID] ?? Entry()
        body(&entry)
        entries[pluginID] = entry
    }

    /// 构造状态快照。
    func makeRecord(_ pluginID: PluginID) -> PluginLifecycleRecord {
        let entry = entries[pluginID] ?? Entry()
        return PluginLifecycleRecord(
            pluginID: pluginID,
            state: entry.state,
            generation: entry.generation,
            committedBindings: entry.committedBindings,
            isQuarantined: entry.isQuarantined,
            lastCloseReport: entry.lastCloseReport,
            failureMessage: entry.failureMessage
        )
    }

    /// 关闭作用域并取报告；无作用域（更早失败）返回干净空报告。
    private func closeReport(
        scope: ManagedPluginScope?, deadline: ScopeCleanupDeadline?
    ) async -> ScopeCloseReport {
        guard let scope else {
            return ScopeCloseReport(releasedCount: 0, residuals: [])
        }
        return await scope.closeWithReport(deadline: deadline)
    }

    /// 激活协作检查点：任务被取消（停用请求）即抛 CancellationError。
    private func requireNotCancelled() throws {
        if Task.isCancelled {
            throw CancellationError()
        }
    }

    /// 统一 invalidState 错误构造（携带 pluginID 细节）。
    static func invalidState(
        _ message: String, pluginID: PluginID
    ) -> PluginError {
        PluginError(
            kind: .invalidState,
            message: message,
            details: .object(["pluginID": .string(pluginID.rawValue)])
        )
    }
}
