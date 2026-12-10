//
// PluginLifecycleStateMachineTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T10 插件生命周期状态机单元测试（docs/plugin-implementation-tasks.md
// T10；docs/plugin-development.md 第 10 节）：
// - 状态守卫与按需激活：未启用/未登记/运行中卸载均拒绝；enable →
//   dormant → activate 发布绑定与代次；active 重复激活幂等；
// - 单飞并发合并：多路并发激活只创建 1 个实例、发布同一代次；
// - 激活中停用回滚：卡在 TaskBarrier 的激活被取消，绑定不暴露、
//   ResourceCounter 资源归零（assertNoLeaks）；
// - 连续启停与失败重试：代次严格单调递增且无重复运行实例；
// - 释放失败与清理期限超时（VirtualClock）触发
//   ScopeCloseReport.isClean == false，进入隔离失败态并拒绝再激活；
// - disable / remove 的状态守卫与幂等语义。
// 时间推进全部使用 T07 TestKit VirtualClock 与 TaskBarrier，
// 严禁真实 Task.sleep 与轮询。
//

import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 夹具常量

/// 生命周期测试夹具常量。
private enum LifecycleFixture {
    static let pluginIDRaw = "com.example.lifecycle"
    static let commandIDRaw = "com.example.lifecycle.run"
    static let settingsRouteRaw = "com.example.lifecycle.general"
    static let sessionIDRaw = "session-lifecycle"
}

/// 命令输入/输出夹具。
private struct LifecycleTestInput: Codable, Sendable, Equatable {
    let text: String
}

private struct LifecycleTestOutput: Codable, Sendable, Equatable {
    let text: String
    let changed: Bool
}

/// 类型化 schema 夹具。
private enum LifecycleSchema {
    static let inputSchema = JSONSchema(
        types: [.object],
        properties: ["text": JSONSchema(types: [.string])],
        required: ["text"],
        additionalProperties: false
    )
    static let outputSchema = JSONSchema(
        types: [.object],
        properties: [
            "text": JSONSchema(types: [.string]),
            "changed": JSONSchema(types: [.boolean])
        ],
        required: ["text", "changed"],
        additionalProperties: false
    )
}

/// 回显处理器：绑定完整性所需的命令实现。
private struct LifecycleEchoHandler: CommandHandler {
    func execute(
        _ input: LifecycleTestInput, context: any OperationContext
    ) async throws -> LifecycleTestOutput {
        LifecycleTestOutput(text: input.text, changed: false)
    }
}

// MARK: - 实例工厂计数器

/// 实例创建计数器（MainActor）：记录每次工厂调用并支持注入式失败。
@MainActor
private final class LifecycleInstanceCounter {
    private(set) var createdPluginIDs: [String] = []
    private(set) var instances: [NativePluginInstance] = []
    private(set) var creationFailures = 0
    /// 置位后下一次工厂调用抛错并自动复位（失败重试用例）。
    var failNextCreation = false

    var count: Int { createdPluginIDs.count }

    func make(_ rawPluginID: String, instance: NativePluginInstance) throws
        -> NativePluginInstance {
        if failNextCreation {
            failNextCreation = false
            creationFailures += 1
            throw PluginError.businessFailure("注入的实例创建失败：\(rawPluginID)")
        }
        createdPluginIDs.append(rawPluginID)
        instances.append(instance)
        return instance
    }

    /// 最近创建的插件本体替身（按测试需要断言激活/停用记录）。
    var lastPlugin: LifecycleTestPlugin? {
        instances.last?.plugin as? LifecycleTestPlugin
    }
}

// MARK: - 模块与插件替身

/// 模块替身：把清单声明的命令绑定到注册器（记录调用次数）。
@MainActor
private final class LifecycleTestModule: PluginModule {
    private(set) var registerCalls = 0
    private let definition: CommandDefinition<LifecycleTestInput, LifecycleTestOutput>

    init(commandIDRaw: String) throws {
        definition = CommandDefinition(
            id: try CommandID(commandIDRaw),
            inputSchema: LifecycleSchema.inputSchema,
            outputSchema: LifecycleSchema.outputSchema,
            effect: .pure
        )
    }

    func register(in registrar: any PluginRegistrar) throws {
        registerCalls += 1
        try registrar.command(definition, handler: LifecycleEchoHandler())
    }
}

/// 插件本体替身：激活可登记带释放器的租约令牌，可阻塞在屏障。
@MainActor
private final class LifecycleTestPlugin: NativePlugin {
    /// 释放器行为（配合 T07 ResourceCounter / 屏障与续体容器）。
    enum ReleaserBehavior {
        /// 不登记令牌。
        case none
        /// 正常释放（联动 ResourceCounter 记账与核销）。
        case counting(ResourceCounter, identifier: String)
        /// 释放器立即抛错（残留 → 隔离失败态）。
        case throwing
        /// 释放器挂起等待放行（期限超时 → 残留 → 隔离失败态）。
        case hanging(ContinuationBox, ResourceCounter, identifier: String)
    }

    private(set) var activateCalls = 0
    private(set) var deactivateReasons: [DeactivationReason] = []
    private let barrier: TaskBarrier?
    private let releaserBehavior: ReleaserBehavior

    init(barrier: TaskBarrier? = nil, releaserBehavior: ReleaserBehavior = .none) {
        self.barrier = barrier
        self.releaserBehavior = releaserBehavior
    }

    func activate(context: any PluginContext) async throws {
        activateCalls += 1
        switch releaserBehavior {
        case .none:
            break
        case .counting(let counter, let identifier):
            counter.acquire(.lease, identifier: identifier)
            try await trackLease(
                in: context, identifier: identifier,
                releaser: { [counter] in
                    counter.release(.lease, identifier: identifier)
                }
            )
        case .throwing:
            try await trackLease(
                in: context, identifier: "release-fail-lease",
                releaser: {
                    throw PluginError.businessFailure("释放器执行失败")
                }
            )
        case .hanging(let box, let counter, let identifier):
            counter.acquire(.lease, identifier: identifier)
            try await trackLease(
                in: context, identifier: identifier,
                releaser: { [box] in
                    await withCheckedContinuation {
                        (continuation: CheckedContinuation<Void, Never>) in
                        box.store(continuation)
                    }
                }
            )
        }
        if let barrier {
            try await barrier.arriveAndWait(at: "activate")
        }
    }

    func deactivate(reason: DeactivationReason) async {
        deactivateReasons.append(reason)
    }

    /// 登记带释放器的租约令牌（内核测试替身使用受管作用域具体类型
    /// 关联释放器；公开协议 track(token:) 不携带释放器）。
    private func trackLease(
        in context: any PluginContext,
        identifier: String,
        releaser: @escaping @Sendable () async throws -> Void
    ) async throws {
        let token = try ScopeTrackedToken(kind: .lease, identifier: identifier)
        guard let managed = context.scope as? ManagedPluginScope else {
            throw PluginError.invalidState("激活上下文作用域不是受管作用域")
        }
        try await managed.track(token: token, releaser: releaser)
    }
}

// MARK: - 测试主体

@MainActor
final class PluginLifecycleStateMachineTests: XCTestCase {
    // MARK: 夹具

    private var resourceCounter = ResourceCounter()

    /// 构造最小但完整的 inProcess 测试清单（结构与语义均可通过校验）。
    private func makeManifest(
        pluginID: String = LifecycleFixture.pluginIDRaw,
        commandID: String = LifecycleFixture.commandIDRaw
    ) throws -> PluginManifest {
        let json = #"""
        {
          "manifestVersion": 1,
          "id": "\#(pluginID)",
          "name": "生命周期测试",
          "version": "1.0.0",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": {
            "mode": "inProcess",
            "module": "LifecycleTestModule",
            "entrySymbol": "lifecycle_test_entry"
          },
          "activation": ["onCommand:\#(commandID)"],
          "capabilities": [],
          "requires": [],
          "provides": [],
          "contributions": {
            "commands": [{
              "id": "\#(commandID)",
              "title": "测试命令",
              "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["text"],
                "properties": { "text": { "type": "string" } }
              },
              "outputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["text", "changed"],
                "properties": {
                  "text": { "type": "string" },
                  "changed": { "type": "boolean" }
                }
              }
            }]
          }
        }
        """#
        let issues = ManifestValidator.validateManifest(json)
        XCTAssertTrue(issues.isEmpty, "夹具清单应通过校验：\(issues)")
        return try PluginManifest(json: StrictJSON.parse(json), path: .root)
    }

    /// 构造状态机与实例计数器；makePlugin 在每次工厂调用时创建插件替身。
    private func makeManager(
        catalog: PluginCatalog,
        instanceCounter: LifecycleInstanceCounter,
        scopeObserver: (any ManagedScopeReclaimObserver)? = nil,
        makePlugin: @escaping @MainActor () throws -> LifecycleTestPlugin
    ) throws -> PluginLifecycleManager {
        let environment = PluginActivationEnvironment(
            settings: SettingsDouble(
                route: try SettingsRoute(LifecycleFixture.settingsRouteRaw),
                revision: 1,
                values: .object([:])
            ),
            services: ServiceClientsDouble()
        )
        let factory: @MainActor @Sendable (PluginManifest) throws -> NativePluginInstance = {
            manifest in
            guard let commandRaw = manifest.contributions.commands.first?.id.rawValue else {
                throw PluginError.invalidState("夹具清单缺少命令声明")
            }
            let module = try LifecycleTestModule(commandIDRaw: commandRaw)
            let plugin = try makePlugin()
            return try instanceCounter.make(
                manifest.id.rawValue,
                instance: NativePluginInstance(module: module, plugin: plugin)
            )
        }
        return PluginLifecycleManager(
            sessionID: try SessionID(LifecycleFixture.sessionIDRaw),
            catalog: catalog,
            environment: environment,
            makeInstance: factory,
            scopeObserver: scopeObserver
        )
    }

    /// 构造注入虚拟时钟与屏障的清理期限：注册定时器后向屏障登记到达，
    /// 测试以 waitForArrivals 确定性确认"期限已注册"再推进时钟。
    private func makeDeadline(
        clock: VirtualClock, barrier: TaskBarrier, milliseconds: Int64 = 250
    ) -> ScopeCleanupDeadline {
        ScopeCleanupDeadline(milliseconds: milliseconds) { delay, label, fire in
            let timer = clock.scheduleTimer(
                afterMilliseconds: delay, identifier: label, callback: fire
            )
            barrier.arrive(at: label)
            return VirtualDeadlineHandle(timer: timer)
        }
    }

    /// 断言错误为 PluginError(kind: .invalidState)。
    private func assertInvalidState(
        _ error: Error, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let pluginError = error as? PluginError else {
            XCTFail("\(message)：非 PluginError：\(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(pluginError.kind, .invalidState, message, file: file, line: line)
    }

    // MARK: 状态守卫与按需激活

    func testStateGuardsAndOnDemandActivation() async throws {
        let pluginID = try PluginID(LifecycleFixture.pluginIDRaw)
        let unknownID = try PluginID("com.example.unknown")
        let catalog = PluginCatalog()
        try catalog.register(try makeManifest())
        let instanceCounter = LifecycleInstanceCounter()
        let manager = try makeManager(
            catalog: catalog, instanceCounter: instanceCounter,
            makePlugin: { LifecycleTestPlugin() }
        )

        // 未登记插件：查询 nil、激活拒绝。
        XCTAssertNil(manager.record(for: unknownID))
        do {
            _ = try await manager.activate(pluginID: unknownID)
            XCTFail("未登记插件激活应被拒绝")
        } catch {
            assertInvalidState(error, "未登记插件应抛 invalidState")
        }

        // 未启用状态：激活拒绝。
        XCTAssertEqual(manager.state(for: pluginID), .disabled)
        do {
            _ = try await manager.activate(pluginID: pluginID)
            XCTFail("未启用插件激活应被拒绝")
        } catch {
            assertInvalidState(error, "未启用状态应抛 invalidState")
        }

        // enable → dormant → activate → active：发布绑定与代次。
        let enabled = try await manager.enable(pluginID: pluginID)
        XCTAssertEqual(enabled.state, .dormant)
        let result = try await manager.activate(pluginID: pluginID)
        XCTAssertEqual(result.pluginID, pluginID)
        XCTAssertEqual(result.generation.sequence, 1)
        XCTAssertEqual(
            result.commandIDs, [try CommandID(LifecycleFixture.commandIDRaw)]
        )
        XCTAssertEqual(manager.state(for: pluginID), .active)
        XCTAssertEqual(
            manager.bindings(for: pluginID)?.commandIDs, result.commandIDs
        )
        XCTAssertEqual(manager.generation(for: pluginID), result.generation)

        // active 重复激活幂等：不创建新实例、代次不变。
        let again = try await manager.activateIfNeeded(pluginID: pluginID)
        XCTAssertEqual(again.generation, result.generation)
        XCTAssertEqual(instanceCounter.count, 1)
        // activateIfNeeded 语义同 activate（含幂等路径）。

        // 运行中卸载拒绝。
        do {
            _ = try await manager.remove(pluginID: pluginID)
            XCTFail("运行中卸载应被拒绝")
        } catch {
            assertInvalidState(error, "运行中卸载应抛 invalidState")
        }
        XCTAssertEqual(instanceCounter.count, 1)
    }

    // MARK: 单飞并发合并

    func testSingleFlightCoalescesConcurrentActivations() async throws {
        let pluginID = try PluginID(LifecycleFixture.pluginIDRaw)
        let catalog = PluginCatalog()
        try catalog.register(try makeManifest())
        let instanceCounter = LifecycleInstanceCounter()
        let barrier = TaskBarrier(name: "single-flight")
        let manager = try makeManager(
            catalog: catalog, instanceCounter: instanceCounter,
            makePlugin: { LifecycleTestPlugin(barrier: barrier) }
        )
        try await manager.enable(pluginID: pluginID)

        // 8 路并发触发激活：合并为同一次启动。
        var callers: [Task<PluginActivationResult, Error>] = []
        for _ in 0..<8 {
            callers.append(Task { try await manager.activate(pluginID: pluginID) })
        }
        try await barrier.waitForArrivals(1, at: "activate")
        // 到达屏障即证明插件 activate 只被调用了一次（单实例）。
        XCTAssertEqual(instanceCounter.count, 1)
        XCTAssertEqual(instanceCounter.lastPlugin?.activateCalls, 1)
        barrier.release(phase: "activate")

        var results: [PluginActivationResult] = []
        for caller in callers {
            results.append(try await caller.value)
        }
        XCTAssertEqual(results.count, 8)
        let first = results[0]
        XCTAssertEqual(first.generation.sequence, 1)
        for result in results {
            XCTAssertEqual(result.generation, first.generation, "并发激活应发布同一代次")
        }
        XCTAssertEqual(instanceCounter.count, 1)
        XCTAssertEqual(instanceCounter.lastPlugin?.activateCalls, 1)
        let lastModule = instanceCounter.instances.last?.module as? LifecycleTestModule
        XCTAssertEqual(lastModule?.registerCalls, 1)

        // 全部返回后 active：重复激活幂等（不再创建实例）。
        let again = try await manager.activate(pluginID: pluginID)
        XCTAssertEqual(again.generation, first.generation)
        XCTAssertEqual(instanceCounter.count, 1)
    }

    // MARK: 激活中停用回滚

    func testDeactivateDuringActivationUnwindsWithoutExposingBindings() async throws {
        let pluginID = try PluginID(LifecycleFixture.pluginIDRaw)
        resourceCounter = ResourceCounter()
        let catalog = PluginCatalog()
        try catalog.register(try makeManifest())
        let instanceCounter = LifecycleInstanceCounter()
        let barrier = TaskBarrier(name: "cancel-during-activation")
        let leaseIdentifier = "cancel-activation-lease"
        let manager = try makeManager(
            catalog: catalog, instanceCounter: instanceCounter,
            scopeObserver: CounterScopeObserver(counter: resourceCounter),
            makePlugin: {
                LifecycleTestPlugin(
                    barrier: barrier,
                    releaserBehavior: .counting(self.resourceCounter, identifier: leaseIdentifier)
                )
            }
        )
        try await manager.enable(pluginID: pluginID)

        // 激活卡在屏障：starting 状态不暴露绑定。
        let activation = Task { try await manager.activate(pluginID: pluginID) }
        try await barrier.waitForArrivals(1, at: "activate")
        XCTAssertEqual(manager.state(for: pluginID), .starting)
        XCTAssertNil(manager.bindings(for: pluginID))

        // starting 中触发停用：取消激活流程并等待展开。
        let stopTask = Task {
            try await manager.deactivate(pluginID: pluginID, reason: .disabled, deadline: nil)
        }
        barrier.release(phase: "activate")
        let record = try await stopTask.value
        XCTAssertEqual(record.state, .dormant)
        XCTAssertFalse(record.isQuarantined)
        XCTAssertNil(record.committedBindings)
        XCTAssertTrue(record.lastCloseReport?.isClean ?? false)

        // 激活调用方收到取消语义错误。
        do {
            _ = try await activation.value
            XCTFail("激活应被停用请求取消")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled)
        } catch {
            XCTFail("非 PluginError：\(error)")
        }

        // 无重复实例；插件以停用原因完成 deactivate 清理。
        XCTAssertEqual(instanceCounter.count, 1)
        XCTAssertEqual(instanceCounter.lastPlugin?.activateCalls, 1)
        XCTAssertEqual(instanceCounter.lastPlugin?.deactivateReasons, [.disabled])

        // 统一回收：租约释放、资源归零。
        assertNoLeaks(resourceCounter, "激活中停用后资源应归零")

        // 清理干净可再激活：代次递增、新实例。
        let result = try await manager.activate(pluginID: pluginID)
        XCTAssertEqual(result.generation.sequence, 2)
        XCTAssertEqual(instanceCounter.count, 2)
        XCTAssertEqual(manager.state(for: pluginID), .active)
    }

    // MARK: 连续启停与失败重试

    func testConsecutiveCyclesAndFailureRetryKeepGenerationMonotonic() async throws {
        let pluginID = try PluginID(LifecycleFixture.pluginIDRaw)
        resourceCounter = ResourceCounter()
        let catalog = PluginCatalog()
        try catalog.register(try makeManifest())
        let instanceCounter = LifecycleInstanceCounter()
        let leaseIdentifier = "cycle-lease"
        let manager = try makeManager(
            catalog: catalog, instanceCounter: instanceCounter,
            scopeObserver: CounterScopeObserver(counter: resourceCounter),
            makePlugin: {
                LifecycleTestPlugin(
                    releaserBehavior: .counting(self.resourceCounter, identifier: leaseIdentifier)
                )
            }
        )
        try await manager.enable(pluginID: pluginID)

        // 两轮完整启停：代次 1、2；每轮仅一个运行实例、绑定随停用清除。
        for expectedSequence in Int64(1)...2 {
            let result = try await manager.activate(pluginID: pluginID)
            XCTAssertEqual(result.generation.sequence, expectedSequence)
            XCTAssertEqual(manager.state(for: pluginID), .active)
            XCTAssertNotNil(manager.bindings(for: pluginID))
            let stopped = try await manager.deactivate(pluginID: pluginID, reason: .idle)
            XCTAssertEqual(stopped.state, .dormant)
            XCTAssertNil(manager.bindings(for: pluginID))
        }
        XCTAssertEqual(instanceCounter.count, 2)

        // 失败重试：注入工厂失败 → failed（不隔离）；再次激活代次继续递增。
        instanceCounter.failNextCreation = true
        do {
            _ = try await manager.activate(pluginID: pluginID)
            XCTFail("注入失败应使激活抛错")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .businessFailure)
        }
        let failedRecord = manager.record(for: pluginID)
        XCTAssertEqual(failedRecord?.state, .failed)
        XCTAssertFalse(failedRecord?.isQuarantined ?? true)
        XCTAssertEqual(failedRecord?.generation?.sequence, 3)
        XCTAssertEqual(instanceCounter.creationFailures, 1)

        let retried = try await manager.activate(pluginID: pluginID)
        XCTAssertEqual(retried.generation.sequence, 4)
        XCTAssertEqual(instanceCounter.count, 3)
        XCTAssertEqual(manager.state(for: pluginID), .active)
        // 无重复运行实例：三个实例各自的 activate 都只执行一次。
        for instance in instanceCounter.instances {
            let plugin = instance.plugin as? LifecycleTestPlugin
            XCTAssertEqual(plugin?.activateCalls, 1)
        }

        // 收尾停用：回收干净、资源归零。
        let stopped = try await manager.deactivate(pluginID: pluginID, reason: .idle)
        XCTAssertEqual(stopped.state, .dormant)
        assertNoLeaks(resourceCounter, "连续启停后资源应归零")
    }

    // MARK: 释放失败 → 原生残留隔离

    func testReleaseFailureQuarantinesAndBlocksReactivation() async throws {
        let pluginID = try PluginID(LifecycleFixture.pluginIDRaw)
        let catalog = PluginCatalog()
        try catalog.register(try makeManifest())
        let instanceCounter = LifecycleInstanceCounter()
        let manager = try makeManager(
            catalog: catalog, instanceCounter: instanceCounter,
            makePlugin: { LifecycleTestPlugin(releaserBehavior: .throwing) }
        )
        try await manager.enable(pluginID: pluginID)
        _ = try await manager.activate(pluginID: pluginID)
        XCTAssertEqual(manager.state(for: pluginID), .active)

        // 释放器抛错 → 回收报告不干净 → 隔离失败态。
        let record = try await manager.deactivate(pluginID: pluginID, reason: .idle)
        XCTAssertEqual(record.state, .failed)
        XCTAssertTrue(record.isQuarantined)
        XCTAssertFalse(record.lastCloseReport?.isClean ?? true)
        XCTAssertEqual(record.lastCloseReport?.residuals.first?.kind, "lease")

        // 隔离态：activate / activateIfNeeded / enable 一律拒绝。
        do {
            _ = try await manager.activate(pluginID: pluginID)
            XCTFail("隔离态再激活应被拒绝")
        } catch {
            assertInvalidState(error, "隔离态激活应抛 invalidState")
        }
        do {
            _ = try await manager.activateIfNeeded(pluginID: pluginID)
            XCTFail("隔离态按需激活应被拒绝")
        } catch {
            assertInvalidState(error, "隔离态按需激活应抛 invalidState")
        }
        do {
            _ = try await manager.enable(pluginID: pluginID)
            XCTFail("隔离态启用应被拒绝")
        } catch {
            assertInvalidState(error, "隔离态启用应抛 invalidState")
        }

        // 卸载是隔离态的出路之一。
        let removed = try await manager.remove(pluginID: pluginID)
        XCTAssertEqual(removed.state, .removed)
    }

    // MARK: 清理期限超时 → 原生残留隔离

    func testCleanupDeadlineTimeoutQuarantinesViaVirtualClock() async throws {
        let pluginID = try PluginID(LifecycleFixture.pluginIDRaw)
        resourceCounter = ResourceCounter()
        let catalog = PluginCatalog()
        try catalog.register(try makeManifest())
        let instanceCounter = LifecycleInstanceCounter()
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "cleanup-timeout")
        let box = ContinuationBox()
        let leaseIdentifier = "timeout-lease"
        let manager = try makeManager(
            catalog: catalog, instanceCounter: instanceCounter,
            makePlugin: {
                LifecycleTestPlugin(
                    releaserBehavior: .hanging(
                        box, self.resourceCounter, identifier: leaseIdentifier
                    )
                )
            }
        )
        try await manager.enable(pluginID: pluginID)
        _ = try await manager.activate(pluginID: pluginID)

        // 停用挂起在释放器期限上：确认期限已注册后推进虚拟时钟触发超时。
        let stopTask = Task {
            try await manager.deactivate(
                pluginID: pluginID,
                reason: .idle,
                deadline: makeDeadline(clock: clock, barrier: barrier)
            )
        }
        try await barrier.waitForArrivals(1, at: "releaser-\(leaseIdentifier)")
        clock.advance(byMilliseconds: 300)
        let record = try await stopTask.value
        XCTAssertEqual(record.state, .failed)
        XCTAssertTrue(record.isQuarantined)
        XCTAssertFalse(record.lastCloseReport?.isClean ?? true)
        XCTAssertEqual(record.lastCloseReport?.residuals.first?.kind, "lease")
        XCTAssertEqual(record.lastCloseReport?.residuals.first?.count, 1)
        // 残留事实保留在记账中（租约未释放）。
        XCTAssertEqual(resourceCounter.activeCount(.lease), 1)

        // 隔离态拒绝再激活。
        do {
            _ = try await manager.activate(pluginID: pluginID)
            XCTFail("隔离态再激活应被拒绝")
        } catch {
            assertInvalidState(error, "隔离态激活应抛 invalidState")
        }

        // 放行挂起的释放器（期限已判残留，隔离保持）。
        box.resume()
    }

    // MARK: disable / remove 守卫与幂等

    func testDisableRemoveGuardsAndIdempotency() async throws {
        let pluginID = try PluginID(LifecycleFixture.pluginIDRaw)
        let catalog = PluginCatalog()
        try catalog.register(try makeManifest())
        let instanceCounter = LifecycleInstanceCounter()
        let manager = try makeManager(
            catalog: catalog, instanceCounter: instanceCounter,
            makePlugin: { LifecycleTestPlugin() }
        )
        try await manager.enable(pluginID: pluginID)
        _ = try await manager.activate(pluginID: pluginID)

        // 运行中卸载拒绝；disable 触发停用后落 disabled。
        do {
            _ = try await manager.remove(pluginID: pluginID)
            XCTFail("运行中卸载应被拒绝")
        } catch {
            assertInvalidState(error, "运行中卸载应抛 invalidState")
        }
        let disabled = try await manager.disable(pluginID: pluginID)
        XCTAssertEqual(disabled.state, .disabled)
        XCTAssertEqual(instanceCounter.lastPlugin?.deactivateReasons, [.disabled])
        // disabled 重复停用幂等。
        let again = try await manager.disable(pluginID: pluginID)
        XCTAssertEqual(again.state, .disabled)

        // remove（disabled）→ removed；重复卸载幂等。
        let removed = try await manager.remove(pluginID: pluginID)
        XCTAssertEqual(removed.state, .removed)
        let removedAgain = try await manager.remove(pluginID: pluginID)
        XCTAssertEqual(removedAgain.state, .removed)

        // removed 终态守卫：activate / enable / disable 拒绝。
        do {
            _ = try await manager.activate(pluginID: pluginID)
            XCTFail("已卸载插件激活应被拒绝")
        } catch {
            assertInvalidState(error, "已卸载激活应抛 invalidState")
        }
        do {
            _ = try await manager.enable(pluginID: pluginID)
            XCTFail("已卸载插件启用应被拒绝")
        } catch {
            assertInvalidState(error, "已卸载启用应抛 invalidState")
        }
        do {
            _ = try await manager.disable(pluginID: pluginID)
            XCTFail("已卸载插件停用应被拒绝")
        } catch {
            assertInvalidState(error, "已卸载停用应抛 invalidState")
        }

        // removed 状态重复停用幂等（无运行实例，不创建新实例）。
        let idleStop = try await manager.deactivate(pluginID: pluginID, reason: .idle)
        XCTAssertEqual(idleStop.state, .removed)
        XCTAssertEqual(instanceCounter.count, 1)
    }
}
