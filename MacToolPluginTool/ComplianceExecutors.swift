//
// ComplianceExecutors.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T38 双执行器（同一场景语义，仅传输载体与执行域不同）：
// - 原生执行器：真实 PluginCatalog + PluginLifecycleManager +
//   OperationCoordinator（注入时钟）+ CommandRouter，按需激活后
//   经类型化路由 dispatch 执行夹具 Handler（与 T15 原生示例同构）；
// - 外部执行器：同一协调器代码路径（T20 ExternalPluginLifecycle-
//   Coordinator + ExternalCommandRouter + T17 RPC 通道）；单元
//   测试以内存 RPC 通道对驱动夹具插件上下文，生产装配以子进程
//   拉起本工具隐藏 `compliance-fixture` 子命令，两者共用同一
//   ComplianceChannelSession 适配器（仅 transport/handle 不同）；
// - 流式场景：宿主侧以 T22 BoundedStreamChannel / StreamRegistry
//   接收（慢消费者门控背压：首块挂起消费者，验证不丢块），完成
//   时以 lastSeq 校验收敛。注：T20 ExternalCommandRouter 本身不
//   分配流（streams 入参缺省空），故外部流式经协调器激活后由
//   会话直接 executeCommand 并在参数中分配宿主流，仍走同一
//   协调器/通道代码路径；
// - 资源场景：宿主装配 T23 引擎 + T24 ChunkedResourceHandler
//   （外部经 ExternalResourceInboundBridge 注册，插件不能自报
//   身份），夹具处理器经 SDK ResourceAccess 往返；
// - 超时场景：结果与注入时钟睡眠竞速，先到睡眠时经 call.cancel()
//   触发取消（外部经通道 task.cancel；原生经协调器登记），无挂起
//   泄漏；生产时钟为系统单调，测试假时钟立即推进。
// - 执行器本体已按执行器拆分至 ComplianceNativeExecutor.swift 与
//   ComplianceExternalExecutor.swift；本文件保留双执行器共享基础设施。

import CoreTypes
import Darwin
import ExtensionTransport
import Foundation
import PluginKernel
import PluginSDK

// MARK: - 确定性异步门闩与流收集器

/// 确定性异步门闩：等待者挂起直到打开（显式唤醒，绝不睡眠轮询）。
public final class ComplianceAsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpenFlag = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// 等待打开；已打开时立即返回。
    public func waitUntilOpen() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isOpenFlag || Task.isCancelled {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    /// 打开并唤醒全部等待者。
    public func openGate() {
        let pending = lock.withLock {
            isOpenFlag = true
            let current = waiters
            waiters.removeAll()
            return current
        }
        for waiter in pending { waiter.resume() }
    }

    /// 关闭（重置后等待者仍可等待下一次打开）。
    public func closeGate() {
        lock.lock()
        isOpenFlag = false
        lock.unlock()
    }
}

/// 流式正文收集器：记录顺序并可门控首块制造慢消费者背压。
public final class ComplianceStreamCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storedChunks: [String] = []
    private var gated = false
    private var blockedSignalled = false

    /// 慢消费者放行门（关闭时首块消费挂起）。
    public let releaseGate = ComplianceAsyncGate()
    /// 首块已被门控挂起的同步信号。
    public let firstBlockedGate = ComplianceAsyncGate()

    public init() {}

    /// 已收集分块（快照，按交付顺序）。
    public var chunks: [String] {
        lock.withLock { storedChunks }
    }

    /// 重置收集状态；gated 时首块消费挂起直至 release。
    public func reset(gated: Bool) {
        lock.lock()
        storedChunks.removeAll()
        blockedSignalled = false
        self.gated = gated
        lock.unlock()
        releaseGate.closeGate()
        if !gated { releaseGate.openGate() }
        firstBlockedGate.closeGate()
    }

    /// 消费一块正文（门控命中时先信号后挂起）。
    public func consume(_ text: String) async {
        let shouldBlock: Bool = lock.withLock {
            storedChunks.append(text)
            if gated, !blockedSignalled, storedChunks.count == 1 {
                blockedSignalled = true
                return true
            }
            return false
        }
        if shouldBlock {
            firstBlockedGate.openGate()
            await releaseGate.waitUntilOpen()
        }
    }

    /// 等待首块被门控挂起（背压确定性同步点）。
    public func waitFirstBlocked() async {
        await firstBlockedGate.waitUntilOpen()
    }

    /// 放行慢消费者。
    public func release() {
        releaseGate.openGate()
    }
}

// MARK: - 内置测试替身（工具内自带，不依赖测试目标）

/// 空服务客户端：夹具不依赖任何服务解析，恒 dependencyUnavailable。
public struct ComplianceEmptyServiceClients: ServiceClients {
    public init() {}

    public func client<I: Codable & Sendable, O: Codable & Sendable>(
        for selection: ServiceSelection, definition: ServiceDefinition<I, O>
    ) async throws -> any ServiceClient<I, O> {
        throw PluginError.dependencyUnavailable(
            "合规夹具不解析服务依赖：\(selection.providerID.rawValue)"
        )
    }
}

/// 静默配置访问：恒空快照（夹具不读设置；resolver 构造上下文用）。
public actor ComplianceQuietSettingsAccess: SettingsAccess {
    public init() {}

    public func snapshot(as route: SettingsRoute) async throws -> SettingsSnapshot {
        try SettingsSnapshot(route: route, revision: 0, values: .object([:]))
    }

    public func update(
        expectedRevision: Int64, values: JSONValue, for route: SettingsRoute
    ) async throws -> Int64 {
        throw PluginError.invalidState("合规夹具不支持配置写入")
    }
}

/// 未用资源访问替身：仅满足 resolver 构造上下文的 resources 字段
/// （真实资源操作由 ChunkedResourceHandler 直达引擎）。
public actor ComplianceUnusedResourceAccess: ResourceAccess {
    public init() {}

    private func unsupported() -> PluginError {
        PluginError.invalidState("上下文构造替身不支持资源访问")
    }

    public func create(
        _ request: ResourceCreateRequest, operation: any OperationContext
    ) async throws -> ResourceLease { throw unsupported() }

    public func read(
        _ request: ResourceReadRequest, operation: any OperationContext
    ) async throws -> ResourceReadChunk { throw unsupported() }

    public func write(
        _ request: ResourceWriteRequest, operation: any OperationContext
    ) async throws -> ResourceWriteConfirmation { throw unsupported() }

    public func seal(
        _ request: ResourceSealRequest, operation: any OperationContext
    ) async throws -> SealedResource { throw unsupported() }

    public func retain(
        _ request: ResourceRetainRequest, operation: any OperationContext
    ) async throws -> ResourceRetainedLease { throw unsupported() }

    public func release(
        _ request: ResourceReleaseRequest, operation: any OperationContext
    ) async throws -> Bool { throw unsupported() }
}

/// 线上上下文解析器：把资源 RPC 的线上上下文转成宿主静态上下文
/// （身份来自线上上下文交叉核对，插件不能自报身份）。
public struct ComplianceWireContextResolver: ChunkedOperationContextResolving {
    public init() {}

    public func resolveOperationContext(
        _ wireContext: OperationWireContext
    ) async throws -> any OperationContext {
        let settings = ComplianceQuietSettingsAccess()
        return try StaticOperationContext(
            identity: OperationIdentity(
                operationID: wireContext.operationID,
                parentOperationID: wireContext.parentOperationID
            ),
            runtime: RuntimeIdentity(
                sessionID: wireContext.sessionID,
                generation: wireContext.generation
            ),
            remainingBudgetMs: wireContext.remainingBudgetMs,
            events: SilentOperationEvents(),
            capabilities: UnroutedCapabilityClient(),
            resources: ComplianceUnusedResourceAccess(),
            settings: settings
        )
    }
}

// MARK: - 资源栈装配（T23 引擎 + T24 处理器）

/// 宿主资源栈：对象存储 + 租约追踪 + T23 引擎 + T24 处理器与入站桥。
public struct ComplianceResourceStack: Sendable {
    /// 资源对象存储。
    public let store: ResourceObjectStore
    /// 资源访问引擎。
    public let engine: KernelResourceAccess
    /// 分块资源处理器（外部入站面）。
    public let handler: ChunkedResourceHandler

    /// 入站资源桥（按插件身份绑定）。
    public func inboundBridge(pluginID: PluginID) -> ExternalResourceInboundBridge {
        ExternalResourceInboundBridge(handler: handler, pluginID: pluginID)
    }

    /// 装配资源栈；时钟可注入（测试假时钟 / 生产系统单调）。
    public static func make(
        pluginID: PluginID,
        operationClock: any OperationClock,
        leaseObserver: (any ResourceLeaseLifecycleObserver)? = nil
    ) throws -> ComplianceResourceStack {
        _ = pluginID
        let store = ResourceObjectStore(limits: .defaults, spillDirectoryURL: nil)
        let tracker = ResourceLeaseTracker(
            clock: operationClock,
            observer: leaseObserver,
            onLastReferenceRelease: { [store] resourceID in
                await store.destroy(resourceID: resourceID)
            }
        )
        let engine = KernelResourceAccess(store: store, tracker: tracker)
        let handler = try ChunkedResourceHandler(
            engine: engine,
            contextResolver: ComplianceWireContextResolver(),
            gate: nil,
            maxChunkBytes: ProtocolQuotas.maxChunkBytes
        )
        return ComplianceResourceStack(store: store, engine: engine, handler: handler)
    }

    /// 插件绑定访问（原生路由 resources 出口）。
    public func scopedAccess(pluginID: PluginID) -> ScopedResourceAccess {
        ScopedResourceAccess(pluginID: pluginID, engine: engine)
    }
}

// MARK: - ID 生成器与错误捕获助手

/// 线程安全操作 ID 生成器（宿主生成，带前缀避免计数串扰）。
public final class ComplianceOperationIDGenerator: @unchecked Sendable {
    private let prefix: String
    private let lock = NSLock()
    private var count = 0

    public init(prefix: String) {
        self.prefix = prefix
    }

    public func next() throws -> OperationID {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return try OperationID("\(prefix)-\(count)")
    }
}

/// 把 PluginError 捕获为观察失败（其余错误归协议类、进程提示另行标注）。
enum ComplianceResultCapture {
    static func observe(error: Error) -> ComplianceObserved {
        if let pluginError = error as? PluginError {
            return .failure(kind: pluginError.kind, hint: nil)
        }
        return .failure(kind: nil, hint: nil)
    }
}

// MARK: - 超时竞速（注入时钟缝隙）

/// 超时判定竞速：结果任务与时钟睡眠先到者胜出；睡眠先到时经取消
/// 路径驱动挂起处理器退出，再以真实终态分类（超时/取消均通过）。
@MainActor
enum ComplianceTimeoutRace {
    static func run(
        clock: any ComplianceClock,
        budgetMilliseconds: Int64,
        resultTask: Task<ComplianceObserved, Never>,
        cancel: @escaping () async -> Void
    ) async -> ComplianceObserved {
        enum FirstEvent {
            case result(ComplianceObserved)
            case slept
        }
        let sleepTask = Task {
            try? await clock.sleep(milliseconds: budgetMilliseconds)
        }
        let first: FirstEvent = await withTaskGroup(of: FirstEvent.self) { group in
            group.addTask { .result(await resultTask.value) }
            group.addTask {
                await sleepTask.value
                return .slept
            }
            let event = await group.next() ?? .slept
            group.cancelAll()
            return event
        }
        switch first {
        case .result(let observed):
            sleepTask.cancel()
            return observed
        case .slept:
            await cancel()
            return await resultTask.value
        }
    }
}

// MARK: - 断线信号传输包装

/// 宿主侧传输包装：读 EOF / 写故障 / 本地关闭时向会话适配器广播断线（单次）。
public final class ComplianceSignallingTransport: RPCFrameTransport, @unchecked Sendable {
    private let underlying: any RPCFrameTransport
    private let note: @Sendable (String) -> Void
    private let lock = NSLock()
    private var fired = false

    public init(
        underlying: any RPCFrameTransport,
        note: @escaping @Sendable (String) -> Void
    ) {
        self.underlying = underlying
        self.note = note
    }

    public func read() async throws -> Data? {
        let data = try await underlying.read()
        if data == nil { fire("传输 EOF") }
        return data
    }

    public func write(_ data: Data) async throws {
        do {
            try await underlying.write(data)
        } catch {
            fire("写端故障")
            throw error
        }
    }

    public func close() async {
        fire("本地关闭")
        await underlying.close()
    }

    private func fire(_ reason: String) {
        let shouldFire: Bool = lock.withLock {
            guard !fired else { return false }
            fired = true
            return true
        }
        if shouldFire { note(reason) }
    }
}

// MARK: - 通道会话适配器（T17 → T20，共用代码路径）

/// 把 BidirectionalRPCChannel 适配为 T20 ExternalPluginSessionProtocol：
/// 内存通道与真实子进程管道共用本类型（仅 transport/handle 不同）。
/// 传输错误归类：closed → disconnected；deadlineExceeded →
/// requestTimeout；对端结构化错误原样重抛 PluginError。
public actor ComplianceChannelSession: ExternalPluginSessionProtocol {
    public let sessionID: SessionID

    private let channel: BidirectionalRPCChannel
    private let initializeParams: JSONValue
    private let handle: (any ExternalProcessHandle)?
    private let terminateSleep: @Sendable (Int64) async -> Void

    private var disconnectHandlers: [@Sendable (String) async -> Void] = []
    private var terminated = false

    public init(
        channel: BidirectionalRPCChannel,
        sessionID: SessionID,
        initializeParams: JSONValue,
        handle: (any ExternalProcessHandle)? = nil,
        terminateSleep: @escaping @Sendable (Int64) async -> Void = { _ in }
    ) {
        self.channel = channel
        self.sessionID = sessionID
        self.initializeParams = initializeParams
        self.handle = handle
        self.terminateSleep = terminateSleep
    }

    /// 子进程 PID（真实进程场景；内存通道为 nil）。
    public func processIdentifierValue() -> Int32? {
        handle?.processIdentifier
    }

    /// 断线广播（由信号传输触发）。
    public func noteDisconnected(reason: String) {
        let handlers = disconnectHandlers
        for handler in handlers {
            Task { await handler(reason) }
        }
    }

    // MARK: ExternalPluginSessionProtocol

    public func initialize() async throws -> ExternalHandshakeSummary {
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.pluginInitialize.rawValue,
                params: initializeParams,
                lane: .control
            )
        } catch {
            throw Self.map(error)
        }
        let parsed: InitializeResult
        do {
            parsed = try InitializeResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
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

    public func activate(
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
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.pluginActivate.rawValue,
                params: params.jsonRepresentation,
                lane: .control
            )
        } catch {
            throw Self.map(error)
        }
        let parsed: ActivateResult
        do {
            parsed = try ActivateResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
        return ExternalActivationBindings(
            generation: parsed.generation,
            commandIDs: parsed.commandIDs,
            providerIDs: parsed.providerIDs
        )
    }

    public func deactivate(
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
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.pluginDeactivate.rawValue,
                params: params.jsonRepresentation,
                lane: .control
            )
        } catch {
            throw Self.map(error)
        }
        let parsed: DeactivateResult
        do {
            parsed = try DeactivateResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
        return ExternalDeactivationSummary(
            generation: parsed.generation,
            released: parsed.released,
            residuals: parsed.residuals.map(\.jsonRepresentation)
        )
    }

    public func healthSnapshot() async throws -> ExternalHealthSnapshot {
        let params = try HealthParams(
            json: .object(["sessionID": .string(sessionID.rawValue)]), path: .root
        )
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.pluginHealth.rawValue,
                params: params.jsonRepresentation,
                lane: .control
            )
        } catch {
            throw Self.map(error)
        }
        let parsed: HealthResult
        do {
            parsed = try HealthResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
        return ExternalHealthSnapshot(
            state: parsed.state,
            generation: parsed.generation,
            activeOperations: parsed.activeOperations,
            resourceCount: parsed.resourceCount
        )
    }

    public func executeCommand(
        _ params: CommandExecuteParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        _ = tracking
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.commandExecute.rawValue,
                params: params.jsonRepresentation
            )
        } catch {
            throw Self.map(error)
        }
        do {
            return try InvocationResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
    }

    public func invokeService(
        _ params: ServiceInvokeParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        _ = tracking
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.serviceInvoke.rawValue,
                params: params.jsonRepresentation
            )
        } catch {
            throw Self.map(error)
        }
        do {
            return try InvocationResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
    }

    public func cancelTask(_ params: TaskCancelParams) async throws -> TaskCancelResult {
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.taskCancel.rawValue,
                params: params.jsonRepresentation,
                lane: .control
            )
        } catch {
            throw Self.map(error)
        }
        do {
            return try TaskCancelResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
    }

    public func cancelRPC(
        _ requestID: RequestID, reason: String
    ) async throws -> ExternalRPCCancelOutcome {
        let outcome: BidirectionalRPCChannel.RPCCancelOutcome
        do {
            outcome = try await channel.cancelRequest(requestID, reason: reason)
        } catch {
            throw Self.map(error)
        }
        return ExternalRPCCancelOutcome(rawValue: outcome.rawValue) ?? .notFound
    }

    /// 终止回收：先关通道（stdin EOF 优雅停用），期限内未退出则
    /// SIGTERM→SIGKILL 并收割（真实进程；内存通道仅关通道）。
    public func terminate(gracePeriodMs: Int64) async {
        guard !terminated else { return }
        terminated = true
        await channel.close()
        guard let handle, handle.isRunning else { return }
        await terminateSleep(gracePeriodMs)
        if handle.isRunning {
            handle.sendSignal(SIGTERM)
            await terminateSleep(gracePeriodMs)
        }
        if handle.isRunning {
            handle.sendSignal(SIGKILL)
        }
        _ = await handle.waitUntilExit()
    }

    public func setInboundRequestHandler(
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

    public func setDisconnectHandler(
        _ handler: (@Sendable (String) async -> Void)?
    ) async {
        disconnectHandlers = handler.map { [$0] } ?? []
    }

    // MARK: 错误映射

    static func map(_ error: Error) -> Error {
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

    static func pluginError(from error: RPCResponseError) -> PluginError {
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

    static func rpcFailure(from pluginError: PluginError) throws -> RPCRequestFailure {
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
