//
// ExternalPluginLifecycleCoordinator.swift
// MacTool 插件平台 · PluginKernel 模块 · External
//
// 外部插件生命周期与代次管理（T20，docs/plugin-implementation-tasks.md
// T20；docs/plugin-sdk-protocol.md 第 3、7、8、13 节）：
// - 按需激活：握手（plugin.initialize，宿主与已验证清单交叉核对身份）
//   → plugin.activate（新生成单调 InstanceGeneration）→ 绑定清单贡献
//   （返回集必须与清单声明匹配，不接受临时新增入口）→ active；
//   并发激活单飞合并为同一次启动；
// - 优雅停用：plugin.deactivate + terminate(gracePeriodMs:)；代次切换
//   （停用/重启）时经 T11 OperationCoordinator.invalidateGeneration 对
//   旧代次全部未终结操作提交 staleGeneration 终态（旧代次结果一律丢弃）；
// - 状态门禁：disabled / removed 拒绝执行与激活；enable/disable/remove
//   管理指令语义与原生状态机一致（removed 为终态）；
// - 配置方法桥接：新会话自动挂接 ExternalSettingsInboundBridge 的
//   settings.snapshot / settings.update / capability.request 处理器；
// - 健康检查：转发会话健康探测；探测失败按断线处理并通知断线观察者
//   （触发在途操作回收裁决，由命令/服务桥接执行）；
// - 断线事件：订阅会话断线并广播给观察者（命令路由据此按副作用类别
//   对在途外部操作裁决终态；断线不提交 staleGeneration，避免把可重算
//   断线误判为代次失效）。
//

import Foundation
import PluginSDK

// MARK: - 运行阶段与快照

/// 外部插件运行阶段（对齐第 7 节连接状态机激活段）。
public enum ExternalPluginRuntimePhase: String, Sendable, Equatable {
    /// 已启用、尚无运行会话（可按需激活）。
    case dormant
    /// 激活进行中（握手/激活事务）。
    case starting
    /// 运行中（绑定已提交）。
    case active
    /// 停用回收进行中。
    case stopping
}

/// 外部插件运行快照（诊断与查询用）。
public struct ExternalPluginRuntimeSnapshot: Sendable, CustomStringConvertible {
    /// 插件 ID。
    public let pluginID: PluginID
    /// 运行阶段。
    public let phase: ExternalPluginRuntimePhase
    /// 最近一次激活尝试的代次（尚无激活尝试为 nil）。
    public let generation: InstanceGeneration?
    /// 当前绑定（仅 active 非空）。
    public let bindings: ExternalActivationBindings?
    /// 是否已启用（enable 意图）。
    public let isEnabled: Bool
    /// 是否已卸载（终态）。
    public let isRemoved: Bool
    /// 最近一次失败说明（无失败为 nil）。
    public let failureMessage: String?

    public var description: String {
        "ExternalPluginRuntimeSnapshot(\(pluginID.rawValue): \(phase.rawValue), "
            + "generation: \(generation?.description ?? "nil"), "
            + "enabled: \(isEnabled), removed: \(isRemoved))"
    }
}

/// 按需激活返回的运行事实：会话、会话标识、真实代次与绑定清单。
public struct ExternalActivationLease: Sendable {
    /// 活跃会话。
    public let session: any ExternalPluginSessionProtocol
    /// 会话唯一定向 SessionID。
    public let sessionID: SessionID
    /// 本次激活的运行代次。
    public let generation: InstanceGeneration
    /// 已提交的绑定清单。
    public let bindings: ExternalActivationBindings
}

// MARK: - 协调器

/// 外部插件生命周期协调器：握手、按需激活、代次切换、优雅停用与健康
/// 探测的统一入口。全部状态转换在 MainActor 上串行完成；运行记录为
/// 引用类型（协调器独占访问，仅经 MainActor 方法修改）。
@MainActor
public final class ExternalPluginLifecycleCoordinator {
    /// 单个插件的可变运行记录（引用类型：MainActor 独占修改）。
    private final class Record {
        var isEnabled = true
        var isRemoved = false
        var phase: ExternalPluginRuntimePhase = .dormant
        var generation: InstanceGeneration?
        var session: (any ExternalPluginSessionProtocol)?
        var bindings: ExternalActivationBindings?
        var failureMessage: String?
        var activationTask: Task<ExternalActivationLease, Error>?
    }

    /// 描述目录（清单声明与绑定匹配核验来源）。
    private let catalog: PluginCatalog
    /// 操作与终态协调器（代次切换失效旧代次在途操作）。
    private let operations: OperationCoordinator
    /// 会话工厂：为指定插件建立新的外部会话（宿主组装注入；生产对接
    /// T18 ExternalProcessSession + T17 BidirectionalRPCChannel）。
    private let makeSession: @Sendable (PluginID) async throws ->
        any ExternalPluginSessionProtocol
    /// 入站配置/能力桥接（挂接 settings.snapshot/update 与
    /// capability.request；可缺省）。
    private let settingsInbound: ExternalSettingsInboundBridge?
    /// 停用宽限期毫秒（第 13 节默认 5 秒）。
    private let deactivateGracePeriodMs: Int64

    private var records: [PluginID: Record] = [:]
    /// 全局代次序号（严格单调递增，从 1 开始）。
    private var generationSequence: Int64 = 0
    /// 断线观察者（命令/服务桥接注册，据此按副作用类别裁决在途操作）。
    private var disconnectSinks: [@Sendable (String) async -> Void] = []
    /// 代次失效观察者（命令/服务桥接注册：停用/重启切换代次时对归属
    /// 插件的全部未终结操作提交 staleGeneration 终态，含暂存代次操作）。
    private var invalidationSinks: [@Sendable (PluginID, String) async -> Void] = []

    /// 公开构造。
    /// - Parameters:
    ///   - catalog: 已登记描述目录。
    ///   - operations: 操作与终态协调器（注入单调/虚拟时钟）。
    ///   - makeSession: 会话工厂（每次激活缺会话时调用；工厂负责进程
    ///     启动与通道建立，失败抛 PluginError）。
    ///   - settingsInbound: 入站配置/能力桥接（可缺省）。
    ///   - deactivateGracePeriodMs: 停用宽限期毫秒（默认 5000）。
    public init(
        catalog: PluginCatalog,
        operations: OperationCoordinator,
        makeSession: @escaping @Sendable (PluginID) async throws ->
            any ExternalPluginSessionProtocol,
        settingsInbound: ExternalSettingsInboundBridge? = nil,
        deactivateGracePeriodMs: Int64 = 5_000
    ) {
        self.catalog = catalog
        self.operations = operations
        self.makeSession = makeSession
        self.settingsInbound = settingsInbound
        self.deactivateGracePeriodMs = deactivateGracePeriodMs
    }

    // MARK: 观察者

    /// 注册断线观察者（断线原因描述广播；观察者不得重入协调器）。
    public func addDisconnectSink(
        _ sink: @escaping @Sendable (String) async -> Void
    ) {
        disconnectSinks.append(sink)
    }

    /// 注册代次失效观察者（停用/切换代次时广播；观察者不得重入协调器）。
    public func addInvalidationSink(
        _ sink: @escaping @Sendable (PluginID, String) async -> Void
    ) {
        invalidationSinks.append(sink)
    }

    /// 广播代次失效（停用/重启切换代次；含暂存代次的在途操作由观察者
    /// 一并提交 staleGeneration，旧代次结果一律不再交付）。
    private func notifyGenerationInvalidated(
        pluginID: PluginID, reason: String
    ) async {
        for sink in invalidationSinks {
            await sink(pluginID, reason)
        }
    }

    // MARK: 管理指令

    /// 启用插件：允许按需激活。removed 幂等返回；已启用幂等。
    public func enable(pluginID: PluginID) throws {
        let record = try ensureRecord(pluginID)
        guard !record.isRemoved else { return }
        record.isEnabled = true
        record.failureMessage = nil
    }

    /// 停用插件（启用意图关闭）：active / starting 先优雅停用，再落
    /// disabled；dormant 幂等；removed 拒绝。
    public func disable(
        pluginID: PluginID, reason: DeactivationReason = .disabled
    ) async throws {
        let record = try requireRecord(pluginID)
        guard !record.isRemoved else {
            throw Self.invalidState("插件已卸载，拒绝停用", pluginID: pluginID)
        }
        if record.phase == .starting || record.phase == .active {
            try await deactivate(pluginID: pluginID, reason: reason)
        }
        record.isEnabled = false
    }

    /// 卸载插件：运行中先优雅停用，随后进入 removed 终态（重复幂等）。
    public func remove(pluginID: PluginID) async throws {
        let record = try requireRecord(pluginID)
        guard !record.isRemoved else { return }
        if record.phase == .starting || record.phase == .active {
            try await deactivate(pluginID: pluginID, reason: .disabled)
        }
        record.isRemoved = true
        record.isEnabled = false
        record.generation = nil
        record.bindings = nil
        record.session = nil
    }

    // MARK: 激活（单飞合并）

    /// 按需激活：dormant → 握手 + plugin.activate（新代次）+ 绑定匹配
    /// → active；starting → 等待在途激活合并；active → 幂等返回；
    /// disabled / removed → invalidState 拒绝。代次切换时对旧代次全部
    /// 未终结操作提交 staleGeneration 终态。
    @discardableResult
    public func activateIfNeeded(pluginID: PluginID) async throws ->
        ExternalActivationLease {
        let record = try requireRecord(pluginID)
        guard !record.isRemoved else {
            throw Self.invalidState("插件已卸载，拒绝激活", pluginID: pluginID)
        }
        guard record.isEnabled else {
            throw Self.invalidState("插件未启用，拒绝激活：先 enable", pluginID: pluginID)
        }
        switch record.phase {
        case .active:
            guard let session = record.session, let bindings = record.bindings,
                let generation = record.generation else {
                throw Self.invalidState("active 状态缺少运行会话或绑定", pluginID: pluginID)
            }
            return ExternalActivationLease(
                session: session,
                sessionID: session.sessionID,
                generation: generation,
                bindings: bindings
            )
        case .starting:
            guard let activation = record.activationTask else {
                throw Self.invalidState("starting 状态缺少在途激活任务", pluginID: pluginID)
            }
            return try await activation.value
        case .stopping, .dormant:
            break
        }
        // 单飞合并：登记在途任务后再等待，避免并发激活重复启动。
        record.phase = .starting
        record.failureMessage = nil
        let activation = Task { try await self.performActivation(pluginID: pluginID) }
        record.activationTask = activation
        do {
            let lease = try await activation.value
            record.activationTask = nil
            return lease
        } catch {
            record.activationTask = nil
            throw error
        }
    }

    /// 激活事务执行体：会话建立 → 握手交叉核对 → 新代次激活 → 绑定
    /// 匹配 → 发布。任一步失败回收会话并落回 dormant。
    private func performActivation(pluginID: PluginID) async throws ->
        ExternalActivationLease {
        guard let manifest = catalog.manifest(for: pluginID) else {
            throw Self.invalidState("插件未在目录登记：\(pluginID.rawValue)", pluginID: pluginID)
        }
        let record = try requireRecord(pluginID)
        do {
            let session = try await ensureSession(pluginID: pluginID, record: record)
            // 1. 握手（plugin.initialize）：宿主与清单交叉核对自报身份。
            let handshake = try await session.initialize()
            guard handshake.pluginID == pluginID else {
                throw Self.invalidState(
                    "握手身份不符（清单 \(pluginID.rawValue)，插件自报 "
                        + "\(handshake.pluginID.rawValue)）",
                    pluginID: pluginID
                )
            }
            guard handshake.pluginVersion == manifest.version else {
                throw Self.invalidState(
                    "握手版本不符（清单 \(manifest.version.description)，"
                        + "插件自报 \(handshake.pluginVersion.description)）",
                    pluginID: pluginID
                )
            }
            // 2. 新代次激活（plugin.activate）。
            generationSequence += 1
            let generation = try InstanceGeneration(sequence: generationSequence)
            let bindings = try await session.activate(
                generation: generation.token, grantedCapabilities: []
            )
            guard bindings.generation == generation.token else {
                throw Self.invalidState(
                    "激活代次不符（期望 \(generation.token.rawValue)，"
                        + "返回 \(bindings.generation.rawValue)）",
                    pluginID: pluginID
                )
            }
            // 3. 绑定匹配核验：返回集必须与清单声明一致，不接受新增入口。
            try Self.validateBindings(
                bindings: bindings, manifest: manifest, pluginID: pluginID
            )
            // 4. 代次切换：旧代次全部未终结操作提交 staleGeneration 终态
            //    （含暂存代次；由代次失效观察者与协调器共同收敛）。
            if let previous = record.generation, previous.token != generation.token {
                operations.invalidateGeneration(
                    previous.token, reason: "外部插件已切换运行代次"
                )
                await notifyGenerationInvalidated(
                    pluginID: pluginID, reason: "外部插件已切换运行代次"
                )
            }
            record.generation = generation
            record.bindings = bindings
            record.phase = .active
            record.failureMessage = nil
            return ExternalActivationLease(
                session: session,
                sessionID: session.sessionID,
                generation: generation,
                bindings: bindings
            )
        } catch {
            // 激活失败：回收会话并落回 dormant（可重试；清理干净）。
            if let session = record.session {
                await session.terminate(gracePeriodMs: deactivateGracePeriodMs)
            }
            record.session = nil
            record.bindings = nil
            record.phase = .dormant
            record.failureMessage = String(describing: error)
            throw error
        }
    }

    /// 绑定匹配核验：commandIDs / providerIDs 必须是清单声明的子集。
    private static func validateBindings(
        bindings: ExternalActivationBindings, manifest: PluginManifest,
        pluginID: PluginID
    ) throws {
        let declaredCommands = Set(manifest.contributions.commands.map(\.id))
        let unexpectedCommands = bindings.commandIDs.filter { !declaredCommands.contains($0) }
        guard unexpectedCommands.isEmpty else {
            throw Self.invalidState(
                "激活返回了清单未声明的命令："
                    + unexpectedCommands.map(\.rawValue).joined(separator: ", "),
                pluginID: pluginID
            )
        }
        let declaredProviders = Set(manifest.provides.map(\.providerID))
        let unexpectedProviders = bindings.providerIDs.filter { !declaredProviders.contains($0) }
        guard unexpectedProviders.isEmpty else {
            throw Self.invalidState(
                "激活返回了清单未声明的 Provider："
                    + unexpectedProviders.map(\.rawValue).joined(separator: ", "),
                pluginID: pluginID
            )
        }
    }

    // MARK: 停用

    /// 优雅停用：plugin.deactivate（取消插件侧活跃操作）→ 旧代次在途
    /// 操作失效（staleGeneration）→ terminate(gracePeriodMs:) 回收进程
    /// → 落回 dormant（下次激活建立新会话与新代次）。dormant 幂等。
    @discardableResult
    public func deactivate(
        pluginID: PluginID, reason: DeactivationReason = .disabled
    ) async throws -> ExternalDeactivationSummary? {
        let record = try requireRecord(pluginID)
        guard !record.isRemoved else {
            throw Self.invalidState("插件已卸载，拒绝停用", pluginID: pluginID)
        }
        guard record.phase == .active, let session = record.session,
            let generation = record.generation else {
            if record.phase == .dormant { return nil }
            // 停用回收中会话已断线清空（stopping 且无会话）：落回 dormant
            // 幂等返回，避免残留阶段使后续停用/卸载被永久拒绝。
            if record.phase == .stopping, record.session == nil {
                record.phase = .dormant
                return nil
            }
            throw Self.invalidState(
                "当前阶段 \(record.phase.rawValue) 不允许停用", pluginID: pluginID
            )
        }
        record.phase = .stopping
        let summary: ExternalDeactivationSummary
        do {
            summary = try await session.deactivate(
                generation: generation.token, reason: reason
            )
        } catch {
            // 停用失败（如 RPC 超时/断线/插件侧拒绝）：旧代次在途操作
            // 仍须失效收敛，会话强制回收并落回 dormant 后原样抛出，
            // 保证重试停用/卸载可达，不永久卡在 stopping。
            operations.invalidateGeneration(
                generation.token, reason: "外部插件已停用（\(reason.rawValue)）"
            )
            await notifyGenerationInvalidated(
                pluginID: pluginID, reason: "外部插件已停用（\(reason.rawValue)）"
            )
            await session.terminate(gracePeriodMs: deactivateGracePeriodMs)
            record.session = nil
            record.bindings = nil
            record.phase = .dormant
            record.failureMessage = String(describing: error)
            throw error
        }
        // 旧代次全部未终结操作提交 staleGeneration 终态（迟到结果丢弃；
        // 含暂存代次的在途操作由代次失效观察者一并收敛）。
        operations.invalidateGeneration(
            generation.token, reason: "外部插件已停用（\(reason.rawValue)）"
        )
        await notifyGenerationInvalidated(
            pluginID: pluginID, reason: "外部插件已停用（\(reason.rawValue)）"
        )
        await session.terminate(gracePeriodMs: deactivateGracePeriodMs)
        record.session = nil
        record.bindings = nil
        record.phase = .dormant
        return summary
    }

    // MARK: 会话建立与断线

    /// 取当前活跃会话（无会话或已断线返回 nil）。
    public func currentSession(
        for pluginID: PluginID
    ) -> (any ExternalPluginSessionProtocol)? {
        guard let record = records[pluginID] else { return nil }
        return record.session
    }

    /// 建立并挂接入站处理器的会话（已存在则复用）。
    private func ensureSession(
        pluginID: PluginID, record: Record
    ) async throws -> any ExternalPluginSessionProtocol {
        if let session = record.session { return session }
        let session = try await makeSession(pluginID)
        if let settingsInbound {
            await settingsInbound.registerHandlers(on: session)
        }
        await session.setDisconnectHandler { [weak self] reason in
            await self?.handleSessionDisconnect(pluginID: pluginID, reason: reason)
        }
        record.session = session
        return session
    }

    /// 会话断线：清空运行会话与绑定，落回 dormant，并广播断线原因
    /// （命令/服务桥接据此对在途外部操作按副作用类别裁决终态；不提交
    /// staleGeneration，避免把可重算断线误判为代次失效）。
    private func handleSessionDisconnect(pluginID: PluginID, reason: String) {
        guard let record = records[pluginID], record.session != nil else { return }
        record.session = nil
        record.bindings = nil
        if record.phase == .active || record.phase == .starting {
            record.phase = .dormant
            record.failureMessage = "会话断线：\(reason)"
        }
        let sinks = disconnectSinks
        let description = "\(pluginID.rawValue)：\(reason)"
        for sink in sinks {
            Task { await sink(description) }
        }
    }

    // MARK: 健康探测

    /// 健康检查：转发会话健康探测（plugin.health / health.ping；不发起
    /// 网络业务）。探测失败按断线处理：广播断线原因（触发在途操作回收
    /// 裁决）并返回 nil。
    public func healthCheck(pluginID: PluginID) async -> ExternalHealthSnapshot? {
        guard let record = records[pluginID], let session = record.session else {
            return nil
        }
        do {
            return try await session.healthSnapshot()
        } catch {
            handleSessionDisconnect(
                pluginID: pluginID, reason: "健康探测失败：\(error)"
            )
            return nil
        }
    }

    // MARK: 查询

    /// 当前代次（尚无激活尝试为 nil）。
    public func generation(for pluginID: PluginID) -> InstanceGeneration? {
        records[pluginID]?.generation
    }

    /// 当前绑定（仅 active 非空）。
    public func bindings(
        for pluginID: PluginID
    ) -> ExternalActivationBindings? {
        guard let record = records[pluginID], record.phase == .active else { return nil }
        return record.bindings
    }

    /// 运行快照；插件从未被触及返回 nil。
    public func snapshot(for pluginID: PluginID) -> ExternalPluginRuntimeSnapshot? {
        guard let record = records[pluginID] else { return nil }
        return ExternalPluginRuntimeSnapshot(
            pluginID: pluginID,
            phase: record.phase,
            generation: record.generation,
            bindings: record.phase == .active ? record.bindings : nil,
            isEnabled: record.isEnabled,
            isRemoved: record.isRemoved,
            failureMessage: record.failureMessage
        )
    }

    // MARK: 门禁（命令 / 服务路由使用）

    /// 执行门禁：插件未登记 / 已卸载 / 未启用 → invalidState 拒绝
    /// （与原生路由语义一致：disabled / removed 拒绝执行）。
    public func requireExecutable(pluginID: PluginID) throws {
        guard catalog.manifest(for: pluginID) != nil else {
            throw Self.invalidState("插件未在目录登记：\(pluginID.rawValue)", pluginID: pluginID)
        }
        let record = try requireRecord(pluginID)
        if record.isRemoved {
            throw Self.invalidState("插件已卸载，拒绝执行命令", pluginID: pluginID)
        }
        guard record.isEnabled else {
            throw Self.invalidState("插件未启用，拒绝执行命令", pluginID: pluginID)
        }
    }

    // MARK: 内部实现

    /// 读取（或惰性创建）运行记录；插件未在目录登记抛 invalidState。
    private func ensureRecord(_ pluginID: PluginID) throws -> Record {
        if let existing = records[pluginID] { return existing }
        guard catalog.manifest(for: pluginID) != nil else {
            throw Self.invalidState("插件未在目录登记：\(pluginID.rawValue)", pluginID: pluginID)
        }
        let fresh = Record()
        records[pluginID] = fresh
        return fresh
    }

    /// 读取记录（未触及的已登记插件惰性创建初始记录）。
    private func requireRecord(_ pluginID: PluginID) throws -> Record {
        try ensureRecord(pluginID)
    }

    /// 统一 invalidState 错误构造（携带 pluginID 细节）。
    private static func invalidState(
        _ message: String, pluginID: PluginID
    ) -> PluginError {
        PluginError(
            kind: .invalidState,
            message: message,
            details: .object(["pluginID": .string(pluginID.rawValue)])
        )
    }
}
