//
// ComplianceNativeExecutor.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T38 原生合规执行器（自 ComplianceExecutors.swift 按执行器拆分）：
// - 真实 PluginCatalog + PluginLifecycleManager + OperationCoordinator
//   （注入时钟）+ CommandRouter，按需激活后经类型化路由 dispatch
//   执行夹具 Handler（与 T15 原生示例同构）；
// - 原生事件出口 ComplianceNativeEvents 同文件：进度同步到挂起门闩，
//   流追加路由到当前 BoundedStreamChannel。
// 双执行器共享基础设施（门闩、流收集器、资源栈、超时竞速、通道会话
// 适配器）仍定义于 ComplianceExecutors.swift，同模块引用。

import CoreTypes
import Darwin
import ExtensionTransport
import Foundation
import PluginKernel
import PluginSDK

// MARK: - 原生执行上下文出口（事件）

/// 原生事件出口：进度同步到挂起门闩；流追加路由到当前 BoundedStreamChannel。
public final class ComplianceNativeEvents: OperationEvents, @unchecked Sendable {
    /// 流正文收集器（与通道消费回调共用）。
    public let collector: ComplianceStreamCollector
    /// 挂起进入信号门。
    public let hangGate: ComplianceAsyncGate

    private let lock = NSLock()
    private var currentChannelStorage: BoundedStreamChannel?

    public init(collector: ComplianceStreamCollector, hangGate: ComplianceAsyncGate) {
        self.collector = collector
        self.hangGate = hangGate
    }

    /// 当前流场景通道（执行器装配/回收时设置）。
    public var currentChannel: BoundedStreamChannel? {
        get { lock.withLock { currentChannelStorage } }
        set { lock.withLock { currentChannelStorage = newValue } }
    }

    public func progress(_ event: ProgressEvent) async {
        if event.message == ComplianceFixtureIDs.hangEnteredMessage {
            hangGate.openGate()
        }
    }

    public func append(_ text: String, to stream: StreamID) async throws {
        guard let channel = currentChannel else {
            throw PluginError.invalidState(
                "合规原生执行器无活动流通道，拒绝追加：\(stream.rawValue)"
            )
        }
        guard channel.streamID == stream else {
            throw PluginError.invalidState(
                "流与当前通道不匹配：\(stream.rawValue)",
                operationID: channel.operationID
            )
        }
        _ = try await channel.append(text, awaitDelivery: true)
    }
}

// MARK: - 原生执行器

/// 原生合规执行器：真实命令路由 + 生命周期 + 协调器（注入时钟）。
@MainActor
public final class ComplianceNativeExecutor: ComplianceExecutor {
    public let executorName = "native"

    /// 挂起进入信号（测试同步点）。
    public let hangGate = ComplianceAsyncGate()
    /// 流收集器（慢消费者门控）。
    public let streamCollector = ComplianceStreamCollector()
    /// 活跃操作数（终态收敛诊断）。
    public var activeOperationCount: Int { coordinator.activeOperationCount }

    private let pluginID: PluginID
    private let clock: any ComplianceClock
    private let coordinator: OperationCoordinator
    private let manager: PluginLifecycleManager
    private let router: CommandRouter
    private let events: ComplianceNativeEvents
    private let idGenerator = ComplianceOperationIDGenerator(prefix: "op-n")

    public init(
        operationClock: any OperationClock,
        clock: any ComplianceClock,
        operationObserver: (any OperationCoordinatorObserver)? = nil,
        leaseObserver: (any ResourceLeaseLifecycleObserver)? = nil
    ) throws {
        self.clock = clock
        let pluginID = try PluginID(ComplianceFixtureIDs.pluginIDRaw)
        self.pluginID = pluginID

        let manifestIssues = ManifestValidator.validateManifest(
            ComplianceFixtureManifestBuilder.manifestJSON(mode: .inProcess)
        )
        guard manifestIssues.isEmpty else {
            throw PluginError.invalidState(
                "合规夹具原生清单校验失败：\(manifestIssues.count) 项"
            )
        }
        let manifest = try ComplianceFixtureManifestBuilder.manifest(mode: .inProcess)
        let catalog = PluginCatalog()
        try catalog.register(manifest)

        let settingsStore = PluginSettingsStore()
        let environment = PluginActivationEnvironment(
            settings: settingsStore,
            services: ComplianceEmptyServiceClients()
        )
        let sessionID = try SessionID("session-compliance-native")
        let manager = PluginLifecycleManager(
            sessionID: sessionID,
            catalog: catalog,
            environment: environment,
            makeInstance: { _ in
                let module = try ComplianceFixturePluginModule()
                return NativePluginInstance(module: module, plugin: ComplianceFixturePlugin())
            }
        )
        self.manager = manager

        let coordinator = OperationCoordinator(
            clock: operationClock, observer: operationObserver
        )
        self.coordinator = coordinator

        let collector = streamCollector
        let events = ComplianceNativeEvents(collector: collector, hangGate: hangGate)
        self.events = events

        let stack = try ComplianceResourceStack.make(
            pluginID: pluginID, operationClock: operationClock, leaseObserver: leaseObserver
        )
        let generator = idGenerator
        self.router = CommandRouter(
            catalog: catalog,
            lifecycle: manager,
            coordinator: coordinator,
            sessionID: sessionID,
            settings: settingsStore,
            makeOperationID: { try generator.next() },
            events: events,
            resources: stack.scopedAccess(pluginID: pluginID)
        )
    }

    public func prepare() async throws {
        _ = try await manager.enable(pluginID: pluginID)
    }

    public func shutdown() async {
        _ = try? await manager.deactivate(pluginID: pluginID, reason: .disabled)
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

    // MARK: 常规派发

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

    // MARK: 流式场景（慢消费者背压）

    private func runStreamScenario(scenario: ComplianceScenario) async -> ComplianceObserved {
        streamCollector.reset(gated: true)
        let streamID: StreamID
        do {
            streamID = try StreamID(ComplianceFixtureIDs.streamIDRaw)
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        let operationID: OperationID
        do {
            operationID = try OperationID("op-compliance-stream-native")
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        let collector = streamCollector
        let channel: BoundedStreamChannel
        do {
            channel = try BoundedStreamChannel(
                streamID: streamID,
                operationID: operationID,
                capacity: 1,
                consumer: { _, text in await collector.consume(text) }
            )
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        events.currentChannel = channel
        defer { events.currentChannel = nil }

        let task = Task { await self.dispatchObserved(scenario: scenario) }
        await streamCollector.waitFirstBlocked()
        streamCollector.release()
        let observed = await task.value

        guard case .success(let value, _, _) = observed else { return observed }
        do {
            try await channel.finish(lastSeq: Int64(scenario.expectedChunks.count))
        } catch {
            return ComplianceResultCapture.observe(error: error)
        }
        return .success(
            value: value,
            chunks: streamCollector.chunks,
            lastSeq: channel.lastDeliveredSeq
        )
    }

    // MARK: 超时场景（注入时钟竞速）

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
        let call: RoutedOperationCall<JSONValue>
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
