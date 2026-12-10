//
// ComplianceExternalExecutor.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T38 外部合规执行器（自 ComplianceExecutors.swift 按执行器拆分）：
// - 同一协调器代码路径（T20 ExternalPluginLifecycleCoordinator +
//   ExternalCommandRouter + T17 RPC 通道）；单元测试以内存 RPC 通道
//   对驱动夹具插件上下文，生产装配以子进程拉起本工具隐藏
//   `compliance-fixture` 子命令，两者共用 ComplianceChannelSession
//   适配器（仅 transport/handle 不同）；
// - 流式场景经协调器激活后由会话直接 executeCommand 并在参数中
//   分配宿主流，仍走同一协调器/通道代码路径（见执行器内注释）。
// 双执行器共享基础设施仍定义于 ComplianceExecutors.swift，同模块引用。

import CoreTypes
import Darwin
import ExtensionTransport
import Foundation
import PluginKernel
import PluginSDK

// MARK: - 外部执行器装配模式

/// 外部执行器会话工厂模式（仅传输载体不同，协调器路径共用）。
public enum ComplianceExternalSessionMode: Sendable {
    /// 内存 RPC 通道对（单元测试装配）。
    case memory
    /// 真实子进程（生产装配：本工具 compliance-fixture 入口）。
    case subprocess(executableURL: URL)
}

// MARK: - 外部执行器

/// 外部合规执行器：T20 生命周期协调器 + 命令路由 + T17 通道适配。
@MainActor
public final class ComplianceExternalExecutor: ComplianceExecutor {
    public let executorName = "external"

    /// 挂起进入信号（测试同步点）。
    public let hangGate = ComplianceAsyncGate()
    /// 流收集器（慢消费者门控）。
    public let streamCollector = ComplianceStreamCollector()
    /// 活跃操作数（终态收敛诊断）。
    public var activeOperationCount: Int { coordinator.activeOperationCount }

    private let pluginID: PluginID
    private let clock: any ComplianceClock
    private let mode: ComplianceExternalSessionMode
    private let coordinator: OperationCoordinator
    private let lifecycle: ExternalPluginLifecycleCoordinator
    private let router: ExternalCommandRouter
    private let resourceStack: ComplianceResourceStack
    private let streamRegistry = StreamRegistry()
    private let idGenerator = ComplianceOperationIDGenerator(prefix: "op-x")

    private var sessionSequence = 0
    private var streamOperationSequence = 0
    private var adapters: [ComplianceChannelSession] = []
    private var entryTasks: [Task<Void, Never>] = []

    private let streamContextLock = NSLock()
    private var lastStreamOperationID: OperationID?
    private var lastStreamID: StreamID?

    /// 弱引用盒（解耦协调器工厂对执行器的持有）。
    private final class ExecutorBox: @unchecked Sendable {
        weak var executor: ComplianceExternalExecutor?
    }

    public init(
        operationClock: any OperationClock,
        clock: any ComplianceClock,
        mode: ComplianceExternalSessionMode,
        operationObserver: (any OperationCoordinatorObserver)? = nil,
        leaseObserver: (any ResourceLeaseLifecycleObserver)? = nil
    ) throws {
        self.clock = clock
        self.mode = mode
        let pluginID = try PluginID(ComplianceFixtureIDs.pluginIDRaw)
        self.pluginID = pluginID

        let manifestIssues = ManifestValidator.validateManifest(
            ComplianceFixtureManifestBuilder.manifestJSON(mode: .process)
        )
        guard manifestIssues.isEmpty else {
            throw PluginError.invalidState(
                "合规夹具外部清单校验失败：\(manifestIssues.count) 项"
            )
        }
        let manifest = try ComplianceFixtureManifestBuilder.manifest(mode: .process)
        let catalog = PluginCatalog()
        try catalog.register(manifest)

        let coordinator = OperationCoordinator(
            clock: operationClock, observer: operationObserver
        )
        self.coordinator = coordinator

        let stack = try ComplianceResourceStack.make(
            pluginID: pluginID, operationClock: operationClock, leaseObserver: leaseObserver
        )
        self.resourceStack = stack

        let box = ExecutorBox()
        let lifecycle = ExternalPluginLifecycleCoordinator(
            catalog: catalog,
            operations: coordinator,
            makeSession: { _ in
                guard let executor = box.executor else {
                    throw PluginError.invalidState("合规外部执行器已释放")
                }
                return try await executor.makeSession()
            },
            settingsInbound: nil,
            deactivateGracePeriodMs: 200
        )
        self.lifecycle = lifecycle

        let generator = idGenerator
        self.router = ExternalCommandRouter(
            catalog: catalog,
            lifecycle: lifecycle,
            coordinator: coordinator,
            makeOperationID: { try generator.next() }
        )
        box.executor = self
    }

    public func prepare() throws {
        try lifecycle.enable(pluginID: pluginID)
    }

    public func shutdown() async {
        _ = try? await lifecycle.deactivate(pluginID: pluginID, reason: .disabled)
        for adapter in adapters {
            await adapter.terminate(gracePeriodMs: 100)
        }
        for task in entryTasks {
            await task.value
        }
        adapters.removeAll()
        entryTasks.removeAll()
    }

    public func run(scenario: ComplianceScenario) async -> ComplianceObserved {
        switch scenario.kind {
        case .stream:
            return await runStreamScenario(scenario: scenario)
        case .timeout:
            return await runTimeoutScenario(scenario: scenario)
        case .echo, .denied, .resource:
            return await dispatchObserved(scenario: scenario)
        }
    }

    // MARK: 会话工厂（内存 / 子进程共用同一适配器代码路径）

    func makeSession() async throws -> any ExternalPluginSessionProtocol {
        switch mode {
        case .memory:
            return try await makeMemorySession()
        case .subprocess(let executableURL):
            return try await makeSubprocessSession(executableURL: executableURL)
        }
    }

    private func makeMemorySession() async throws -> any ExternalPluginSessionProtocol {
        let pair = InMemoryRPCTransportPair()
        let descriptor = try ComplianceFixtureDescriptorFactory.makeDescriptor()
        let entry = ExternalPluginProcessEntry(
            descriptor: descriptor,
            transport: pair.remote,
            makeInstance: { try ComplianceFixtureDescriptorFactory.makeInstance() },
            logHandler: { _ in }
        )
        sessionSequence += 1
        let adapter = try await makeAdapter(
            transport: pair.local, handle: nil, sequence: sessionSequence
        )
        adapters.append(adapter)
        entryTasks.append(Task { await entry.run() })
        return adapter
    }

    private func makeSubprocessSession(
        executableURL: URL
    ) async throws -> any ExternalPluginSessionProtocol {
        let spec = try ExternalProcessSpec(
            executableURL: executableURL,
            arguments: ["compliance-fixture"]
        )
        let stderrBuffer = try BoundedStderrBuffer(
            byteLimit: ExternalProcessSpec.defaultStderrLimitBytes
        )
        let launch = try await FoundationProcessLauncher().launch(spec) { data in
            stderrBuffer.append(data)
        }
        sessionSequence += 1
        let adapter = try await makeAdapter(
            transport: launch.transport,
            handle: launch.handle,
            sequence: sessionSequence
        )
        adapters.append(adapter)
        return adapter
    }

    /// 共用装配：信号传输 → 通道 → 适配器（流/进度/资源处理先注册）。
    private func makeAdapter(
        transport: any RPCFrameTransport,
        handle: (any ExternalProcessHandle)?,
        sequence: Int
    ) async throws -> ComplianceChannelSession {
        let sessionID = try SessionID("session-compliance-ext-\(sequence)")
        final class AdapterBox: @unchecked Sendable {
            weak var adapter: ComplianceChannelSession?
        }
        let box = AdapterBox()
        let signalling = ComplianceSignallingTransport(underlying: transport) { reason in
            Task { await box.adapter?.noteDisconnected(reason: reason) }
        }
        let channel = BidirectionalRPCChannel(
            identifier: "compliance-host-\(sequence)",
            transport: signalling,
            limits: .standard,
            controlPolicy: .standard
        )
        let adapter = ComplianceChannelSession(
            channel: channel,
            sessionID: sessionID,
            initializeParams: .object([
                "pluginID": .string(ComplianceFixtureIDs.pluginIDRaw),
                "sessionID": .string(sessionID.rawValue),
                "protocolVersions": .array([.number(.int(1))]),
                "hostAPI": .string("1.0.0"),
                "requiredFeatures": .array([.string("typedCommands")]),
                "optionalFeatures": .array([.string("streamAppend")]),
                "limits": NegotiationLimits.defaults.jsonRepresentation
            ]),
            handle: handle,
            terminateSleep: { [clock] milliseconds in
                try? await clock.sleep(milliseconds: milliseconds)
            }
        )
        box.adapter = adapter

        let collector = streamCollector
        let registry = streamRegistry
        let hangGate = self.hangGate
        await channel.setRequestHandler(
            ProtocolMethod.streamAppend.rawValue
        ) { [weak self] request in
            guard let self else {
                throw PluginError.invalidState("合规外部执行器已释放")
            }
            do {
                return try await self.handleStreamAppend(request.params)
            } catch let pluginError as PluginError {
                _ = collector
                _ = registry
                _ = hangGate
                throw try ComplianceChannelSession.rpcFailure(from: pluginError)
            }
        }
        await channel.setNotificationHandler(
            ProtocolMethod.taskProgress.rawValue
        ) { notification in
            if case .object(let object) = notification.params,
                case .string(let message)? = object["message"],
                message == ComplianceFixtureIDs.hangEnteredMessage {
                hangGate.openGate()
            }
        }
        await resourceStack.inboundBridge(pluginID: pluginID).register(on: adapter)
        await channel.start()
        return adapter
    }

    /// 宿主流分配记录（流场景 finish 校验用）。
    private func recordStreamContext(operationID: OperationID, streamID: StreamID) {
        streamContextLock.lock()
        lastStreamOperationID = operationID
        lastStreamID = streamID
        streamContextLock.unlock()
    }

    private func recordedStreamContext() -> (operationID: OperationID, streamID: StreamID)? {
        streamContextLock.lock()
        defer { streamContextLock.unlock() }
        guard let operationID = lastStreamOperationID, let streamID = lastStreamID else {
            return nil
        }
        return (operationID, streamID)
    }

    /// stream.append 入站统一入口（T22 StreamRegistry 归属核验 + ack）。
    private func handleStreamAppend(_ params: JSONValue) async throws -> JSONValue {
        let parsed = try StreamAppendParams(json: params, path: .root)
        let streamID = parsed.streamID
        let operationID = parsed.context.operationID
        if !streamRegistry.streamIDs(operationID: operationID).contains(streamID) {
            let collector = streamCollector
            _ = try streamRegistry.allocate(
                streamID: streamID,
                operationID: operationID
            ) { _, text in
                await collector.consume(text)
            }
        }
        recordStreamContext(operationID: operationID, streamID: streamID)
        let ack = try await streamRegistry.handleStreamAppend(parsed)
        return ack.jsonRepresentation
    }

    // MARK: 常规派发（经 T20 路由）

    private func dispatchObserved(scenario: ComplianceScenario) async -> ComplianceObserved {
        let options: CallOptions
        do {
            options = try CallOptions(
                requestedTotalBudgetMs: scenario.budgetMilliseconds
            )
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        do {
            let call = try router.dispatch(
                commandID: scenario.commandID, input: scenario.input, options: options
            )
            let value = try await call.result()
            return .success(value: value, chunks: [], lastSeq: nil)
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
    }

    // MARK: 流式场景（协调器激活后会话直接执行并分配宿主流）

    private func runStreamScenario(scenario: ComplianceScenario) async -> ComplianceObserved {
        streamCollector.reset(gated: true)
        let lease: ExternalActivationLease
        do {
            lease = try await lifecycle.activateIfNeeded(pluginID: pluginID)
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        streamOperationSequence += 1
        let operationID: OperationID
        let streamID: StreamID
        do {
            operationID = try OperationID(
                "op-compliance-stream-\(streamOperationSequence)"
            )
            streamID = try StreamID(ComplianceFixtureIDs.streamIDRaw)
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        let wireContext = OperationWireContext(
            sessionID: lease.sessionID,
            generation: lease.generation.token,
            operationID: operationID,
            remainingBudgetMs: scenario.budgetMilliseconds
        )
        let params: CommandExecuteParams
        do {
            params = try ExternalInvocationParams.makeCommandParams(
                context: wireContext,
                commandID: scenario.commandID,
                input: scenario.input,
                streams: [
                    StreamDescriptor(
                        streamID: streamID,
                        mediaType: ComplianceFixtureIDs.streamMediaType
                    )
                ]
            )
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        let session = lease.session
        let resultTask = Task { () async -> ComplianceObserved in
            do {
                let result = try await session.executeCommand(
                    params, tracking: ExternalRequestTracking()
                )
                let lastSeq = result.streams.first?.lastSeq
                return .success(value: result.output, chunks: [], lastSeq: lastSeq)
            } catch let error as PluginError {
                return .failure(kind: error.kind, hint: nil)
            } catch {
                return .failure(kind: nil, hint: nil)
            }
        }
        await streamCollector.waitFirstBlocked()
        streamCollector.release()
        let observed = await resultTask.value
        guard case .success(let value, _, let resultLastSeq) = observed else {
            return observed
        }
        do {
            try await streamRegistry.finish(
                streamID: streamID,
                operationID: operationID,
                lastSeq: Int64(scenario.expectedChunks.count)
            )
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        let lastSeq = streamRegistry.lastDeliveredSeq(
            streamID: streamID, operationID: operationID
        ) ?? resultLastSeq
        recordStreamContext(operationID: operationID, streamID: streamID)
        _ = recordedStreamContext()
        return .success(
            value: value,
            chunks: streamCollector.chunks,
            lastSeq: lastSeq
        )
    }

    // MARK: 超时场景（注入时钟竞速；外部挂起经通道取消）

    private func runTimeoutScenario(scenario: ComplianceScenario) async -> ComplianceObserved {
        hangGate.closeGate()
        let options: CallOptions
        do {
            options = try CallOptions(
                requestedTotalBudgetMs: scenario.budgetMilliseconds
            )
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        let call: ExternalOperationCall<JSONValue>
        do {
            call = try router.dispatch(
                commandID: scenario.commandID, input: scenario.input, options: options
            )
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        let resultTask = Task { () async -> ComplianceObserved in
            do {
                let value = try await call.result()
                return .success(value: value, chunks: [], lastSeq: nil)
            } catch {
                return ComplianceResultCapture.observe(error: error)
            }
        }
        return await ComplianceTimeoutRace.run(
            clock: clock,
            budgetMilliseconds: scenario.budgetMilliseconds,
            resultTask: resultTask,
            cancel: { _ = try? await call.cancel() }
        )
    }
}
