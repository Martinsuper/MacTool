//
// MultiplexedPluginSessionAdapter.swift
// MacTool 插件平台 · PluginKernel 模块 · External
//
// 单共享 Extension Host 的单插件会话适配器（W1 Track C）：
// - 为单个 PluginID 实现 ExternalPluginSessionProtocol，底层只持有
//   PluginSDK 冻结的 any ExtensionHostTransportClient（本模块不依赖
//   ExtensionTransport 具体实现，跨模块只走冻结协议）；
// - activate 先经监管器登记 pluginToken 权威绑定，再首次 loadPlugin、
//   然后 activatePlugin；deactivate 调 deactivatePlugin 并回收令牌；
//   executeCommand / invokeService / cancelTask / cancelRPC /
//   healthSnapshot 全部转发到 extHost.* 方法；
// - 入站多路复用：本会话只处理绑定 pluginID 匹配的 extHost 入站请求，
//   其余插件的请求以 permissionDenied 让出（由监管器继续尝试其他
//   会话处理器），内部再按协议方法名分发到内核注册的处理器；
// - terminate 只回收本插件令牌与本地状态，绝不关闭共享进程，
//   共享进程的回收由监管器空闲回收或宿主协调 shutdown 负责。

import Foundation
import PluginSDK

/// 多路复用会话的插件描述（清单对齐的不可变输入）。
public struct MultiplexedPluginSessionDescriptor: Sendable {
    /// 插件命名空间 ID。
    public let pluginID: PluginID
    /// 插件版本（清单版本，与 loadPlugin 上报值一致）。
    public let pluginVersion: SemanticVersion
    /// 插件入口相对路径。
    public let entryPath: String
    /// 插件包目录。
    public let packageDir: String
    /// 插件数据目录。
    public let dataDir: String
    /// WebView 根目录（相对路径，可缺省）。
    public let webviewRoot: String?

    public init(
        pluginID: PluginID,
        pluginVersion: SemanticVersion,
        entryPath: String,
        packageDir: String,
        dataDir: String,
        webviewRoot: String? = nil
    ) {
        self.pluginID = pluginID
        self.pluginVersion = pluginVersion
        self.entryPath = entryPath
        self.packageDir = packageDir
        self.dataDir = dataDir
        self.webviewRoot = webviewRoot
    }
}

/// 单插件多路复用会话适配器（actor）。
public actor MultiplexedPluginSessionAdapter: ExternalPluginSessionProtocol {
    /// 本会话唯一定向 SessionID（宿主生成）。
    public let sessionID: SessionID
    /// 本会话绑定的插件描述（清单对齐）。
    public let descriptor: MultiplexedPluginSessionDescriptor

    private let transport: any ExtensionHostTransportClient

    private var pluginToken: String?
    private var activeGeneration: GenerationID?
    private var loadedGeneration: GenerationID?
    private var disconnected = false
    private var terminated = false
    private var multiplexInboundRegistered = false
    private var disconnectHandlerRegistered = false
    /// 内核入站处理器：协议方法名（如 settings.snapshot）→ 处理器。
    private var inboundHandlers: [String: ExternalInboundRequestHandler] = [:]
    private var disconnectHandlers: [@Sendable (String) async -> Void] = []

    /// 公开构造。
    public init(
        sessionID: SessionID,
        descriptor: MultiplexedPluginSessionDescriptor,
        transport: any ExtensionHostTransportClient
    ) {
        self.sessionID = sessionID
        self.descriptor = descriptor
        self.transport = transport
    }

    /// 本会话绑定的插件 ID（便捷读数）。
    public var pluginID: PluginID { descriptor.pluginID }

    // MARK: - ExternalPluginSessionProtocol

    /// 握手：确保共享连接建立，回报与清单对齐的自报摘要。
    public func initialize() async throws -> ExternalHandshakeSummary {
        guard !terminated else {
            throw PluginError.invalidState("插件会话已终止：\(descriptor.pluginID.rawValue)")
        }
        await ensureMultiplexRegistered()
        _ = try await mapped { try await self.transport.ensureConnected() }
        disconnected = false
        return ExternalHandshakeSummary(
            pluginID: descriptor.pluginID,
            pluginVersion: descriptor.pluginVersion,
            protocolVersion: .v1,
            declaredFeatures: [],
            negotiatedLimits: .defaults,
            serviceContracts: []
        )
    }

    /// 激活：登记令牌 → 首次 loadPlugin → activatePlugin。
    public func activate(
        generation: GenerationID, grantedCapabilities: [JSONValue]
    ) async throws -> ExternalActivationBindings {
        try requireUsableSession()
        await ensureMultiplexRegistered()
        _ = try await mapped { try await self.transport.ensureConnected() }
        disconnected = false
        let token = await ensureToken(generation: generation)
        let capabilityStrings = Self.capabilityStrings(from: grantedCapabilities)
        if loadedGeneration != generation {
            let loadParams = ExtHostPluginLoadParams(
                pluginID: descriptor.pluginID,
                pluginVersion: descriptor.pluginVersion,
                entryPath: descriptor.entryPath,
                packageDir: descriptor.packageDir,
                dataDir: descriptor.dataDir,
                pluginToken: token,
                grantedCapabilities: capabilityStrings,
                webviewRoot: descriptor.webviewRoot
            )
            _ = try await mapped { try await self.transport.loadPlugin(loadParams) }
            loadedGeneration = generation
        }
        let result = try await mapped {
            try await self.transport.activatePlugin(
                ExtHostPluginActivateParams(
                    pluginID: self.descriptor.pluginID,
                    generation: generation,
                    pluginToken: token,
                    grantedCapabilities: capabilityStrings
                )
            )
        }
        activeGeneration = generation
        return ExternalActivationBindings(
            generation: result.generation,
            commandIDs: result.commandIDs,
            providerIDs: result.providerIDs
        )
    }

    /// 开发热重载：新代次令牌 → extHost.plugin.reload（不先 deactivate）。
    public func reload(
        generation: GenerationID, grantedCapabilities: [JSONValue]
    ) async throws -> ExternalActivationBindings {
        try requireUsableSession()
        await ensureMultiplexRegistered()
        _ = try await mapped { try await self.transport.ensureConnected() }
        disconnected = false
        let token = await ensureToken(generation: generation)
        let result = try await mapped {
            try await self.transport.reloadPlugin(
                ExtHostPluginReloadParams(
                    pluginID: self.descriptor.pluginID,
                    generation: generation,
                    entryPath: self.descriptor.entryPath,
                    pluginToken: token,
                    grantedCapabilities: Self.capabilityStrings(from: grantedCapabilities)
                )
            )
        }
        activeGeneration = generation
        loadedGeneration = generation
        return ExternalActivationBindings(
            generation: result.generation,
            commandIDs: result.commandIDs,
            providerIDs: result.providerIDs
        )
    }

    /// 优雅停用：deactivatePlugin 后回收本插件令牌并清理本地状态。
    public func deactivate(
        generation: GenerationID, reason: DeactivationReason
    ) async throws -> ExternalDeactivationSummary {
        guard !terminated else {
            throw PluginError.invalidState("插件会话已终止：\(descriptor.pluginID.rawValue)")
        }
        do {
            let result = try await mapped {
                try await self.transport.deactivatePlugin(
                    ExtHostPluginDeactivateParams(
                        pluginID: self.descriptor.pluginID,
                        generation: generation,
                        reason: reason
                    )
                )
            }
            await transport.revokeTokens(for: descriptor.pluginID)
            clearPluginState(generation: generation)
            return ExternalDeactivationSummary(
                generation: result.generation,
                released: result.released,
                residuals: result.residuals.map(\.jsonRepresentation)
            )
        } catch {
            await transport.revokeTokens(for: descriptor.pluginID)
            clearPluginState(generation: generation)
            throw error
        }
    }

    /// 命令执行：转发 extHost.command.execute，传输层请求 ID 登记进追踪盒。
    public func executeCommand(
        _ params: CommandExecuteParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        try requireActiveGeneration(params.context.generation)
        let extParams = ExtHostCommandExecuteParams(
            pluginID: descriptor.pluginID,
            context: params.context,
            commandID: params.commandID,
            input: params.input,
            streams: params.streams
        )
        return try await mapped {
            try await self.transport.executeCommand(extParams) { requestID in
                tracking.record(requestID)
            }
        }
    }

    /// 服务调用：转发 extHost.service.invoke。
    public func invokeService(
        _ params: ServiceInvokeParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        try requireActiveGeneration(params.context.generation)
        let extParams = ExtHostServiceInvokeParams(
            pluginID: descriptor.pluginID, serviceParams: params
        )
        return try await mapped {
            try await self.transport.invokeService(extParams) { requestID in
                tracking.record(requestID)
            }
        }
    }

    /// 协议级取消：转发 extHost.task.cancel。
    public func cancelTask(_ params: TaskCancelParams) async throws -> TaskCancelResult {
        try requireUsableSession()
        return try await mapped {
            try await self.transport.cancelTask(
                ExtHostTaskCancelParams(
                    pluginID: self.descriptor.pluginID,
                    context: params.context,
                    reason: params.reason
                )
            )
        }
    }

    /// 传输层取消：转发 rpc.cancel（尽力而为；监管器接受即视为已送达）。
    public func cancelRPC(
        _ requestID: RequestID, reason: String
    ) async throws -> ExternalRPCCancelOutcome {
        try requireUsableSession()
        _ = try await mapped {
            try await self.transport.cancelRPC(requestID, reason: reason)
        }
        return .cancelled
    }

    /// 健康探测：转发 extHost.plugin.health（断线/终止时直接以断线分类失败）。
    public func healthSnapshot() async throws -> ExternalHealthSnapshot {
        try requireUsableSession()
        let result = try await mapped {
            try await self.transport.healthSnapshot(
                ExtHostPluginHealthParams(pluginID: self.descriptor.pluginID)
            )
        }
        return ExternalHealthSnapshot(
            state: result.state,
            generation: result.generation,
            activeOperations: result.activeOperations,
            resourceCount: result.resourceCount
        )
    }

    /// UI 事件转发（协议外便捷入口）：宿主交互视图事件 → extHost.ui.event。
    public func sendUIEvent(viewSessionID: String, event: InteractiveUIEvent) async throws -> ExtHostUIEventResult {
        try requireUsableSession()
        return try await mapped {
            try await self.transport.sendUIEvent(
                ExtHostUIEventParams(
                    pluginID: self.descriptor.pluginID,
                    viewSessionID: viewSessionID,
                    event: event
                )
            )
        }
    }

    /// 终止回收：仅回收本插件令牌与本地状态，绝不关闭共享进程。
    /// 共享进程在无其他活跃会话时由监管器空闲回收，或由宿主协调 shutdown。
    public func terminate(gracePeriodMs: Int64) async {
        guard !terminated else { return }
        terminated = true
        _ = gracePeriodMs
        await transport.revokeTokens(for: descriptor.pluginID)
        pluginToken = nil
        activeGeneration = nil
        loadedGeneration = nil
        disconnected = true
        inboundHandlers.removeAll()
        disconnectHandlers.removeAll()
    }

    /// 注册入站处理器（按协议方法名，如 settings.snapshot / capability.request）。
    public func setInboundRequestHandler(
        _ method: String, _ handler: ExternalInboundRequestHandler?
    ) async {
        if let handler {
            inboundHandlers[method] = handler
        } else {
            inboundHandlers.removeValue(forKey: method)
        }
        await ensureMultiplexRegistered()
    }

    /// 订阅断线事件（共享进程崩溃/断线时由监管器广播至本会话）。
    public func setDisconnectHandler(
        _ handler: (@Sendable (String) async -> Void)?
    ) async {
        disconnectHandlers = handler.map { [$0] } ?? []
        await ensureMultiplexRegistered()
    }

    // MARK: - 内部：令牌与状态

    /// 确保当前代次持有有效令牌（代次变化时先回收旧令牌再签发新令牌，
    /// 使旧代次令牌立即失效；热重载在途的旧代次入站会被拒绝）。
    private func ensureToken(generation: GenerationID) async -> String {
        if let pluginToken, activeGeneration == generation || loadedGeneration == generation {
            return pluginToken
        }
        await transport.revokeTokens(for: descriptor.pluginID)
        let token = await transport.registerToken(
            pluginID: descriptor.pluginID, generation: generation
        )
        pluginToken = token
        return token
    }

    private func clearPluginState(generation: GenerationID) {
        guard activeGeneration == generation || loadedGeneration == generation else { return }
        pluginToken = nil
        activeGeneration = nil
        loadedGeneration = nil
    }

    private func requireUsableSession() throws {
        if terminated {
            throw PluginError.invalidState(
                "插件会话已终止：\(descriptor.pluginID.rawValue)"
            )
        }
        if disconnected {
            throw ExternalSessionError.disconnected(
                "共享 Extension Host 连接已断开，插件会话不可用：\(descriptor.pluginID.rawValue)"
            )
        }
    }

    private func requireActiveGeneration(_ generation: GenerationID) throws {
        try requireUsableSession()
        guard let activeGeneration else {
            throw PluginError.invalidState(
                "插件尚未激活，拒绝执行：\(descriptor.pluginID.rawValue)"
            )
        }
        guard activeGeneration == generation else {
            throw PluginError.staleGeneration(
                "请求代次 \(generation.rawValue) 与当前激活代次不一致"
            )
        }
    }

    // MARK: - 内部：多路复用入站

    /// 首次使用时向监管器登记断线订阅与四路入站多路复用处理器（只登记一次）。
    private func ensureMultiplexRegistered() async {
        if !disconnectHandlerRegistered {
            disconnectHandlerRegistered = true
            await transport.addDisconnectHandler { [weak self] reason in
                await self?.noteTransportDisconnected(reason: reason)
            }
        }
        guard !multiplexInboundRegistered else { return }
        multiplexInboundRegistered = true
        for method in Self.extHostInboundMethods {
            let capturedMethod = method
            let kernelMethod = Self.kernelMethod(forExtHostMethod: method)
            await transport.setInboundHandler(for: method) { [weak self] binding, payload in
                guard let self else {
                    throw PluginError.dependencyUnavailable("插件会话已释放")
                }
                return try await self.dispatchInbound(
                    binding: binding,
                    extHostMethod: capturedMethod,
                    kernelMethod: kernelMethod,
                    payload: payload
                )
            }
        }
    }

    /// 传输断线：清理本地激活态并广播给内核断线订阅者（不阻塞广播方）。
    private func noteTransportDisconnected(reason: String) {
        disconnected = true
        pluginToken = nil
        activeGeneration = nil
        loadedGeneration = nil
        let handlers = disconnectHandlers
        for handler in handlers {
            Task { await handler(reason) }
        }
    }

    /// 多路复用分发：归属不匹配以 permissionDenied 让出，同插件内按方法名路由。
    private func dispatchInbound(
        binding: ExtensionHostTokenBinding,
        extHostMethod: String,
        kernelMethod: String,
        payload: JSONValue
    ) async throws -> JSONValue {
        guard binding.pluginID == descriptor.pluginID else {
            throw PluginError.permissionDenied(
                "入站请求归属其他插件，拒绝路由到本会话：\(binding.pluginID.rawValue)"
            )
        }
        guard !terminated else {
            throw PluginError.permissionDenied("插件会话已终止：\(descriptor.pluginID.rawValue)")
        }
        guard let handler = inboundHandlers[kernelMethod] ?? inboundHandlers[extHostMethod] else {
            throw PluginError.invalidState("未注册入站处理器：\(kernelMethod)")
        }
        return try await handler(payload)
    }

    /// extHost 入站方法全集。
    static let extHostInboundMethods: [String] = [
        ExtensionHostMethod.inboundCapability.rawValue,
        ExtensionHostMethod.inboundSettingsSnapshot.rawValue,
        ExtensionHostMethod.inboundSettingsUpdate.rawValue,
        ExtensionHostMethod.inboundUIUpdate.rawValue
    ]

    /// extHost 入站方法 → 内核协议方法名。
    static func kernelMethod(forExtHostMethod method: String) -> String {
        switch method {
        case ExtensionHostMethod.inboundCapability.rawValue:
            return ProtocolMethod.capabilityRequest.rawValue
        case ExtensionHostMethod.inboundSettingsSnapshot.rawValue:
            return ProtocolMethod.settingsSnapshot.rawValue
        case ExtensionHostMethod.inboundSettingsUpdate.rawValue:
            return ProtocolMethod.settingsUpdate.rawValue
        case ExtensionHostMethod.inboundUIUpdate.rawValue:
            return "ui.view.update"
        default:
            return method
        }
    }

    /// 内核已批准能力（JSONValue 数组）→ extHost 字符串能力 ID 列表。
    static func capabilityStrings(from values: [JSONValue]) -> [String] {
        values.compactMap { value in
            switch value {
            case .string(let text):
                return text.isEmpty ? nil : text
            case .object(let object):
                if case .string(let capabilityID) = object["capabilityID"], !capabilityID.isEmpty {
                    return capabilityID
                }
                if case .string(let id) = object["id"], !id.isEmpty {
                    return id
                }
                return nil
            default:
                return nil
            }
        }
    }

    // MARK: - 内部：错误映射

    /// 执行传输调用并把底层错误归类（见 mapTransportError）。
    private func mapped<T>(_ block: () async throws -> T) async throws -> T {
        do {
            return try await block()
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    /// 传输错误归类：
    /// - 监管器断线标记 → ExternalSessionError.disconnected；
    /// - 监管器期限标记 → ExternalSessionError.requestTimeout；
    /// - 监管器不可解析标记 → ExternalSessionError.malformedResponse；
    /// - 对端结构化 PluginError → 原样保留（kind 与副作用事实不变）。
    static func mapTransportError(_ error: Error) -> Error {
        if let sessionError = error as? ExternalSessionError {
            return sessionError
        }
        if let pluginError = error as? PluginError {
            if let details = pluginError.details, case .object(let object) = details {
                if case .bool(true)? = object["transportClosed"] {
                    return ExternalSessionError.disconnected(pluginError.message)
                }
                if case .bool(true)? = object["transportTimeout"] {
                    return ExternalSessionError.requestTimeout(pluginError.message)
                }
                if case .bool(true)? = object["malformedResponse"] {
                    return ExternalSessionError.malformedResponse(pluginError.message)
                }
            }
            return pluginError
        }
        if error is CancellationError {
            return PluginError.cancelled("操作已被取消")
        }
        return ExternalSessionError.disconnected("\(error)")
    }
}
