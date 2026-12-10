//
// ExternalPluginProcessEntry.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ProcessEntry
//
// 外部 Swift 插件进程入口运行时（T19；docs/plugin-sdk-protocol.md
// 第 3、7、8、9 节；docs/plugin-development.md 第 3、4、6、8 节）：
// - 经 BidirectionalRPCChannel 在注入的 RPCFrameTransport（或
//   stdin/stdout 文件句柄经 PipeFrameTransport）上运行主循环，
//   直到对端关闭输入端（EOF）或通道关闭，干净停用后返回；
// - plugin.initialize：核对身份/协议版本/必需特性，协商较小额度
//   与特性，仅握手成功后进入等待激活态（Ready）；
// - plugin.activate：MainActor 上新建实例 → register(in:) →
//   commit() → 创建 ProcessPluginScope/ProcessPluginContext →
//   activate(context:)；任一步失败立即回滚暂存绑定、调用
//   deactivate(.activationFailed)、关闭作用域（回收令牌/任务），
//   回传结构化错误并保持未激活态，绝不留下半残激活绑定；
// - 业务分派：未激活（或已停用）时 command.execute/service.invoke
//   一律以 PluginError(kind: .invalidState) 拒绝且绝不进入 Handler；
//   激活后按操作上下文与当前代次校验会话/代次，校验输入输出
//   schema 后调用类型擦除绑定；task.cancel 置位操作取消标记，
//   rpc.cancel 由通道取消在途分发任务，两者均协作取消 Handler；
// - plugin.deactivate：取消全部活跃操作、调用 deactivate(reason:)、
//   关闭作用域并返回含残留摘要的停用结果；stdin EOF 触发同等
//   优雅停用（reason: .shutdown）后干净退出；
// - stdout 零日志：本文件及 ProcessEntry 全部文件只经注入的
//   logHandler（默认 stderr）输出诊断，绝不向 stdout 写非帧文本。
//

import Foundation
import PluginSDK

// MARK: - EOF 信号传输包装

/// 传输包装：读到 EOF（或被关闭）时唤醒 run() 等待者。
/// 通道仍只依赖 RPCFrameTransport 协议；包装不改变字节语义。
final class EOFSignallingTransport: RPCFrameTransport, @unchecked Sendable {
    private let underlying: any RPCFrameTransport
    private let lock = NSLock()
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(underlying: any RPCFrameTransport) {
        self.underlying = underlying
    }

    func read() async throws -> Data? {
        let data = try await underlying.read()
        if data == nil { signalEOF() }
        return data
    }

    func write(_ data: Data) async throws {
        try await underlying.write(data)
    }

    func close() async {
        signalEOF()
        await underlying.close()
    }

    /// 等待 EOF/关闭信号；等待任务被取消时立即返回。
    func waitUntilEOF() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if signalled || Task.isCancelled {
                    signalled = true
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(continuation)
                lock.unlock()
            }
        } onCancel: { [weak self] in
            self?.signalEOF()
        }
    }

    private func signalEOF() {
        lock.lock()
        guard !signalled else {
            lock.unlock()
            return
        }
        signalled = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume() }
    }
}

// MARK: - 进程入口

/// 外部插件进程入口：装配描述、实例工厂与双向 RPC 通道，
/// 按冻结协议完成握手、激活、业务分派、取消、停用与 EOF 退出。
public actor ExternalPluginProcessEntry {
    /// 诊断日志处理器（@Sendable 同步回调；默认写 stderr，绝不进 stdout）。
    public typealias LogHandler = @Sendable (String) -> Void

    /// 入口阶段（与协议第 7 节连接状态机对应运行态）。
    enum Phase: Sendable {
        case connected
        case ready
        case activating
        case active
        case stopping
        case closed
    }

    /// 静态描述。
    public let descriptor: ExternalPluginDescriptor

    let channel: BidirectionalRPCChannel
    private let transport: EOFSignallingTransport
    private let makeInstance: ExternalPluginInstanceFactory
    private let logHandler: LogHandler

    var phase: Phase = .connected
    private var didStart = false

    // 握手结果（Ready 起有效）。
    private var sessionID: SessionID?
    private var negotiatedLimits: NegotiationLimits?
    private var negotiatedFeatures: [String] = []

    // 激活中暂存（deactivate-during-activating 可见）。
    private var activatingRuntime: RuntimeIdentity?
    private var activatingInstance: ExternalPluginInstance?
    private var activatingScope: ProcessPluginScope?
    private var activationStopRequested = false
    private var activationCleanupDone = false

    // 活跃代次（Active 起有效）。
    var activeRuntime: RuntimeIdentity?
    private var activePlugin: (any NativePlugin)?
    private var activeScope: ProcessPluginScope?
    var activeBindings: ProcessCommittedBindings?
    private var lastStoppedGeneration: GenerationID?

    // 活跃/已完成操作（取消与 alreadyFinished 判定）。
    var activeOperations: [OperationID: ProcessOperationContext] = [:]
    var finishedOperationIDs: Set<OperationID> = []

    /// 以注入传输构造（内存管道 / Pipe 交叉对等端点均可）。
    public init(
        descriptor: ExternalPluginDescriptor,
        transport: any RPCFrameTransport,
        makeInstance: @escaping ExternalPluginInstanceFactory,
        limits: RPCLimits = .standard,
        controlPolicy: RPCControlPolicy = .standard,
        clock: (any RPCClock)? = nil,
        logHandler: LogHandler? = nil
    ) {
        self.descriptor = descriptor
        let wrapped = EOFSignallingTransport(underlying: transport)
        self.transport = wrapped
        self.channel = BidirectionalRPCChannel(
            identifier: "plugin-process-entry",
            transport: wrapped,
            limits: limits,
            controlPolicy: controlPolicy,
            clock: clock
        )
        self.makeInstance = makeInstance
        self.logHandler = logHandler ?? Self.defaultStderrLog
    }

    /// 以标准输入/输出文件句柄构造（真实子进程入口形态）。
    public init(
        descriptor: ExternalPluginDescriptor,
        inputHandle: FileHandle,
        outputHandle: FileHandle,
        makeInstance: @escaping ExternalPluginInstanceFactory,
        limits: RPCLimits = .standard,
        controlPolicy: RPCControlPolicy = .standard,
        clock: (any RPCClock)? = nil,
        logHandler: LogHandler? = nil
    ) {
        self.descriptor = descriptor
        let pipeTransport = PipeFrameTransport(
            readHandle: inputHandle, writeHandle: outputHandle
        )
        let wrapped = EOFSignallingTransport(underlying: pipeTransport)
        self.transport = wrapped
        self.channel = BidirectionalRPCChannel(
            identifier: "plugin-process-entry",
            transport: wrapped,
            limits: limits,
            controlPolicy: controlPolicy,
            clock: clock
        )
        self.makeInstance = makeInstance
        self.logHandler = logHandler ?? Self.defaultStderrLog
    }

    /// 默认诊断输出：stderr（stdout 只允许 Content-Length 帧）。
    private static let defaultStderrLog: LogHandler = { message in
        try? FileHandle.standardError.write(
            contentsOf: Data((message + "\n").utf8)
        )
    }

    private func log(_ message: String) {
        logHandler(message)
    }

    // MARK: 主循环

    /// 运行主循环：注册协议处理器、启动通道，等待对端 EOF/关闭，
    /// 触发优雅停用清理后干净返回（不阻塞进程退出）。
    public func run() async {
        guard !didStart else { return }
        didStart = true
        await registerHandlers()
        await channel.start()
        log("external plugin process entry started: \(descriptor.identity)")
        await transport.waitUntilEOF()
        await shutdownAfterEOF()
        log("external plugin process entry stopped: \(descriptor.identity)")
    }

    /// 标准输入/输出便捷运行（真实外部插件 main 的单行入口）。
    public static func runStandardIO(
        descriptor: ExternalPluginDescriptor,
        makeInstance: @escaping ExternalPluginInstanceFactory
    ) async {
        let entry = ExternalPluginProcessEntry(
            descriptor: descriptor,
            inputHandle: .standardInput,
            outputHandle: .standardOutput,
            makeInstance: makeInstance
        )
        await entry.run()
    }

    /// 主动关闭通道（run() 随之完成停用清理并返回）。
    public func close() async {
        await channel.close()
    }

    /// 是否已进入等待激活/运行态（握手完成诊断）。
    public var isInitialized: Bool { sessionID != nil }

    /// 当前阶段诊断名（ready/activating/active/stopping/connected/closed）。
    public var phaseName: String {
        switch phase {
        case .connected: return "connected"
        case .ready: return "ready"
        case .activating: return "activating"
        case .active: return "active"
        case .stopping: return "stopping"
        case .closed: return "closed"
        }
    }

    private func shutdownAfterEOF() async {
        if phase == .active, let runtime = activeRuntime {
            _ = await performActiveDeactivate(
                runtime: runtime, reason: .shutdown
            )
        } else if phase == .activating {
            activationStopRequested = true
            if let runtime = activatingRuntime {
                _ = await cleanupActivatingGeneration(runtime: runtime, reason: .shutdown)
            }
        }
        if phase != .closed {
            phase = .closed
        }
        await channel.close()
    }

    // MARK: 处理器注册

    private func registerHandlers() async {
        // 握手与生命周期（控制方法）。
        await channel.setRequestHandler(ProtocolMethod.pluginInitialize.rawValue) { [weak self] request in
            guard let self else { throw Self.channelGoneFailure }
            return try await self.handleInitialize(request)
        }
        await channel.setRequestHandler(ProtocolMethod.pluginActivate.rawValue) { [weak self] request in
            guard let self else { throw Self.channelGoneFailure }
            return try await self.handleActivate(request)
        }
        await channel.setRequestHandler(ProtocolMethod.pluginDeactivate.rawValue) { [weak self] request in
            guard let self else { throw Self.channelGoneFailure }
            return try await self.handleDeactivate(request)
        }
        await channel.setRequestHandler(ProtocolMethod.pluginHealth.rawValue) { [weak self] request in
            guard let self else { throw Self.channelGoneFailure }
            return try await self.handleHealth(request)
        }
        await channel.setRequestHandler(ProtocolMethod.taskCancel.rawValue) { [weak self] request in
            guard let self else { throw Self.channelGoneFailure }
            return try await self.handleTaskCancel(request)
        }
        // 业务方法（激活后分派；未激活时 handler 内结构化拒绝）。
        await channel.setRequestHandler(ProtocolMethod.commandExecute.rawValue) { [weak self] request in
            guard let self else { throw Self.channelGoneFailure }
            return try await self.handleCommandExecute(request)
        }
        await channel.setRequestHandler(ProtocolMethod.serviceInvoke.rawValue) { [weak self] request in
            guard let self else { throw Self.channelGoneFailure }
            return try await self.handleServiceInvoke(request)
        }
    }

    /// 通道已随入口销毁时的结构化失败（弱引用处理器兜底）。
    private static var channelGoneFailure: RPCRequestFailure {
        ProcessRPCErrorConversion.standardFailure(
            .internalError, message: "进程入口已关闭"
        )
    }

    // MARK: plugin.initialize

    private func handleInitialize(_ request: JSONRPCRequest) async throws -> JSONValue {
        let params: InitializeParams
        do {
            params = try InitializeParams(json: request.params, path: .root)
        } catch {
            throw ProcessRPCErrorConversion.rpcFailure(from: error)
        }
        guard phase == .connected else {
            throw ProcessRPCErrorConversion.invalidStateFailure(
                "plugin.initialize 只能在连接建立后调用一次（当前：\(phaseName)）"
            )
        }
        guard params.pluginID == descriptor.identity.pluginID else {
            throw ProcessRPCErrorConversion.invalidStateFailure(
                "初始化目标插件不符：期望 \(descriptor.identity.pluginID.rawValue)，"
                    + "实际 \(params.pluginID.rawValue)"
            )
        }
        // 协议版本协商：共同版本中最大的主版本。
        let commonVersions = descriptor.supportedProtocolVersions.filter {
            params.protocolVersions.contains($0)
        }
        guard let selectedVersion = commonVersions.max() else {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: PluginError.invalidState(
                    "无共同协议版本（宿主：\(params.protocolVersions.map(\.major))，"
                        + "插件：\(descriptor.supportedProtocolVersions.map(\.major))）"
                )
            )
        }
        // 必需特性必须全部支持，缺失则拒绝（不默默忽略）。
        let missingRequired = params.requiredFeatures.filter {
            !descriptor.supportedFeatures.contains($0)
        }
        guard missingRequired.isEmpty else {
            throw ProcessRPCErrorConversion.rpcFailure(
                from: PluginError.invalidState(
                    "缺少必需特性：\(missingRequired.joined(separator: ", "))"
                )
            )
        }
        var features: [String] = []
        for feature in params.requiredFeatures + params.optionalFeatures
            where descriptor.supportedFeatures.contains(feature) {
            if !features.contains(feature) { features.append(feature) }
        }
        let limits = descriptor.limits.negotiated(with: params.limits)

        sessionID = params.sessionID
        negotiatedLimits = limits
        negotiatedFeatures = features
        phase = .ready

        let serviceContracts = descriptor.serviceContracts.isEmpty
            ? descriptor.declaredServices.map { declared -> JSONValue in
                .object([
                    "providerID": .string(declared.providerID.rawValue),
                    "contractID": .string(declared.contractID.rawValue),
                    "contractVersion": .string(declared.contractVersion.description),
                    "methodID": declared.methodID.map { .string($0.rawValue) } ?? .null
                ])
            }
            : descriptor.serviceContracts

        return .object([
            "pluginID": .string(descriptor.identity.pluginID.rawValue),
            "pluginVersion": .string(descriptor.identity.pluginVersion.description),
            "protocolVersion": .number(.int(Int64(selectedVersion.major))),
            "features": .array(features.map { .string($0) }),
            "limits": limits.jsonRepresentation,
            "serviceContracts": .array(serviceContracts)
        ])
    }

    // MARK: plugin.activate

    private func handleActivate(_ request: JSONRPCRequest) async throws -> JSONValue {
        let params: ActivateParams
        do {
            params = try ActivateParams(json: request.params, path: .root)
        } catch {
            throw ProcessRPCErrorConversion.rpcFailure(from: error)
        }
        guard let initializedSession = sessionID else {
            throw ProcessRPCErrorConversion.invalidStateFailure(
                "尚未完成 plugin.initialize，拒绝激活"
            )
        }
        guard params.sessionID == initializedSession else {
            throw ProcessRPCErrorConversion.invalidStateFailure(
                "激活会话不符（期望 \(initializedSession.rawValue)，实际 \(params.sessionID.rawValue)）"
            )
        }
        let runtime = RuntimeIdentity(
            sessionID: params.sessionID, generation: params.generation
        )
        if phase == .active, activeRuntime == runtime,
            let bindings = activeBindings {
            // 同一代次重复激活：幂等返回已绑定清单。
            return Self.activateResultJSON(runtime: runtime, bindings: bindings)
        }
        guard phase == .ready else {
            throw ProcessRPCErrorConversion.invalidStateFailure(
                "当前状态 \(phaseName) 不允许激活"
            )
        }

        phase = .activating
        activatingRuntime = runtime
        activationStopRequested = false
        activationCleanupDone = false
        let scope = ProcessPluginScope()
        activatingScope = scope
        let registrar = await MainActor.run {
            ProcessStagingRegistrar(descriptor: descriptor)
        }
        var instance: ExternalPluginInstance?

        do {
            let created = try await makeInstance()
            instance = created
            activatingInstance = created
            if activationStopRequested {
                throw PluginError.cancelled(
                    "激活已被停用意图取消", operationID: nil
                )
            }
            try await MainActor.run {
                try created.module.register(in: registrar)
            }
            let bindings = try await MainActor.run {
                try registrar.commit()
            }
            if activationStopRequested {
                throw PluginError.cancelled(
                    "激活已被停用意图取消", operationID: nil
                )
            }
            let context = ProcessPluginContext.make(
                identity: descriptor.identity,
                runtime: runtime,
                channel: channel,
                scope: scope
            )
            try await created.plugin.activate(context: context)
            if activationStopRequested || phase != .activating
                || activatingRuntime != runtime {
                throw PluginError.cancelled(
                    "激活已被停用意图取消", operationID: nil
                )
            }
            activeRuntime = runtime
            activePlugin = created.plugin
            activeScope = scope
            activeBindings = bindings
            activatingRuntime = nil
            activatingInstance = nil
            activatingScope = nil
            activationStopRequested = false
            phase = .active
            log("plugin activated: \(runtime)")
            return Self.activateResultJSON(runtime: runtime, bindings: bindings)
        } catch {
            // 部分激活失败回滚：撤销暂存绑定 → deactivate(.activationFailed)
            // → 关闭作用域（回收令牌/任务）→ 回到未激活态 Ready。
            await MainActor.run { registrar.rollback() }
            if !activationCleanupDone {
                if let instance {
                    await instance.plugin.deactivate(reason: .activationFailed)
                }
                _ = await scope.closeWithReport()
            }
            if phase == .activating {
                phase = .ready
            }
            activatingRuntime = nil
            activatingInstance = nil
            activatingScope = nil
            activationStopRequested = false
            activationCleanupDone = false
            throw ProcessRPCErrorConversion.rpcFailure(from: error)
        }
    }

    private static func activateResultJSON(
        runtime: RuntimeIdentity, bindings: ProcessCommittedBindings
    ) -> JSONValue {
        .object([
            "generation": .string(runtime.generation.rawValue),
            "commandIDs": .array(bindings.commandIDs.map { .string($0.rawValue) }),
            "providerIDs": .array(bindings.providerIDs.map { .string($0.rawValue) })
        ])
    }

    // MARK: plugin.deactivate

    private func handleDeactivate(_ request: JSONRPCRequest) async throws -> JSONValue {
        let params: DeactivateParams
        do {
            params = try DeactivateParams(json: request.params, path: .root)
        } catch {
            throw ProcessRPCErrorConversion.rpcFailure(from: error)
        }
        guard let initializedSession = sessionID,
            params.sessionID == initializedSession else {
            throw ProcessRPCErrorConversion.invalidStateFailure(
                "停用会话不符或尚未初始化"
            )
        }

        if phase == .active, let runtime = activeRuntime {
            guard runtime.generation == params.generation else {
                throw ProcessRPCErrorConversion.staleGenerationFailure(
                    "停用代次与活跃代次不符（活跃：\(runtime.generation.rawValue)）"
                )
            }
            let result = await performActiveDeactivate(
                runtime: runtime, reason: params.reason
            )
            return result
        }

        if phase == .activating, activatingRuntime?.generation == params.generation,
            let runtime = activatingRuntime {
            activationStopRequested = true
            let result = await cleanupActivatingGeneration(
                runtime: runtime, reason: params.reason
            )
            return result
        }

        if phase == .ready, lastStoppedGeneration == params.generation {
            // 最近已停止代次的重复停用：幂等返回已释放。
            return .object([
                "generation": .string(params.generation.rawValue),
                "released": .bool(true),
                "residuals": .array([])
            ])
        }

        throw ProcessRPCErrorConversion.invalidStateFailure(
            "当前状态 \(phaseName) 不允许停用该代次"
        )
    }

    /// 活跃代次停用：取消全部操作 → deactivate(reason:) → 关闭作用域。
    private func performActiveDeactivate(
        runtime: RuntimeIdentity, reason: DeactivationReason
    ) async -> JSONValue {
        phase = .stopping
        let operations = Array(activeOperations.values)
        for operation in operations { operation.cancel() }
        if let plugin = activePlugin {
            await plugin.deactivate(reason: reason)
        }
        var residuals: [ResourceResidualSummary] = []
        if let scope = activeScope {
            let report = await scope.closeWithReport()
            residuals = report.residuals
        }
        activeRuntime = nil
        activePlugin = nil
        activeScope = nil
        activeBindings = nil
        lastStoppedGeneration = runtime.generation
        if phase == .stopping {
            phase = .ready
        }
        log("plugin deactivated: \(runtime) reason=\(reason.rawValue) residuals=\(residuals.count)")
        return .object([
            "generation": .string(runtime.generation.rawValue),
            "released": .bool(residuals.isEmpty),
            "residuals": .array(residuals.map(\.jsonRepresentation))
        ])
    }

    /// 激活中代次清理：记录停止意图后由 deactivate 路径执行回收；
    /// 正在进行的激活在恢复后发现 stopRequested 即以 cancelled 失败
    /// 且不重复清理（activationCleanupDone 标记）。
    private func cleanupActivatingGeneration(
        runtime: RuntimeIdentity, reason: DeactivationReason
    ) async -> JSONValue {
        if let plugin = activatingInstance?.plugin {
            await plugin.deactivate(reason: reason)
        }
        var residuals: [ResourceResidualSummary] = []
        if let scope = activatingScope {
            let report = await scope.closeWithReport()
            residuals = report.residuals
        }
        activationCleanupDone = true
        activatingRuntime = nil
        activatingInstance = nil
        activatingScope = nil
        lastStoppedGeneration = runtime.generation
        if phase == .activating {
            phase = .ready
        }
        return .object([
            "generation": .string(runtime.generation.rawValue),
            "released": .bool(residuals.isEmpty),
            "residuals": .array(residuals.map(\.jsonRepresentation))
        ])
    }

    // MARK: plugin.health

    private func handleHealth(_ request: JSONRPCRequest) async throws -> JSONValue {
        let params: HealthParams
        do {
            params = try HealthParams(json: request.params, path: .root)
        } catch {
            throw ProcessRPCErrorConversion.rpcFailure(from: error)
        }
        guard let initializedSession = sessionID,
            params.sessionID == initializedSession else {
            throw ProcessRPCErrorConversion.invalidStateFailure(
                "健康探测会话不符或尚未初始化"
            )
        }
        let state: HealthState
        let generation: GenerationID?
        switch phase {
        case .connected, .closed:
            throw ProcessRPCErrorConversion.invalidStateFailure(
                "当前状态 \(phaseName) 不提供健康快照"
            )
        case .ready:
            state = .ready
            generation = nil
        case .activating:
            state = .activating
            generation = activatingRuntime?.generation
        case .active:
            state = .active
            generation = activeRuntime?.generation
        case .stopping:
            state = .stopping
            generation = activeRuntime?.generation
        }
        var resourceCount: Int64 = 0
        if let scope = activeScope ?? activatingScope {
            let tokens = await scope.trackedTokenCount
            let tasks = await scope.activeTaskCount
            resourceCount = Int64(tokens + tasks)
        }
        var object: [String: JSONValue] = [
            "state": .string(state.rawValue),
            "activeOperations": .number(.int(Int64(activeOperations.count))),
            "resourceCount": .number(.int(resourceCount))
        ]
        if let generation { object["generation"] = .string(generation.rawValue) }
        return .object(object)
    }

    // MARK: task.cancel

    private func handleTaskCancel(_ request: JSONRPCRequest) async throws -> JSONValue {
        let params: TaskCancelParams
        do {
            params = try TaskCancelParams(json: request.params, path: .root)
        } catch {
            throw ProcessRPCErrorConversion.rpcFailure(from: error)
        }
        let operationID = params.context.operationID
        let ack: CancellationAck
        if let operationContext = activeOperations[operationID] {
            if let runtime = activeRuntime,
                params.context.sessionID != runtime.sessionID
                    || params.context.generation != runtime.generation {
                throw ProcessRPCErrorConversion.staleGenerationFailure(
                    "取消上下文代次与活跃代次不符",
                    operationID: operationID
                )
            }
            operationContext.cancel()
            ack = .accepted
        } else if finishedOperationIDs.contains(operationID) {
            ack = .alreadyFinished
        } else {
            ack = .notFound
        }
        return .object([
            "operationID": .string(operationID.rawValue),
            "ack": .string(ack.rawValue)
        ])
    }
}
