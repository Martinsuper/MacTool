//
// SharedExtensionHostSupervisor.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ExtensionHost
//
// 单共享 Node Extension Host 的宿主侧监管器（W1 Track C）：
// - 实现 PluginSDK 冻结的 ExtensionHostTransportClient：懒启动单个
//   常驻 Node 子进程（FoundationProcessLauncher 直接启动，绝不经
//   shell），经 BidirectionalRPCChannel 完成 extHost.initialize 握手；
// - pluginToken 权威映射表：transport 只认本表签发的令牌，宿主通过
//   令牌还原 (pluginID, generation)，绝不采信插件自报身份；
// - 入站路由（capability / settingsSnapshot / settingsUpdate /
//   uiUpdate）：先按 pluginToken 核验绑定，再按绑定插件逐个尝试已
//   注册处理器；未知/失效 token 直接以 permissionDenied 拒绝；
// - 进程异常退出或传输断线统一广播断线并清理连接态，下次调用按需
//   重建共享进程；无活跃插件持续空闲超过配置时长时自动回收进程。
//
// 并发模型：actor 隔离全部可变状态；连接建立用单飞任务合并并发
// ensureConnected，杜绝重复拉起进程；请求 ID 由本类型镜像通道的
// 单调序列向调用方回报（通道层未提供出站请求 ID 出口，镜像计数
// 的前提是本监管器为该连接的唯一出站方，本实现即按此约束运行）。

import Darwin
import Foundation
import PluginSDK

/// 单共享 Extension Host 监管器（actor）。
public actor SharedExtensionHostSupervisor: ExtensionHostTransportClient {
    /// 监管配置：节点定位、宿主脚本、会话标识与空闲回收策略。
    public struct Configuration: Sendable {
        /// 显式指定的 Node 可执行文件（最高优先级；nil 时运行时定位）。
        public let nodeExecutableURL: URL?
        /// 注入的 bundled Node 路径（次于显式 URL；经 NodeRuntimeLocator）。
        public let bundledNodePath: String?
        /// Extension Host 入口脚本路径（以 argv 直传 node，绝不经 shell）。
        public let hostScriptPath: String
        /// 本次宿主会话标识（extHost.initialize 携带）。
        public let hostSessionID: SessionID
        /// 空闲无活跃插件后回收进程的秒数（≤ 0 表示禁用空闲回收）。
        public let idleTimeoutSeconds: TimeInterval
        /// 出站请求期限毫秒数（默认 ProtocolDeadlines.commandMs）。
        public let requestTimeoutMilliseconds: Int64
        /// 额外注入 Extension Host 子进程的环境变量（空表示沿用最小环境）。
        public let additionalEnvironment: [String: String]

        public init(
            nodeExecutableURL: URL? = nil,
            bundledNodePath: String? = nil,
            hostScriptPath: String,
            hostSessionID: SessionID,
            idleTimeoutSeconds: TimeInterval = 60,
            requestTimeoutMilliseconds: Int64 = ProtocolDeadlines.commandMs,
            additionalEnvironment: [String: String] = [:]
        ) {
            self.nodeExecutableURL = nodeExecutableURL
            self.bundledNodePath = bundledNodePath
            self.hostScriptPath = hostScriptPath
            self.hostSessionID = hostSessionID
            self.idleTimeoutSeconds = idleTimeoutSeconds
            self.requestTimeoutMilliseconds = requestTimeoutMilliseconds
            self.additionalEnvironment = additionalEnvironment
        }
    }

    /// 入站方法全集（extHost.inbound.*）。
    static let inboundMethods: [String] = [
        ExtensionHostMethod.inboundCapability.rawValue,
        ExtensionHostMethod.inboundSettingsSnapshot.rawValue,
        ExtensionHostMethod.inboundSettingsUpdate.rawValue,
        ExtensionHostMethod.inboundUIUpdate.rawValue
    ]

    private let configuration: Configuration
    private let launcher: any ExternalProcessLauncher
    /// stderr 有界缓冲（强引用保持 sink 目标存活至进程回收）。
    private let stderrBuffer: BoundedStderrBuffer

    // 连接态（同一时刻至多一个共享进程）
    private var channel: BidirectionalRPCChannel?
    private var processHandle: (any ExternalProcessHandle)?
    private var initializeResult: ExtHostInitializeResult?
    private var pendingConnection: (id: UUID, task: Task<ExtHostInitializeResult, Error>)?
    private var exitMonitorTask: Task<Void, Never>?
    private var connectionEpoch: UInt64 = 0
    private var intentionalTeardown = false
    /// 镜像通道单调请求序号（按连接重置；initialize 为 req-1）。
    private var requestSequence = 0

    // 令牌权威表与处理器注册表
    private var tokenBindings: [String: ExtensionHostTokenBinding] = [:]
    private var inboundHandlers: [String: [ExtensionHostInboundHandler]] = [:]
    private var disconnectHandlers: [@Sendable (String) async -> Void] = []

    // 空闲回收
    private var idleTask: Task<Void, Never>?

    /// 公开构造。
    public init(
        configuration: Configuration,
        launcher: any ExternalProcessLauncher = FoundationProcessLauncher()
    ) throws {
        self.configuration = configuration
        self.launcher = launcher
        self.stderrBuffer = try BoundedStderrBuffer(
            byteLimit: ExternalProcessSpec.defaultStderrLimitBytes
        )
    }

    /// 便捷构造（节点定位参数直传）。
    public init(
        nodeExecutableURL: URL? = nil,
        bundledNodePath: String? = nil,
        hostScriptPath: String,
        hostSessionID: SessionID,
        idleTimeoutSeconds: TimeInterval = 60,
        additionalEnvironment: [String: String] = [:],
        launcher: any ExternalProcessLauncher = FoundationProcessLauncher()
    ) throws {
        try self.init(
            configuration: Configuration(
                nodeExecutableURL: nodeExecutableURL,
                bundledNodePath: bundledNodePath,
                hostScriptPath: hostScriptPath,
                hostSessionID: hostSessionID,
                idleTimeoutSeconds: idleTimeoutSeconds,
                additionalEnvironment: additionalEnvironment
            ),
            launcher: launcher
        )
    }

    // MARK: - 诊断

    /// 是否持有已握手的连接。
    public var hasActiveConnection: Bool {
        channel != nil && initializeResult != nil
    }

    /// 当前权威令牌数。
    public var registeredTokenCount: Int { tokenBindings.count }

    /// 当前持有有效令牌的插件 ID（排序）。
    public var activePluginIDs: [PluginID] {
        Array(Set(tokenBindings.values.map(\.pluginID))).sorted { $0.rawValue < $1.rawValue }
    }

    // MARK: - 连接管理

    /// 确保共享进程已启动并握手（懒启动；并发调用合并为一次连接）。
    public func ensureConnected() async throws -> ExtHostInitializeResult {
        if let initializeResult, let channel, !(await channel.isClosed) {
            touchActivity()
            return initializeResult
        }
        if let pending = pendingConnection {
            do {
                return try await pending.task.value
            } catch {
                clearPendingConnection(id: pending.id)
                throw error
            }
        }
        let connectionID = UUID()
        let task = Task { [weak self] () async throws -> ExtHostInitializeResult in
            guard let self else {
                throw PluginError.dependencyUnavailable("Extension Host 监管器已释放")
            }
            return try await self.performConnect(id: connectionID)
        }
        pendingConnection = (id: connectionID, task: task)
        do {
            return try await task.value
        } catch {
            clearPendingConnection(id: connectionID)
            throw error
        }
    }

    /// 关闭共享进程（宿主级；幂等）。先等宽限期，再升级 SIGTERM/SIGKILL 收割。
    public func shutdown(gracePeriodMs: Int64) async {
        intentionalTeardown = true
        idleTask?.cancel()
        idleTask = nil
        exitMonitorTask?.cancel()
        exitMonitorTask = nil
        let oldChannel = channel
        let oldHandle = processHandle
        clearConnectionState()
        if let oldChannel {
            await oldChannel.close()
        }
        guard let oldHandle, oldHandle.isRunning else { return }
        _ = oldHandle.sendSignal(SIGTERM)
        let deadline = Date().addingTimeInterval(Double(max(gracePeriodMs, 1)) / 1000)
        while oldHandle.isRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if oldHandle.isRunning {
            _ = oldHandle.sendSignal(SIGKILL)
        }
        _ = await oldHandle.waitUntilExit()
    }

    private func clearPendingConnection(id: UUID) {
        guard pendingConnection?.id == id else { return }
        pendingConnection = nil
    }

    private func clearConnectionState() {
        channel = nil
        processHandle = nil
        initializeResult = nil
        pendingConnection = nil
        requestSequence = 0
        connectionEpoch &+= 1
        tokenBindings.removeAll()
    }

    /// 实际连接流程：定位 Node → 直接启动 → 建通道 → extHost.initialize。
    private func performConnect(id: UUID) async throws -> ExtHostInitializeResult {
        intentionalTeardown = false
        connectionEpoch &+= 1
        let epoch = connectionEpoch
        requestSequence = 0
        guard let nodeURL = resolveNodeURL() else {
            clearPendingConnection(id: id)
            throw PluginError.dependencyUnavailable(
                "未找到可用的 Node.js 可执行文件（bundled / MACTOOL_NODE_BIN / well-known 路径均不可用）"
            )
        }
        let spec: ExternalProcessSpec
        do {
            let environment: [String: String]? = configuration.additionalEnvironment.isEmpty ? nil : {
                var merged = ExternalProcessSpec.makeMinimalEnvironment()
                for (key, value) in configuration.additionalEnvironment where !key.isEmpty { merged[key] = value }
                return merged
            }()
            spec = try ExternalProcessSpec(
                executableURL: nodeURL,
                arguments: [configuration.hostScriptPath],
                environment: environment
            )
        } catch {
            clearPendingConnection(id: id)
            throw ExtensionHostErrorMapping.pluginError(from: error, method: ExtensionHostMethod.initialize.rawValue)
        }
        let launch: ExternalProcessLaunch
        do {
            let buffer = stderrBuffer
            launch = try await launcher.launch(spec, stderrSink: { data in buffer.append(data) })
        } catch {
            clearPendingConnection(id: id)
            throw ExtensionHostErrorMapping.pluginError(from: error, method: ExtensionHostMethod.initialize.rawValue)
        }
        guard epoch == connectionEpoch, !intentionalTeardown else {
            _ = launch.handle.sendSignal(SIGKILL)
            clearPendingConnection(id: id)
            throw PluginError.dependencyUnavailable("Extension Host 连接已被关闭")
        }
        processHandle = launch.handle
        let disconnectTransport = ExtensionHostDisconnectTransport(
            underlying: launch.transport
        ) { [weak self] reason in
            Task { await self?.handleConnectionLost(reason: reason, epoch: epoch) }
        }
        let establishedChannel = BidirectionalRPCChannel(
            identifier: "ext-host-\(configuration.hostSessionID.rawValue)",
            transport: disconnectTransport,
            limits: .standard,
            controlPolicy: .standard
        )
        channel = establishedChannel
        let handle = launch.handle
        exitMonitorTask = Task { [weak self] in
            let status = await handle.waitUntilExit()
            guard let self else { return }
            await self.handleConnectionLost(
                reason: "Extension Host 进程退出（status=\(status)）", epoch: epoch
            )
        }
        for method in Self.inboundMethods {
            await establishedChannel.setRequestHandler(method) { [weak self] request in
                guard let self else {
                    throw PluginError.dependencyUnavailable("Extension Host 监管器已释放")
                }
                return try await self.dispatchInbound(method: method, request: request)
            }
        }
        await establishedChannel.start()
        do {
            requestSequence += 1
            let params = ExtHostInitializeParams(
                hostSessionID: configuration.hostSessionID, protocolVersion: 1
            )
            let resultJSON = try await establishedChannel.call(
                method: ExtensionHostMethod.initialize.rawValue,
                params: params.jsonRepresentation,
                lane: .control,
                timeoutMilliseconds: ProtocolDeadlines.initializeMs
            )
            let parsed: ExtHostInitializeResult
            do {
                parsed = try ExtHostInitializeResult(json: resultJSON, path: .root)
            } catch {
                throw ExtensionHostErrorMapping.malformedError(
                    method: ExtensionHostMethod.initialize.rawValue, detail: "\(error)"
                )
            }
            guard parsed.protocolVersion == 1 else {
                throw PluginError.invalidState(
                    "Extension Host 协议版本不匹配：\(parsed.protocolVersion)"
                )
            }
            guard epoch == connectionEpoch, !intentionalTeardown else {
                throw PluginError.dependencyUnavailable("Extension Host 连接已被关闭")
            }
            initializeResult = parsed
            clearPendingConnection(id: id)
            touchActivity()
            return parsed
        } catch {
            await failConnection(epoch: epoch)
            clearPendingConnection(id: id)
            throw error
        }
    }

    /// 连接失败收尾：关闭通道、强杀进程并清理连接态（不广播断线）。
    private func failConnection(epoch: UInt64) async {
        guard epoch == connectionEpoch else { return }
        let oldChannel = channel
        let oldHandle = processHandle
        channel = nil
        processHandle = nil
        initializeResult = nil
        requestSequence = 0
        exitMonitorTask?.cancel()
        exitMonitorTask = nil
        if let oldChannel {
            await oldChannel.close()
        }
        if let oldHandle, oldHandle.isRunning {
            _ = oldHandle.sendSignal(SIGKILL)
            _ = await oldHandle.waitUntilExit()
        }
    }

    /// 统一断线处理（传输 EOF/写故障/进程退出）：清理连接态并广播一次。
    private func handleConnectionLost(reason: String, epoch: UInt64) async {
        guard epoch == connectionEpoch, !intentionalTeardown, hasActiveConnection else { return }
        let oldChannel = channel
        let oldHandle = processHandle
        let handlers = disconnectHandlers
        idleTask?.cancel()
        idleTask = nil
        clearConnectionState()
        if let oldChannel {
            await oldChannel.close()
        }
        if let oldHandle, oldHandle.isRunning {
            _ = oldHandle.sendSignal(SIGTERM)
        }
        for handler in handlers {
            await handler(reason)
        }
    }

    private func resolveNodeURL() -> URL? {
        if let explicit = configuration.nodeExecutableURL {
            return NodeRuntimeLocator.isExecutableFile(explicit) ? explicit : nil
        }
        return NodeRuntimeLocator.locate(bundledPath: configuration.bundledNodePath)
    }

    // MARK: - 令牌权威表

    /// 签发高熵随机令牌并登记权威绑定（32 字节随机数 hex 编码，64 字符）。
    public func registerToken(pluginID: PluginID, generation: GenerationID) async -> String {
        let token = Self.makeToken()
        tokenBindings[token] = ExtensionHostTokenBinding(
            pluginID: pluginID, generation: generation
        )
        touchActivity()
        return token
    }

    /// 回收某插件的全部令牌；回收后无活跃插件时安排空闲回收。
    public func revokeTokens(for pluginID: PluginID) async {
        tokenBindings = tokenBindings.filter { $0.value.pluginID != pluginID }
        scheduleIdleReclaimIfNeeded()
    }

    // MARK: - 处理器注册

    /// 注册入站处理器（同一方法可多处理器并存，按绑定插件逐个尝试）。
    /// `method` 可传 extHost 方法名或 PluginSDK 协议方法名（自动归一化）；
    /// 传 nil 移除该方法的全部处理器（共享语义，慎用）。
    public func setInboundHandler(for method: String, _ handler: ExtensionHostInboundHandler?) async {
        let key = Self.canonicalInboundMethod(method)
        if let handler {
            inboundHandlers[key, default: []].append(handler)
        } else {
            inboundHandlers.removeValue(forKey: key)
        }
    }

    /// 订阅断线广播（进程异常退出/传输断线恰一次；主动 shutdown 不广播）。
    public func addDisconnectHandler(_ handler: @escaping @Sendable (String) async -> Void) async {
        disconnectHandlers.append(handler)
    }

    /// 入站方法名归一化：协议方法名 → extHost 方法名，其余原样。
    static func canonicalInboundMethod(_ method: String) -> String {
        switch method {
        case ProtocolMethod.capabilityRequest.rawValue:
            return ExtensionHostMethod.inboundCapability.rawValue
        case ProtocolMethod.settingsSnapshot.rawValue:
            return ExtensionHostMethod.inboundSettingsSnapshot.rawValue
        case ProtocolMethod.settingsUpdate.rawValue:
            return ExtensionHostMethod.inboundSettingsUpdate.rawValue
        case "ui.view.update":
            return ExtensionHostMethod.inboundUIUpdate.rawValue
        default:
            return method
        }
    }

    private static func makeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let scalars = (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return scalars.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 出站调用

    /// 通用出站：确保连接 → 镜像序号回报 → 通道调用 → 错误归类 → DTO 解码。
    private func callAndDecode<T>(
        method: String,
        params: JSONValue,
        lane: RPCLane,
        onRequestID: (@Sendable (RequestID) -> Void)?,
        decode: (JSONValue) throws -> T
    ) async throws -> T {
        let result = try await callJSON(
            method: method, params: params, lane: lane, onRequestID: onRequestID
        )
        do {
            return try decode(result)
        } catch {
            throw ExtensionHostErrorMapping.malformedError(method: method, detail: "\(error)")
        }
    }

    private func callJSON(
        method: String,
        params: JSONValue,
        lane: RPCLane,
        onRequestID: (@Sendable (RequestID) -> Void)?
    ) async throws -> JSONValue {
        _ = try await ensureConnected()
        guard let channel else {
            throw ExtensionHostErrorMapping.transportClosedError(method: method, reason: "通道不存在（连接已清理）")
        }
        touchActivity()
        requestSequence += 1
        if let onRequestID, let requestID = try? RequestID("req-\(requestSequence)") {
            onRequestID(requestID)
        }
        do {
            return try await channel.call(
                method: method,
                params: params,
                lane: lane,
                timeoutMilliseconds: configuration.requestTimeoutMilliseconds
            )
        } catch {
            throw ExtensionHostErrorMapping.pluginError(from: error, method: method)
        }
    }

    public func loadPlugin(_ params: ExtHostPluginLoadParams) async throws -> ExtHostPluginLoadResult {
        try requireBinding(token: params.pluginToken, pluginID: params.pluginID, generation: nil)
        return try await callAndDecode(
            method: ExtensionHostMethod.pluginLoad.rawValue,
            params: params.jsonRepresentation,
            lane: .control,
            onRequestID: nil
        ) { try ExtHostPluginLoadResult(json: $0, path: .root) }
    }

    public func activatePlugin(_ params: ExtHostPluginActivateParams) async throws -> ActivateResult {
        try requireBinding(
            token: params.pluginToken, pluginID: params.pluginID, generation: params.generation
        )
        let result: ActivateResult = try await callAndDecode(
            method: ExtensionHostMethod.pluginActivate.rawValue,
            params: params.jsonRepresentation,
            lane: .control,
            onRequestID: nil
        ) { try ActivateResult(json: $0, path: .root) }
        guard result.generation == params.generation else {
            throw PluginError.invalidState("激活响应代次与请求不一致")
        }
        return result
    }

    public func deactivatePlugin(
        _ params: ExtHostPluginDeactivateParams
    ) async throws -> DeactivateResult {
        let result: DeactivateResult = try await callAndDecode(
            method: ExtensionHostMethod.pluginDeactivate.rawValue,
            params: params.jsonRepresentation,
            lane: .control,
            onRequestID: nil
        ) { try DeactivateResult(json: $0, path: .root) }
        tokenBindings = tokenBindings.filter { $0.value.pluginID != params.pluginID }
        scheduleIdleReclaimIfNeeded()
        return result
    }

    public func reloadPlugin(_ params: ExtHostPluginReloadParams) async throws -> ActivateResult {
        try requireBinding(
            token: params.pluginToken, pluginID: params.pluginID, generation: params.generation
        )
        let result: ActivateResult = try await callAndDecode(
            method: ExtensionHostMethod.pluginReload.rawValue,
            params: params.jsonRepresentation,
            lane: .control,
            onRequestID: nil
        ) { try ActivateResult(json: $0, path: .root) }
        guard result.generation == params.generation else {
            throw PluginError.invalidState("热重载响应代次与请求不一致")
        }
        return result
    }

    public func healthSnapshot(
        _ params: ExtHostPluginHealthParams
    ) async throws -> ExtHostPluginHealthResult {
        try await callAndDecode(
            method: ExtensionHostMethod.pluginHealth.rawValue,
            params: params.jsonRepresentation,
            lane: .control,
            onRequestID: nil
        ) { try ExtHostPluginHealthResult(json: $0, path: .root) }
    }

    public func executeCommand(
        _ params: ExtHostCommandExecuteParams,
        onRequestID: (@Sendable (RequestID) -> Void)?
    ) async throws -> InvocationResult {
        try requireCurrentGeneration(pluginID: params.pluginID, generation: params.context.generation)
        return try await callAndDecode(
            method: ExtensionHostMethod.commandExecute.rawValue,
            params: params.jsonRepresentation,
            lane: .business,
            onRequestID: onRequestID
        ) { try InvocationResult(json: $0, path: .root) }
    }

    public func invokeService(
        _ params: ExtHostServiceInvokeParams,
        onRequestID: (@Sendable (RequestID) -> Void)?
    ) async throws -> InvocationResult {
        try requireCurrentGeneration(pluginID: params.pluginID, generation: params.context.generation)
        return try await callAndDecode(
            method: ExtensionHostMethod.serviceInvoke.rawValue,
            params: params.jsonRepresentation,
            lane: .business,
            onRequestID: onRequestID
        ) { try InvocationResult(json: $0, path: .root) }
    }

    public func sendUIEvent(_ params: ExtHostUIEventParams) async throws -> ExtHostUIEventResult {
        try await callAndDecode(
            method: ExtensionHostMethod.uiEvent.rawValue,
            params: params.jsonRepresentation,
            lane: .business,
            onRequestID: nil
        ) { try ExtHostUIEventResult(json: $0, path: .root) }
    }

    public func cancelTask(_ params: ExtHostTaskCancelParams) async throws -> TaskCancelResult {
        try requireCurrentGeneration(pluginID: params.pluginID, generation: params.context.generation)
        return try await callAndDecode(
            method: ExtensionHostMethod.taskCancel.rawValue,
            params: params.jsonRepresentation,
            lane: .control,
            onRequestID: nil
        ) { try TaskCancelResult(json: $0, path: .root) }
    }

    public func cancelRPC(_ requestID: RequestID, reason: String) async throws {
        _ = try await ensureConnected()
        guard let channel else {
            throw ExtensionHostErrorMapping.transportClosedError(
                method: ExtensionHostMethod.taskCancel.rawValue, reason: "通道不存在（连接已清理）"
            )
        }
        touchActivity()
        requestSequence += 1
        let boundedReason = String(String.UnicodeScalarView(reason.unicodeScalars.prefix(128)))
        do {
            _ = try await channel.cancelRequest(requestID, reason: boundedReason)
        } catch {
            throw ExtensionHostErrorMapping.pluginError(from: error, method: ExtensionHostMethod.taskCancel.rawValue)
        }
    }

    // MARK: - 令牌校验

    /// 校验令牌绑定与期望插件/代次一致（generation 为 nil 时仅校验插件）。
    private func requireBinding(
        token: String, pluginID: PluginID, generation: GenerationID?
    ) throws {
        guard let binding = tokenBindings[token], binding.pluginID == pluginID,
            generation == nil || binding.generation == generation
        else {
            throw PluginError.permissionDenied("pluginToken 无效或与插件/代次不匹配")
        }
    }

    /// 代次新鲜度校验：插件已有绑定时，上下文代次必须仍为当前绑定代次。
    private func requireCurrentGeneration(pluginID: PluginID, generation: GenerationID) throws {
        let generations = Set(
            tokenBindings.values.filter { $0.pluginID == pluginID }.map(\.generation)
        )
        guard !generations.isEmpty, !generations.contains(generation) else { return }
        throw PluginError.staleGeneration(
            "插件 \(pluginID.rawValue) 的当前代次已变更，旧代次请求被拒绝"
        )
    }

    // MARK: - 入站分发

    /// 入站统一分发：token 核验 → 权威绑定 → 处理器链（permissionDenied 跳过续试）。
    private func dispatchInbound(method: String, request: JSONRPCRequest) async throws -> JSONValue {
        let binding: ExtensionHostTokenBinding
        let payload: JSONValue
        if method == ExtensionHostMethod.inboundUIUpdate.rawValue {
            let params: ExtHostInboundUIUpdateParams
            do {
                params = try ExtHostInboundUIUpdateParams(json: request.params, path: .root)
            } catch {
                throw try ExtensionHostErrorMapping.invalidParamsFailure("extHost.inbound.uiUpdate 参数不可解析：\(error)")
            }
            guard let resolved = tokenBindings[params.pluginToken] else {
                throw try ExtensionHostErrorMapping.permissionDeniedFailure()
            }
            binding = resolved
            payload = .object([
                "viewSessionID": .string(params.viewSessionID),
                "view": params.view.jsonRepresentation
            ])
        } else {
            let envelope: ExtHostInboundRequestEnvelope
            do {
                envelope = try ExtHostInboundRequestEnvelope(json: request.params, path: .root)
            } catch {
                throw try ExtensionHostErrorMapping.invalidParamsFailure("\(method) 参数不可解析：\(error)")
            }
            guard let resolved = tokenBindings[envelope.pluginToken] else {
                throw try ExtensionHostErrorMapping.permissionDeniedFailure()
            }
            binding = resolved
            payload = envelope.request
        }
        let handlers = inboundHandlers[method] ?? []
        guard !handlers.isEmpty else {
            throw try ExtensionHostErrorMapping.invalidParamsFailure("方法未注册处理器：\(method)", standard: .methodNotFound)
        }
        var lastPermissionError: PluginError?
        for handler in handlers {
            do {
                return try await handler(binding, payload)
            } catch let pluginError as PluginError {
                if pluginError.kind == .permissionDenied {
                    lastPermissionError = pluginError
                    continue
                }
                throw try ExtensionHostErrorMapping.rpcFailure(from: pluginError)
            } catch let failure as RPCRequestFailure {
                throw failure
            } catch is CancellationError {
                throw try ExtensionHostErrorMapping.rpcFailure(from: PluginError.cancelled("入站处理已取消"))
            } catch {
                throw try RPCRequestFailure(
                    code: .standard(.internalError), message: "入站处理器执行失败"
                )
            }
        }
        if let lastPermissionError {
            throw try ExtensionHostErrorMapping.rpcFailure(from: lastPermissionError)
        }
        throw try ExtensionHostErrorMapping.permissionDeniedFailure()
    }

    // MARK: - 空闲回收

    private func touchActivity() {
        idleTask?.cancel()
        idleTask = nil
    }

    /// 无活跃令牌且连接存续时，安排空闲回收（重复安排只保留最新一次）。
    private func scheduleIdleReclaimIfNeeded() {
        let timeout = configuration.idleTimeoutSeconds
        guard timeout > 0, timeout.isFinite, tokenBindings.isEmpty, channel != nil else { return }
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            let nanoseconds = UInt64(timeout * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let self, !Task.isCancelled else { return }
            await self.reclaimIfIdle()
        }
    }

    /// 空闲回收执行：仍无活跃令牌才回收共享进程；回收后下次按需重建。
    private func reclaimIfIdle() async {
        guard tokenBindings.isEmpty, channel != nil else { return }
        await shutdown(gracePeriodMs: 1_000)
    }

}

// MARK: - 断线通知传输包装

/// 断线通知传输：透传帧流，EOF/写失败/本地关闭时恰一次回调监管器。
final class ExtensionHostDisconnectTransport: RPCFrameTransport, @unchecked Sendable {
    private let underlying: any RPCFrameTransport
    private let onDisconnect: @Sendable (String) -> Void
    private let lock = NSLock()
    private var fired = false

    init(underlying: any RPCFrameTransport, onDisconnect: @escaping @Sendable (String) -> Void) {
        self.underlying = underlying
        self.onDisconnect = onDisconnect
    }

    func read() async throws -> Data? {
        let chunk = try await underlying.read()
        if chunk == nil {
            fire("Extension Host 传输 EOF（子进程 stdout 已结束）")
        }
        return chunk
    }

    func write(_ data: Data) async throws {
        do {
            try await underlying.write(data)
        } catch {
            fire("Extension Host 写端故障")
            throw error
        }
    }

    func close() async {
        fire("Extension Host 本地关闭")
        await underlying.close()
    }

    private func fire(_ reason: String) {
        let shouldFire: Bool = lock.withLock {
            guard !fired else { return false }
            fired = true
            return true
        }
        if shouldFire {
            onDisconnect(reason)
        }
    }
}
