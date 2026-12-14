// Production runtime composition: native factories, process sessions and workflows
// share command routing, cancellation, service accounts and lifecycle cleanup.

import ExtensionTransport
import Foundation
import PluginKernel
import PluginSDK

// Used only outside a bound plugin activation context. Each live plugin gets
// ServiceRegistry clients bound to its manifest and managed scope.
private struct UnboundServiceClients: ServiceClients {
    /// 服务解析恒拒绝（明确不可用）。
    func client<I: Codable & Sendable, O: Codable & Sendable>(
        for selection: ServiceSelection,
        definition: ServiceDefinition<I, O>
    ) async throws -> any ServiceClient<I, O> {
        throw PluginError.dependencyUnavailable(
            "服务解析需要插件激活作用域"
        )
    }
}

// MARK: - 生产激活器

/// 生产激活缝隙：按 execution 分发原生管理器与外部协调器的真实
/// 启停语义（启用意图、单飞激活、优雅停用与进程回收均由管理器
/// 自身承载）。管理器为 @MainActor 隔离类型，本类只做无状态
/// 转发与执行方式分发。
@MainActor
final class ProductionPluginActivator: PluginPlatformActivator, @unchecked Sendable {
    private let catalog: PluginCatalog
    private let nativeManager: PluginLifecycleManager
    private let externalCoordinator: ExternalPluginLifecycleCoordinator
    private let nativeRouter: CommandRouter
    private let externalRouter: ExternalCommandRouter
    private let platformDirectory: URL
    private let operationClock: any OperationClock
    private let servicesBox: ProductionServiceRegistryBox
    private let managementStore: PluginManagementStore
    /// 共享 Extension Host 宿主装配（唯一监管器；供平台持有与热重载入口）。
    let extensionHostComposition: ExtensionHostComposition
    let settingsStore: PluginSettingsStore
    var activateThroughHost: (@Sendable (PluginID) async throws -> Void)?
    var workflowNodeExecutor: (any WorkflowNodeExecuting)?
    private var workflows: [PluginID: WorkflowDefinition] = [:]

    /// 组装双执行器管理器（共享同一描述目录与平台包目录）。
    init(
        catalog: PluginCatalog,
        platformDirectory: URL,
        operationClock: any OperationClock,
        managementStore: PluginManagementStore,
        processEnvironment: [String: String] = [:],
        extensionHostOptions: ExtensionHostComposition.Options = ExtensionHostComposition.Options(),
        makeNativeInstance: @escaping @MainActor @Sendable (PluginManifest) throws -> NativePluginInstance = { manifest in
            throw PluginError.invalidState("未注册原生插件：\(manifest.id.rawValue)")
        }
    ) throws {
        let sessionID = try SessionID("session-\(UUID().uuidString)")
        self.catalog = catalog
        self.platformDirectory = platformDirectory
        self.operationClock = operationClock
        self.managementStore = managementStore
        let settingsStore = PluginSettingsStore(
            storageDirectory: platformDirectory
                .appendingPathComponent("settings", isDirectory: true)
        )
        self.settingsStore = settingsStore
        let servicesBox = ProductionServiceRegistryBox()
        self.servicesBox = servicesBox
        let environment = PluginActivationEnvironment(
            settings: settingsStore,
            services: UnboundServiceClients(),
            servicesProvider: { manifest, scope in servicesBox.clients(manifest: manifest, scope: scope) }
        )
        self.nativeManager = PluginLifecycleManager(
            sessionID: sessionID,
            catalog: catalog,
            environment: environment,
            makeInstance: makeNativeInstance
        )
        let operations = OperationCoordinator(clock: operationClock)
        self.nativeRouter = CommandRouter(
            catalog: catalog, lifecycle: nativeManager, coordinator: operations,
            sessionID: sessionID, settings: settingsStore
        )
        let composition = try ExtensionHostComposition(
            catalog: catalog, platformDirectory: platformDirectory, managementStore: managementStore,
            operations: operations, sessionID: sessionID, options: extensionHostOptions)
        self.extensionHostComposition = composition
        self.externalCoordinator = ExternalPluginLifecycleCoordinator(
            catalog: catalog,
            operations: operations,
            makeSession: { pluginID in
                guard let manifest = catalog.manifest(for: pluginID) else {
                    throw PluginError.invalidState("插件未在目录登记：\(pluginID.rawValue)")
                }
                let session: any ExternalPluginSessionProtocol
                let isExtensionHost: Bool
                switch manifest.execution {
                case .extensionHost:
                    session = try await composition.makeExtensionHostSession(pluginID: pluginID)
                    isExtensionHost = true
                case .process:
                    session = try await ProductionExternalSessionFactory.makeSession(
                        pluginID: pluginID, catalog: catalog, platformDirectory: platformDirectory,
                        sessionID: sessionID, additionalEnvironment: processEnvironment)
                    isExtensionHost = false
                default:
                    throw PluginError.invalidState("非外部插件不应建立外部会话：\(pluginID.rawValue)")
                }
                // 全部外部会话共用设置桥 + 能力桥（capability.request 经授权路由执行）。
                let capabilityBridge = await composition.capabilityBridge
                let handler = capabilityBridge.makeHandler(for: pluginID, sessionID: sessionID)
                let bridge = ExternalSettingsInboundBridge(pluginID: pluginID, store: settingsStore,
                    routeOwner: { route in await settingsStore.pluginID(for: route) },
                    capabilityHandler: handler)
                await bridge.registerHandlers(on: session)
                if isExtensionHost {
                    await session.setInboundRequestHandler("ui.view.update") { [weak composition] payload in
                        guard let composition else {
                            throw PluginError.dependencyUnavailable("宿主 Extension Host 装配已释放")
                        }
                        return try await composition.handleInboundUIUpdate(payload, pluginID: pluginID)
                    }
                }
                return session
            }
        )
        let coordinatorRef = self.externalCoordinator
        composition.currentGenerationProvider = { [weak coordinatorRef] pluginID in
            coordinatorRef?.generation(for: pluginID)?.token
        }
        self.externalRouter = ExternalCommandRouter(
            catalog: catalog, lifecycle: externalCoordinator, coordinator: operations
        )
        let externalCoordinator = self.externalCoordinator
        servicesBox.makeExternalBridge = { pluginID in
            ExternalServiceBridge(pluginID: pluginID, catalog: catalog, lifecycle: externalCoordinator, coordinator: operations)
        }
        servicesBox.activateProvider = { [weak self] pluginID in
            guard let activate = await self?.activateThroughHost else { throw PluginError.invalidState("宿主已释放") }
            try await activate(pluginID)
        }
        servicesBox.registry = ServiceRegistry(configuration: ServiceRegistryConfiguration(
            sessionID: sessionID, catalog: catalog, leases: ServiceLeaseRegistry(nowMilliseconds: { operationClock.nowMilliseconds }),
            operations: operations, operationIDFactory: { try CommandRouter.hostGeneratedOperationID() },
            isProviderAvailable: { providerID in
                guard let indexed = catalog.serviceProviding(for: providerID),
                    let record = try? managementStore.record(for: indexed.pluginID) else { return false }
                return record.enabledIntent
            },
            activateProviderPlugin: { [weak self] pluginID in
                guard let self else { throw PluginError.invalidState("宿主已释放") }
                if let activate = await self.activateThroughHost { try await activate(pluginID) }
                return try await self.nativeManager.activateIfNeeded(pluginID: pluginID)
            },
            makeOperationContext: { identity, runtime, budget in
                let base = try StaticOperationContext(identity: identity, runtime: runtime,
                    remainingBudgetMs: budget, events: SilentOperationEvents(),
                    capabilities: UnroutedCapabilityClient(), resources: UnroutedResourceAccess(), settings: OperationSettingsSnapshotCache(store: settingsStore))
                return ProductionServiceOperationContext(base: base, clock: operationClock,
                    deadline: operationClock.nowMilliseconds + budget)
            },
            accountPolicy: ProductionServiceAccountPolicy(catalog: catalog, store: managementStore)
        ))
        // 命令执行器兜底（平台创建宿主后将覆盖为 host.invokeCommand 入口）。
        composition.commandExecutor = { [weak self] pluginID, commandID, input in
            guard let self else { throw PluginError.invalidState("宿主已释放") }
            return try await self.executeCommand(pluginID: pluginID, commandID: commandID, input: input,
                options: CallOptions(requestedTotalBudgetMs: 30_000))
        }
    }

    func executeCommand(pluginID: PluginID, commandID: CommandID) async throws {
        _ = try await executeCommand(pluginID: pluginID, commandID: commandID,
            input: .object([:]),
            options: CallOptions(requestedTotalBudgetMs: Self.noArgBudgetMs(
                declaredTimeoutMs: catalog.command(for: commandID)?.contribution.timeoutMs)))
    }

    /// 无参调用预算（MECH-8）：清单声明了 timeoutMs 时以其为准并夹紧到
    /// 1...ProtocolDeadlines.maxTotalBudgetMs，使人工等待类长命令经默认
    /// 无参入口也能跑满声明期限；未声明则维持默认 30 秒。
    /// 路由器仍以该申请与清单值取较小值（声明值本身即上限）。
    static func noArgBudgetMs(declaredTimeoutMs: Int?) -> Int64 {
        guard let declaredTimeoutMs else { return ProtocolDeadlines.commandMs }
        return min(max(Int64(declaredTimeoutMs), 1), ProtocolDeadlines.maxTotalBudgetMs)
    }

    func executeCommand(
        pluginID: PluginID, commandID: CommandID, input: JSONValue, options: CallOptions
    ) async throws -> JSONValue {
        guard let manifest = catalog.manifest(for: pluginID),
            catalog.command(for: commandID)?.pluginID == pluginID else {
            throw PluginError.invalidState("命令归属与插件不匹配")
        }
        let call: any OperationCall<JSONValue>
        switch manifest.execution {
        case .inProcess:
            call = try nativeRouter.dispatch(commandID: commandID, input: input, options: options)
        case .process, .extensionHost:
            call = try externalRouter.dispatch(commandID: commandID, input: input, options: options)
        case .declarative:
            guard let definition = workflows[pluginID], let nodeExecutor = workflowNodeExecutor else {
                throw PluginError.invalidState("工作流尚未激活")
            }
            let executor = WorkflowExecutor(nodeExecutor: nodeExecutor,
                clock: ProductionPluginPlatformClock(monotonicClock: SystemMonotonicOperationClock()))
            let declaredCommands = Set(definition.nodes.compactMap(\.command))
            let record = try managementStore.record(for: pluginID)
            let granted: Set<CommandID>
            if case .object(let metadata)? = record?.configurationMetadata,
               case .array(let values)? = metadata["workflowCommands"] {
                granted = Set(values.compactMap { value in
                    guard case .string(let raw) = value else { return nil }
                    return try? CommandID(raw)
                })
            } else { granted = [] }
            let authorized = declaredCommands.intersection(granted).filter {
                catalog.command(for: $0)?.pluginID != pluginID
            }
            guard let contribution = catalog.command(for: commandID)?.contribution,
                  contribution.inputSchema.validate(input).isEmpty else {
                throw PluginError.invalidState("工作流命令输入不符合声明")
            }
            let result = await executor.run(definition: definition, input: input,
                authorizedCommands: authorized,
                options: WorkflowRunOptions(overallDeadlineMilliseconds: options.requestedTotalBudgetMs))
            guard result.status == .succeeded, let output = result.output else {
                throw PluginError(kind: result.failureCategory.flatMap { PlatformErrorKind(rawValue: $0.rawValue) } ?? .businessFailure,
                    message: "工作流未成功完成")
            }
            guard contribution.outputSchema.validate(output).isEmpty else {
                throw PluginError.invalidState("工作流命令输出不符合声明")
            }
            return output
        }
        return try await withTaskCancellationHandler {
            try await call.result()
        } onCancel: {
            Task { _ = try? await call.cancel() }
        }
    }

    /// 按执行方式激活插件（宿主核心入口；管理器 enable + 单飞激活幂等语义）。
    func activate(pluginID: PluginID, manifest: PluginManifest) async throws {
        for contribution in manifest.contributions.settings {
            let route = try SettingsRoute(contribution.route)
            if let owner = await settingsStore.pluginID(for: route) {
                guard owner == pluginID else { throw PluginError.invalidState("设置路由冲突") }
            } else { try await settingsStore.register(pluginID: pluginID, contribution: contribution) }
        }
        switch manifest.execution {
        case .inProcess:
            if nativeManager.state(for: pluginID) == .disabled {
                _ = try await nativeManager.enable(pluginID: pluginID)
            }
            _ = try await nativeManager.activateIfNeeded(pluginID: pluginID)
        case .process, .extensionHost:
            try await externalCoordinator.enable(pluginID: pluginID)
            let lease = try await externalCoordinator.activateIfNeeded(pluginID: pluginID)
            if case .extensionHost = manifest.execution {
                extensionHostComposition.noteActiveGeneration(
                    pluginID: pluginID, generation: lease.generation.token)
                extensionHostComposition.refreshCommandPalette()
            }
            guard let health = await externalCoordinator.healthCheck(pluginID: pluginID), health.state == .active else {
                try? await externalCoordinator.deactivate(pluginID: pluginID, reason: .update)
                throw PluginError.dependencyUnavailable("插件启动后的健康检查失败")
            }
        case .declarative(let execution):
            if let inline = execution.workflowInline {
                workflows[pluginID] = inline
            } else if let path = execution.workflowPath {
                let directory = PluginPlatformPackageLayout.packageDirectory(
                    platformDirectory: platformDirectory, pluginID: pluginID, version: manifest.version)
                let backend = DirectoryPackageFileSystemBackend(rootURL: directory)
                let json = try StrictJSON.parse(backend.readPackageFileBytes(relativePath: path))
                workflows[pluginID] = try WorkflowDefinition(json: json, path: .root)
            }
        }
    }

    /// 按执行方式停用插件（优雅停用 + 进程/实例回收）。
    func deactivate(pluginID: PluginID, reason: DeactivationReason) async throws {
        guard let manifest = catalog.manifest(for: pluginID) else {
            throw PluginError.invalidState(
                "插件未在目录登记：\(pluginID.rawValue)"
            )
        }
        switch manifest.execution {
        case .inProcess:
            let stopped = try await nativeManager.deactivate(pluginID: pluginID, reason: reason)
            guard !stopped.isQuarantined else { throw PluginError.invalidState("原生插件清理残留，需要重启") }
        case .process, .extensionHost:
            _ = try await externalCoordinator.deactivate(
                pluginID: pluginID, reason: reason
            )
            if case .extensionHost = manifest.execution {
                extensionHostComposition.noteSessionEnded(pluginID: pluginID)
            }
        case .declarative:
            workflows.removeValue(forKey: pluginID)
        }
    }
}

// MARK: - 外部会话工厂

/// 外部会话工厂：按清单声明的宿主架构入口直接拉起进程（不经
/// shell）、建立双向 RPC 通道并返回会话适配器。入口相对路径只
/// 能由已通过完整性核验的清单声明，宿主架构键精确匹配。
private enum ProductionExternalSessionFactory {
    /// 为指定插件建立外部会话（握手在适配器 initialize 时执行）。
    static func makeSession(
        pluginID: PluginID,
        catalog: PluginCatalog,
        platformDirectory: URL,
        sessionID: SessionID,
        additionalEnvironment: [String: String] = [:]
    ) async throws -> any ExternalPluginSessionProtocol {
        guard let manifest = catalog.manifest(for: pluginID) else {
            throw PluginError.invalidState(
                "插件未在目录登记：\(pluginID.rawValue)"
            )
        }
        guard case .process(let execution) = manifest.execution else {
            throw PluginError.invalidState(
                "非进程插件不应建立外部会话：\(pluginID.rawValue)"
            )
        }
        guard let entrypoint = execution.entrypoints[ProductionHostArchitecture.value] else {
            throw PluginError.invalidState(
                "清单未声明宿主架构入口：\(pluginID.rawValue)"
            )
        }
        let packageDirectory = PluginPlatformPackageLayout.packageDirectory(
            platformDirectory: platformDirectory,
            pluginID: pluginID,
            version: manifest.version
        )
        // 激活前把稳定软链 `current` 对齐到本版本（更新/回滚切换后立即可见，
        // 不必等宿主重启扫描）；稳定包目录同时经环境变量告知插件进程。
        _ = PluginPlatformPackageLayout.updateCurrentSymlink(
            platformDirectory: platformDirectory,
            pluginID: pluginID,
            version: manifest.version
        )
        var executableURL = packageDirectory
        for component in entrypoint.split(separator: "/") {
            executableURL = executableURL.appendingPathComponent(String(component))
        }
        var environment = ExternalProcessSpec.makeMinimalEnvironment()
        environment["MACTOOL_PLUGIN_DATA_ROOT"] = platformDirectory.appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(pluginID.rawValue, isDirectory: true).path
        environment["MACTOOL_PLUGIN_PACKAGE_DIR"] = PluginPlatformPackageLayout.stablePackageDirectory(
            platformDirectory: platformDirectory, pluginID: pluginID).path
        let tombstone = platformDirectory.appendingPathComponent("purged-plugins", isDirectory: true)
            .appendingPathComponent(pluginID.rawValue)
        environment["MACTOOL_PLUGIN_ALLOW_LEGACY_IMPORT"] = FileManager.default.fileExists(atPath: tombstone.path) ? "0" : "1"
        environment.merge(additionalEnvironment) { _, supplied in supplied }
        let spec = try ExternalProcessSpec(
            executableURL: executableURL,
            arguments: [],
            workingDirectoryURL: packageDirectory,
            environment: environment
        )
        let stderrBuffer = try BoundedStderrBuffer(byteLimit: 256 * 1024)
        let launch = try await FoundationProcessLauncher().launch(
            spec, stderrSink: { data in stderrBuffer.append(data) }
        )
        // 断线广播盒：传输包装先于适配器构造，经盒解耦断线通知。
        final class AdapterBox: @unchecked Sendable {
            weak var adapter: ProductionExternalSessionAdapter?
        }
        let adapterBox = AdapterBox()
        let disconnectTransport = ProductionDisconnectNotifyingTransport(
            underlying: launch.transport
        ) { reason in
            Task { await adapterBox.adapter?.noteDisconnected(reason: reason) }
        }
        let channel = BidirectionalRPCChannel(
            identifier: "host-\(pluginID.rawValue)-\(sessionID.rawValue)",
            transport: disconnectTransport,
            limits: .standard,
            controlPolicy: .standard
        )
        let adapter = ProductionExternalSessionAdapter(
            channel: channel,
            handle: launch.handle,
            sessionID: sessionID,
            initializeParams: .object([
                "pluginID": .string(pluginID.rawValue),
                "sessionID": .string(sessionID.rawValue),
                "protocolVersions": .array([.number(.int(1))]),
                "hostAPI": .string("1.0.0"),
                "requiredFeatures": .array([]),
                "optionalFeatures": .array([]),
                "limits": NegotiationLimits.defaults.jsonRepresentation
            ]),
            stderrBuffer: stderrBuffer
        )
        adapterBox.adapter = adapter
        await channel.start()
        return adapter
    }
}

// MARK: - 断线通知传输包装

/// 断线通知传输：透传帧流，EOF/写失败/本地关闭时恰一次通知适配
/// 器（广播给会话断线订阅者）。
private final class ProductionDisconnectNotifyingTransport: RPCFrameTransport,
    @unchecked Sendable {
    private let underlying: any RPCFrameTransport
    private let note: @Sendable (String) -> Void
    private let lock = NSLock()
    private var fired = false

    init(
        underlying: any RPCFrameTransport,
        note: @escaping @Sendable (String) -> Void
    ) {
        self.underlying = underlying
        self.note = note
    }

    /// 读取帧字节；EOF 时通知断线（恰一次）。
    func read() async throws -> Data? {
        let chunk = try await underlying.read()
        if chunk == nil {
            fire("子进程 stdout EOF")
        }
        return chunk
    }

    /// 写入帧字节；写失败时通知断线并原样重抛。
    func write(_ data: Data) async throws {
        do {
            try await underlying.write(data)
        } catch {
            fire("写端故障")
            throw error
        }
    }

    /// 关闭传输（本地关闭同样广播断线）。
    func close() async {
        fire("本地关闭")
        await underlying.close()
    }

    private func fire(_ reason: String) {
        lock.lock()
        let shouldFire = !fired
        fired = true
        lock.unlock()
        if shouldFire {
            note(reason)
        }
    }
}

// MARK: - 外部会话适配器（ExternalPluginSessionProtocol → 真实通道）

/// 真实外部会话适配器：把内核的会话协议逐一落到 BidirectionalRPC
/// Channel 的 JSON-RPC 调用（冻结 DTO 编解码、控制车道分类、错误
/// 三层映射、EOF→TERM→KILL 终止回收、断线订阅广播）。不记录任何
/// 业务正文；stderr 仅有界驻留在 BoundedStderrBuffer 内供诊断引用
/// 计数，不进入返回值。
private actor ProductionExternalSessionAdapter: ExternalPluginSessionProtocol {
    /// 本会话唯一定向 SessionID（宿主生成）。
    let sessionID: SessionID

    private let channel: BidirectionalRPCChannel
    private let handle: any ExternalProcessHandle
    private let initializeParams: JSONValue
    /// stderr 有界缓冲（强引用保持 sink 目标存活至会话结束）。
    private let stderrBuffer: BoundedStderrBuffer

    private var disconnectHandlers: [@Sendable (String) async -> Void] = []
    private var requestSequence = 0
    private var didTerminate = false

    init(
        channel: BidirectionalRPCChannel,
        handle: any ExternalProcessHandle,
        sessionID: SessionID,
        initializeParams: JSONValue,
        stderrBuffer: BoundedStderrBuffer
    ) {
        self.channel = channel
        self.handle = handle
        self.sessionID = sessionID
        self.initializeParams = initializeParams
        self.stderrBuffer = stderrBuffer
    }

    /// 传输断线通知入口（快照后逐个广播，不重入适配器）。
    func noteDisconnected(reason: String) {
        let handlers = disconnectHandlers
        for handler in handlers {
            Task { await handler(reason) }
        }
    }

    // MARK: 出站统一调用

    /// 经适配器统一出站：序号在发送前登记（与通道单调序列镜像，
    /// rpc.cancel 精确命中以此为据），错误按三层口径映射。
    private func callTracked(
        method: String,
        params: JSONValue,
        lane: RPCLane? = nil,
        tracking: ExternalRequestTracking? = nil
    ) async throws -> JSONValue {
        requestSequence += 1
        let requestID = try RequestID("req-\(requestSequence)")
        tracking?.record(requestID)
        do {
            return try await channel.call(method: method, params: params, lane: lane)
        } catch {
            throw Self.map(error)
        }
    }

    // MARK: ExternalPluginSessionProtocol

    /// 握手（plugin.initialize）：控制车道单次发送并交叉核对自报身份。
    func initialize() async throws -> ExternalHandshakeSummary {
        let result = try await callTracked(
            method: ProtocolMethod.pluginInitialize.rawValue,
            params: initializeParams,
            lane: .control
        )
        let parsed: InitializeResult
        do {
            parsed = try InitializeResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("初始化响应不可解析")
        }
        return ExternalHandshakeSummary(
            pluginID: parsed.pluginID,
            pluginVersion: parsed.pluginVersion,
            protocolVersion: parsed.protocolVersion,
            declaredFeatures: parsed.features,
            negotiatedLimits: parsed.limits,
            serviceContracts: parsed.serviceContracts
        )
    }

    /// 激活（plugin.activate）：返回本代次实际绑定清单。
    func activate(
        generation: GenerationID, grantedCapabilities: [JSONValue]
    ) async throws -> ExternalActivationBindings {
        let params = try ActivateParams(
            json: .object([
                "sessionID": .string(sessionID.rawValue),
                "generation": .string(generation.rawValue),
                "grantedCapabilities": .array(grantedCapabilities)
            ]),
            path: .root
        )
        let result = try await callTracked(
            method: ProtocolMethod.pluginActivate.rawValue,
            params: params.jsonRepresentation,
            lane: .control
        )
        let parsed: ActivateResult
        do {
            parsed = try ActivateResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("激活响应不可解析")
        }
        return ExternalActivationBindings(
            generation: parsed.generation,
            commandIDs: parsed.commandIDs,
            providerIDs: parsed.providerIDs
        )
    }

    /// 优雅停用（plugin.deactivate）：返回清理结果与残留摘要。
    func deactivate(
        generation: GenerationID, reason: DeactivationReason
    ) async throws -> ExternalDeactivationSummary {
        let params = try DeactivateParams(
            json: .object([
                "sessionID": .string(sessionID.rawValue),
                "generation": .string(generation.rawValue),
                "reason": .string(reason.rawValue)
            ]),
            path: .root
        )
        let result = try await callTracked(
            method: ProtocolMethod.pluginDeactivate.rawValue,
            params: params.jsonRepresentation,
            lane: .control
        )
        let parsed: DeactivateResult
        do {
            parsed = try DeactivateResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("停用响应不可解析")
        }
        return ExternalDeactivationSummary(
            generation: parsed.generation,
            released: parsed.released,
            residuals: parsed.residuals.map(\.jsonRepresentation)
        )
    }

    /// 健康探测（plugin.health）：不发起网络/业务调用。
    func healthSnapshot() async throws -> ExternalHealthSnapshot {
        let params = try HealthParams(
            json: .object(["sessionID": .string(sessionID.rawValue)]), path: .root
        )
        let result = try await callTracked(
            method: ProtocolMethod.pluginHealth.rawValue,
            params: params.jsonRepresentation,
            lane: .control
        )
        let parsed: HealthResult
        do {
            parsed = try HealthResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("健康响应不可解析")
        }
        return ExternalHealthSnapshot(
            state: parsed.state,
            generation: parsed.generation,
            activeOperations: parsed.activeOperations,
            resourceCount: parsed.resourceCount
        )
    }

    /// 命令执行（command.execute，业务车道）。
    func executeCommand(
        _ params: CommandExecuteParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        let result = try await callTracked(
            method: ProtocolMethod.commandExecute.rawValue,
            params: params.jsonRepresentation,
            tracking: tracking
        )
        do {
            return try InvocationResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("命令响应不可解析")
        }
    }

    /// 服务调用（service.invoke，业务车道）。
    func invokeService(
        _ params: ServiceInvokeParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        let result = try await callTracked(
            method: ProtocolMethod.serviceInvoke.rawValue,
            params: params.jsonRepresentation,
            tracking: tracking
        )
        do {
            return try InvocationResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("服务响应不可解析")
        }
    }

    /// 协议级取消（task.cancel，控制车道；确认不代表终态）。
    func cancelTask(_ params: TaskCancelParams) async throws -> TaskCancelResult {
        let result = try await callTracked(
            method: ProtocolMethod.taskCancel.rawValue,
            params: params.jsonRepresentation,
            lane: .control
        )
        do {
            return try TaskCancelResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("取消响应不可解析")
        }
    }

    /// 传输层取消（rpc.cancel，尽力而为）。
    func cancelRPC(
        _ requestID: RequestID, reason: String
    ) async throws -> ExternalRPCCancelOutcome {
        // rpc.cancel 自身消耗一个出站请求序号，先行同步镜像计数。
        requestSequence += 1
        let outcome: BidirectionalRPCChannel.RPCCancelOutcome
        do {
            outcome = try await channel.cancelRequest(requestID, reason: reason)
        } catch {
            throw Self.map(error)
        }
        return ExternalRPCCancelOutcome(rawValue: outcome.rawValue) ?? .notFound
    }

    /// 终止回收（幂等）：关闭通道使子进程 stdin EOF；宽限期内未
    /// 退出依次升级 SIGTERM、SIGKILL 并收割退出状态。
    func terminate(gracePeriodMs: Int64) async {
        if didTerminate { return }
        didTerminate = true
        await channel.close()
        var exited = await awaitExitOrGrace(gracePeriodMs)
        if !exited {
            _ = handle.sendSignal(SIGTERM)
            exited = await awaitExitOrGrace(gracePeriodMs)
        }
        if !exited {
            _ = handle.sendSignal(SIGKILL)
            _ = await handle.waitUntilExit()
        }
    }

    /// 退出/宽限期竞速：任一先到立即返回（退出优先）。
    private func awaitExitOrGrace(_ graceMilliseconds: Int64) async -> Bool {
        if !handle.isRunning { return true }
        let gate = ProductionExitGate()
        let handle = self.handle
        let grace = max(0, graceMilliseconds)
        let exitTask = Task {
            _ = await handle.waitUntilExit()
            gate.complete(true)
        }
        let deadlineTask = Task {
            if grace > 0 {
                try? await Task.sleep(for: .milliseconds(grace))
            }
            gate.complete(false)
        }
        let exited = await gate.wait()
        exitTask.cancel()
        deadlineTask.cancel()
        return exited
    }

    /// 注册入站（插件 → 宿主）请求处理器（nil 移除）。
    func setInboundRequestHandler(
        _ method: String, _ handler: ExternalInboundRequestHandler?
    ) async {
        let wrapped: RPCRequestHandler?
        if let handler {
            wrapped = { request in
                do {
                    return try await handler(request.params)
                } catch let pluginError as PluginError {
                    throw try Self.rpcFailure(from: pluginError)
                }
            }
        } else {
            wrapped = nil
        }
        await channel.setRequestHandler(method, wrapped)
    }

    /// 订阅断线事件（nil 取消订阅）。
    func setDisconnectHandler(
        _ handler: (@Sendable (String) async -> Void)?
    ) async {
        disconnectHandlers = handler.map { [$0] } ?? []
    }

    // MARK: 错误映射

    /// 传输/通道错误 → ExternalSessionError；对端结构化错误 →
    /// PluginError 原样重抛（保留 kind 与副作用事实）。
    private static func map(_ error: Error) -> Error {
        switch error {
        case let channelError as RPCChannelError:
            switch channelError {
            case .closed(let reason):
                return ExternalSessionError.disconnected(reason.description)
            case .deadlineExceeded(let method):
                return ExternalSessionError.requestTimeout(method)
            default:
                return ExternalSessionError.malformedResponse("\(channelError)")
            }
        case let responseError as RPCResponseError:
            return pluginError(from: responseError)
        default:
            return error
        }
    }

    /// 对端结构化错误响应 → PluginError（三层 code 依次映射）。
    private static func pluginError(from error: RPCResponseError) -> PluginError {
        if let data = error.response.error?.errorData {
            return PluginError(
                kind: data.kind,
                message: error.message,
                outcome: data.outcome,
                retry: data.retry,
                operationID: data.operationID,
                details: data.details
            )
        }
        if let kind = PlatformErrorKind(reservedRPCCode: error.code) {
            return PluginError(kind: kind, message: error.message)
        }
        if let applicationCode = try? ApplicationErrorCode(error.code) {
            return PluginError(
                applicationCode: applicationCode, message: error.message
            )
        }
        return PluginError.businessFailure(error.message)
    }

    /// 入站处理器抛出的 PluginError → 结构化 RPC 失败。
    private static func rpcFailure(from pluginError: PluginError) throws -> RPCRequestFailure {
        let code: ProtocolErrorCode
        if let kind = pluginError.kind {
            code = .platform(kind)
        } else if let applicationCode = pluginError.applicationCode {
            code = .application(applicationCode)
        } else {
            code = .standard(.internalError)
        }
        return try RPCRequestFailure(
            code: code,
            message: pluginError.message,
            data: pluginError.errorData.jsonRepresentation
        )
    }
}

// MARK: - 退出竞速门

/// 一次性退出竞速门：退出事件与宽限期到达首个胜出恰一次。
private final class ProductionExitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var result: Bool?

    /// 登记等待；若结果已先到达则立即恢复。
    func wait() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    /// 首个胜出者写入结果并恢复等待者；之后到达者无副作用。
    func complete(_ value: Bool) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = value
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
