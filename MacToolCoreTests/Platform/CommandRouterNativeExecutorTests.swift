//
// CommandRouterNativeExecutorTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T12 命令路由与原生执行器单元测试（docs/plugin-implementation-tasks.md
// T12；docs/plugin-sdk-protocol.md 第 5、8、9、12 节）：
// - start/dispatch 立即返回 OperationCall，不等待阻塞在 TaskBarrier
//   上的 Handler；
// - 未注册命令、未启用/已卸载/隔离态拒绝执行；激活卡在屏障（未完成
//   commit）时 Handler 绝不执行，放行后按需激活并交付结果；
// - dormant → active 按需激活后执行成功；
// - 输入/输出 Schema 违规各自返回结构化错误（输入从 start 抛出，
//   输出提交失败终态，非法输出绝不交付）；
// - 运行中停用/重启后旧代次 Handler 迟到结果不交付（staleGeneration）；
// - 取消 OperationCall.cancel() 触发执行期取消，ack 不伪造完成，
//   最终裁决为 cancelled 终态；
// - remainingBudgetMs 随虚拟时钟递减；超时按副作用类别裁决
//   （readOnly → deadlineExceeded；remoteMutation → outcomeUnknown）；
// - 会话并发键同键串行、异键并发；ResourceCounter.assertNoLeaks()
//   归零。
// 时间推进全部使用 T07 TestKit VirtualClock 与 TaskBarrier，
// 严禁真实 Task.sleep 与轮询。
//

import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 夹具常量

/// 路由测试夹具常量。
private enum RouterFixtureConstant {
    static let pluginID = "com.example.router"
    static let commandID = "com.example.router.normalize"
    static let settingsRoute = "com.example.router.general"
    static let sessionID = "session-router"
}

/// 命令输入/输出夹具。
private struct RouterCommandInput: Codable, Sendable, Equatable {
    let text: String
}

private struct RouterCommandOutput: Codable, Sendable, Equatable {
    let text: String
    let changed: Bool
}

/// 类型化 schema 夹具（与清单一致）。
private enum RouterSchema {
    static let inputSchema = JSONSchema(
        types: [.object],
        properties: ["text": JSONSchema(types: [.string])],
        required: ["text"],
        additionalProperties: false
    )

    /// 输出 schema：可选 maxLength（输出违规用例使用）。
    static func outputSchema(textMaxLength: Int?) -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "text": JSONSchema(types: [.string], maxLength: textMaxLength),
                "changed": JSONSchema(types: [.boolean])
            ],
            required: ["text", "changed"],
            additionalProperties: false
        )
    }
}

// MARK: - 测试 Handler

/// 测试命令处理器：每次执行先读剩余预算与配置快照，再到达以输入
/// 文本命名的屏障（测试确定性推进/放行），放行后再次读预算并返回。
/// 可配置返回违反 outputSchema 的输出。
private final class RouterTestHandler: CommandHandler, @unchecked Sendable {
    typealias Input = RouterCommandInput
    typealias Output = RouterCommandOutput

    private let barrier: TaskBarrier
    private let settingsRoute: SettingsRoute

    private let lock = NSLock()
    private var invalidOutput = false
    private var executeCount = 0
    private var readings: [Int64] = []
    private var settingsRevisions: [Int64] = []

    init(barrier: TaskBarrier, settingsRoute: SettingsRoute) {
        self.barrier = barrier
        self.settingsRoute = settingsRoute
    }

    // MARK: 配置与观测

    /// 置位后下一次执行返回违反 outputSchema 的输出。
    func setInvalidOutput(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        invalidOutput = value
    }

    /// 已执行的次数。
    var executionsCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return executeCount
    }

    /// 剩余预算读数快照（进入屏障前 + 放行后各一次）。
    func readingsSnapshot() -> [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return readings
    }

    /// 配置快照 revision 读数。
    func settingsRevisionsSnapshot() -> [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return settingsRevisions
    }

    // MARK: CommandHandler

    /// 同步记账助手（锁调用不直接出现在异步上下文）。
    private func recordEntry(reading: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        executeCount += 1
        readings.append(reading)
        return invalidOutput
    }

    /// 同步记账助手：记录配置快照版本与放行后剩余预算读数。
    private func recordSnapshot(revision: Int64, readingAfterRelease: Int64) {
        lock.lock()
        defer { lock.unlock() }
        settingsRevisions.append(revision)
        readings.append(readingAfterRelease)
    }

    func execute(
        _ input: RouterCommandInput, context: any OperationContext
    ) async throws -> RouterCommandOutput {
        let invalid = recordEntry(reading: context.remainingBudgetMs)

        // 配置快照语义：一次操作以一次快照为准。
        let snapshot = try await context.settings.snapshot(as: settingsRoute)

        // 以输入文本命名屏障阶段：同测试内多笔调用阶段确定。
        try await barrier.arriveAndWait(at: "exec:\(input.text)")

        recordSnapshot(
            revision: snapshot.revision,
            readingAfterRelease: context.remainingBudgetMs
        )
        // 非阻塞登记完成（测试可确定性等待 Handler 返回前状态）。
        barrier.arrive(at: "after:\(input.text)")

        if invalid {
            return RouterCommandOutput(text: "toolong-output-text", changed: true)
        }
        return RouterCommandOutput(text: input.text, changed: true)
    }
}

// MARK: - 模块与插件替身

/// 模块替身：把清单声明的命令绑定到注册器。
@MainActor
private final class RouterTestModule: PluginModule {
    private let handler: RouterTestHandler
    private let commandID: CommandID
    private let effect: EffectKind
    private let textMaxLength: Int?

    init(
        commandID: CommandID, effect: EffectKind,
        textMaxLength: Int?, handler: RouterTestHandler
    ) {
        self.handler = handler
        self.commandID = commandID
        self.effect = effect
        self.textMaxLength = textMaxLength
    }

    func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(
            CommandDefinition(
                id: commandID,
                inputSchema: RouterSchema.inputSchema,
                outputSchema: RouterSchema.outputSchema(textMaxLength: textMaxLength),
                effect: effect
            ),
            handler: handler
        )
    }
}

/// 插件本体替身：记录激活/停用；可选阻塞在激活屏障（未提交用例）。
@MainActor
private final class RouterTestPlugin: NativePlugin {
    private(set) var activateCalls = 0
    private(set) var deactivateReasons: [DeactivationReason] = []
    private let barrier: TaskBarrier?

    init(barrier: TaskBarrier? = nil) {
        self.barrier = barrier
    }

    func activate(context: any PluginContext) async throws {
        activateCalls += 1
        if let barrier {
            try await barrier.arriveAndWait(at: "activate")
        }
    }

    func deactivate(reason: DeactivationReason) async {
        deactivateReasons.append(reason)
    }
}

/// 实例创建计数器（MainActor）。
@MainActor
private final class RouterInstanceCounter {
    private(set) var count = 0

    func make(_ instance: NativePluginInstance) -> NativePluginInstance {
        count += 1
        return instance
    }
}

// MARK: - 虚拟时钟适配与观察者

/// 虚拟时钟期限句柄包装（OperationDeadlineHandle 适配）。
private struct RouterVirtualDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// T07 VirtualClock 到 OperationClock 的适配器（读数为虚拟毫秒）。
private struct RouterVirtualOperationClock: OperationClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        RouterVirtualDeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadlineMilliseconds,
            identifier: identifier,
            callback: fire
        ))
    }
}

/// 协调器观察者：终态记录 + ResourceCounter 记账（登记记 .task，
/// 终态提交核销）。
private final class RouterCountingObserver: OperationCoordinatorObserver, @unchecked Sendable {
    let counter: ResourceCounter

    private let lock = NSLock()
    private var committed: [OperationTerminalSnapshot] = []
    private var lateDrops: [OperationID] = []

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    func committedSnapshots() -> [OperationTerminalSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return committed
    }

    func lateDropCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return lateDrops.count
    }

    func operationDidStart(_ snapshot: OperationSnapshot) {
        counter.acquire(.task, identifier: snapshot.operationID.rawValue)
    }

    func operationDidCommitTerminal(_ snapshot: OperationTerminalSnapshot) {
        lock.lock()
        committed.append(snapshot)
        lock.unlock()
        counter.release(.task, identifier: snapshot.operationID.rawValue)
    }

    func operationDidDropLateResult(
        _ operationID: OperationID, attemptedStatus: OperationTerminalStatus
    ) {
        lock.lock()
        lateDrops.append(operationID)
        lock.unlock()
    }
}

/// 操作 ID 生成器（锁保护计数，任意域可调用）。
private final class RouterOperationIDGenerator: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() throws -> OperationID {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return try OperationID("op-\(count)")
    }
}

// MARK: - 夹具容器

/// 组装完成的路由夹具。
@MainActor
private struct RouterFixture {
    let catalog: PluginCatalog
    let manager: PluginLifecycleManager
    let coordinator: OperationCoordinator
    let router: CommandRouter
    let observer: RouterCountingObserver
    let pluginID: PluginID
    let commandID: CommandID
    let typedDefinition: CommandDefinition<RouterCommandInput, RouterCommandOutput>
}

// MARK: - 测试主体

@MainActor
final class CommandRouterNativeExecutorTests: XCTestCase {
    // MARK: 夹具构造

    /// 构造最小但完整的 inProcess 测试清单（结构与语义均可通过校验）。
    private func makeManifestJSON(
        commandID: String,
        effect: EffectKind,
        manifestTimeoutMs: Int?,
        outputTextMaxLength: Int?
    ) -> String {
        let effectClause = ", \"effect\": \"\(effect.rawValue)\""
        let timeoutClause = manifestTimeoutMs.map { ", \"timeoutMs\": \($0)" } ?? ""
        let maxLengthClause = outputTextMaxLength.map { ", \"maxLength\": \($0)" } ?? ""
        return #"""
        {
          "manifestVersion": 1,
          "id": "\#(RouterFixtureConstant.pluginID)",
          "name": "路由测试",
          "version": "1.0.0",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": {
            "mode": "inProcess",
            "module": "RouterTestModule",
            "entrySymbol": "router_test_entry"
          },
          "activation": ["onCommand:\#(commandID)"],
          "capabilities": [],
          "requires": [],
          "provides": [],
          "contributions": {
            "commands": [{
              "id": "\#(commandID)",
              "title": "路由测试命令",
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
                  "text": { "type": "string"\#(maxLengthClause) },
                  "changed": { "type": "boolean" }
                }
              }\#(effectClause)\#(timeoutClause)
            }]
          }
        }
        """#
    }

    /// 组装目录、生命周期管理器、协调器与路由。
    private func makeFixture(
        effect: EffectKind = .pure,
        manifestTimeoutMs: Int? = nil,
        outputTextMaxLength: Int? = nil,
        handler: RouterTestHandler,
        plugin: RouterTestPlugin,
        clock: VirtualClock,
        counter: ResourceCounter
    ) throws -> RouterFixture {
        let pluginID = try PluginID(RouterFixtureConstant.pluginID)
        let commandID = try CommandID(RouterFixtureConstant.commandID)
        let sessionID = try SessionID(RouterFixtureConstant.sessionID)

        let manifestJSON = makeManifestJSON(
            commandID: RouterFixtureConstant.commandID,
            effect: effect,
            manifestTimeoutMs: manifestTimeoutMs,
            outputTextMaxLength: outputTextMaxLength
        )
        let issues = ManifestValidator.validateManifest(manifestJSON)
        XCTAssertTrue(issues.isEmpty, "夹具清单应通过校验：\(issues)")
        let manifest = try PluginManifest(
            json: StrictJSON.parse(manifestJSON), path: .root
        )
        let catalog = PluginCatalog()
        try catalog.register(manifest)

        let settings = SettingsDouble(
            route: try SettingsRoute(RouterFixtureConstant.settingsRoute),
            revision: 1,
            values: .object(["collapseSpaces": .bool(true)])
        )
        let environment = PluginActivationEnvironment(
            settings: settings,
            services: ServiceClientsDouble()
        )
        let module = RouterTestModule(
            commandID: commandID,
            effect: effect,
            textMaxLength: outputTextMaxLength,
            handler: handler
        )
        let instanceCounter = RouterInstanceCounter()
        let manager = PluginLifecycleManager(
            sessionID: sessionID,
            catalog: catalog,
            environment: environment,
            makeInstance: { _ in
                instanceCounter.make(
                    NativePluginInstance(module: module, plugin: plugin)
                )
            }
        )

        let observer = RouterCountingObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: RouterVirtualOperationClock(clock: clock), observer: observer
        )
        let idGenerator = RouterOperationIDGenerator()
        let router = CommandRouter(
            catalog: catalog,
            lifecycle: manager,
            coordinator: coordinator,
            sessionID: sessionID,
            settings: settings,
            makeOperationID: { try idGenerator.next() }
        )

        let definition: CommandDefinition<RouterCommandInput, RouterCommandOutput> =
            CommandDefinition(
                id: commandID,
                inputSchema: RouterSchema.inputSchema,
                outputSchema: RouterSchema.outputSchema(textMaxLength: outputTextMaxLength),
                effect: effect
            )
        return RouterFixture(
            catalog: catalog,
            manager: manager,
            coordinator: coordinator,
            router: router,
            observer: observer,
            pluginID: pluginID,
            commandID: commandID,
            typedDefinition: definition
        )
    }

    /// 断言错误为 PluginError 且 kind 匹配。
    private func assertKind(
        _ error: Error, _ expected: PlatformErrorKind, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let pluginError = error as? PluginError else {
            XCTFail("\(message)：非 PluginError：\(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(pluginError.kind, expected, message, file: file, line: line)
    }

    // MARK: start 立即返回，不等待阻塞的 Handler

    func testTypedStartReturnsImmediatelyWithoutWaitingForHandler() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )

        try await fixture.manager.enable(pluginID: fixture.pluginID)

        // start 创建操作后立即返回句柄。
        let call = try await fixture.router.start(
            fixture.typedDefinition,
            input: RouterCommandInput(text: " hello "),
            options: try CallOptions(requestedTotalBudgetMs: 5_000)
        )
        try await barrier.waitForArrivals(1, at: "exec: hello ")
        // Handler 已到达屏障但未完成：start 未阻塞等待业务结果。
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 1)
        XCTAssertEqual(handler.executionsCount, 1)
        let activeState = fixture.manager.state(for: fixture.pluginID)
        XCTAssertEqual(activeState, .active)

        // 放行 → Handler 完成 → 类型化结果交付。
        barrier.release(phase: "exec: hello ")
        try await barrier.waitForArrivals(1, at: "after: hello ")
        let output = try await call.result()
        XCTAssertEqual(output, RouterCommandOutput(text: " hello ", changed: true))
        // 上下文快照语义：一次操作以一次快照为准（revision 来自存储）。
        XCTAssertEqual(handler.settingsRevisionsSnapshot(), [1])

        try counter.assertNoLeaks()
    }

    // MARK: 未注册 / 状态门禁

    func testUnregisteredCommandIsRejected() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )
        try await fixture.manager.enable(pluginID: fixture.pluginID)

        let unknown = try CommandID("com.example.router.unknown")
        do {
            _ = try fixture.router.dispatch(
                commandID: unknown,
                input: .object(["text": .string("x")]),
                options: try CallOptions(requestedTotalBudgetMs: 1_000)
            )
            XCTFail("未注册命令应被拒绝")
        } catch {
            assertKind(error, .invalidState, "未注册命令应抛 invalidState")
        }
        // 未创建操作、未执行 Handler、无资源泄漏。
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 0)
        XCTAssertEqual(handler.executionsCount, 0)
        try counter.assertNoLeaks()
    }

    func testDisabledPluginIsRejected() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )
        // 保持 disabled（未 enable）。
        do {
            _ = try fixture.router.dispatch(
                commandID: fixture.commandID,
                input: .object(["text": .string("x")]),
                options: try CallOptions(requestedTotalBudgetMs: 1_000)
            )
            XCTFail("未启用插件命令应被拒绝")
        } catch {
            assertKind(error, .invalidState, "未启用状态应抛 invalidState")
        }
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 0)
        try counter.assertNoLeaks()
    }

    // MARK: 未提交绑定不可执行；放行后按需激活交付

    func testUncommittedActivationDoesNotExecuteHandler() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-gate")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        // 激活事务卡在屏障：注册已暂存但绑定未提交。
        let fixture = try makeFixture(
            handler: handler,
            plugin: RouterTestPlugin(barrier: barrier),
            clock: clock, counter: counter
        )
        try await fixture.manager.enable(pluginID: fixture.pluginID)

        let activation = Task { try await fixture.manager.activate(pluginID: fixture.pluginID) }
        try await barrier.waitForArrivals(1, at: "activate")

        // 未提交绑定：dispatch 返回句柄，但 Handler 绝不执行。
        let call = try fixture.router.dispatch(
            commandID: fixture.commandID,
            input: .object(["text": .string("ok")]),
            options: try CallOptions(requestedTotalBudgetMs: 5_000)
        )
        XCTAssertEqual(handler.executionsCount, 0, "激活事务提交前 Handler 不可执行")
        XCTAssertEqual(barrier.arrivalCount(at: "exec:ok"), 0)

        // 放行激活 → 提交绑定 → 按需激活完成 → Handler 执行并交付。
        barrier.release(phase: "activate")
        try await barrier.waitForArrivals(1, at: "exec:ok")
        barrier.release(phase: "exec:ok")
        let output = try await call.result()
        if case .object(let object) = output {
            XCTAssertEqual(object["text"], .string("ok"))
            XCTAssertEqual(object["changed"], .bool(true))
        } else {
            XCTFail("输出应为对象：\(output)")
        }
        let activationResult = try await activation.value
        XCTAssertEqual(activationResult.generation.sequence, 1)
        try counter.assertNoLeaks()
    }

    // MARK: dormant → active 按需激活

    func testOnDemandActivationFromDormant() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )
        try await fixture.manager.enable(pluginID: fixture.pluginID)
        XCTAssertEqual(fixture.manager.state(for: fixture.pluginID), .dormant)

        // 休眠插件：dispatch 触发按需激活，不阻塞 start。
        let call = try fixture.router.dispatch(
            commandID: fixture.commandID,
            input: .object(["text": .string("dormant")]),
            options: try CallOptions(requestedTotalBudgetMs: 5_000)
        )
        try await barrier.waitForArrivals(1, at: "exec:dormant")
        barrier.release(phase: "exec:dormant")
        let output = try await call.result()
        if case .object(let object) = output {
            XCTAssertEqual(object["text"], .string("dormant"))
        } else {
            XCTFail("输出应为对象：\(output)")
        }
        XCTAssertEqual(fixture.manager.state(for: fixture.pluginID), .active)
        XCTAssertEqual(fixture.manager.generation(for: fixture.pluginID)?.sequence, 1)
        try counter.assertNoLeaks()
    }

    // MARK: 输入 Schema 违规：从 start 抛结构化错误

    func testInputSchemaViolationThrowsStructuredErrorFromStart() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )
        try await fixture.manager.enable(pluginID: fixture.pluginID)

        // 缺少必需属性 text（清单 inputSchema：required ["text"]，
        // additionalProperties false）。
        do {
            _ = try fixture.router.dispatch(
                commandID: fixture.commandID,
                input: .object(["wrong": .string("x")]),
                options: try CallOptions(requestedTotalBudgetMs: 1_000)
            )
            XCTFail("输入 Schema 违规应从 start 抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .businessFailure)
            XCTAssertEqual(error.outcome, .none)
            XCTAssertNotNil(error.details, "结构化错误应携带失败细节")
        }
        // 校验失败不创建操作、不执行 Handler。
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 0)
        XCTAssertEqual(handler.executionsCount, 0)
        try counter.assertNoLeaks()
    }

    // MARK: 输出 Schema 违规：结构化失败终态，非法输出不交付

    func testOutputSchemaViolationCommitsStructuredFailure() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            outputTextMaxLength: 4,
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )
        handler.setInvalidOutput(true)
        try await fixture.manager.enable(pluginID: fixture.pluginID)

        let call = try fixture.router.dispatch(
            commandID: fixture.commandID,
            input: .object(["text": .string("hi")]),
            options: try CallOptions(requestedTotalBudgetMs: 5_000)
        )
        try await barrier.waitForArrivals(1, at: "exec:hi")
        barrier.release(phase: "exec:hi")
        try await barrier.waitForArrivals(1, at: "after:hi")

        // 输出无效：提交结构化失败终态，绝不把非法输出交给调用方。
        do {
            _ = try await call.result()
            XCTFail("非法输出不应交付")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .businessFailure)
            XCTAssertTrue(error.message.contains("outputSchema"))
        }
        let committed = fixture.observer.committedSnapshots()
        XCTAssertEqual(committed.count, 1)
        XCTAssertEqual(committed.first?.status, .failed)
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 0)
        try counter.assertNoLeaks()
    }

    // MARK: 停用/重启后旧代次迟到结果不交付

    func testDeactivationAndRestartDropsLateHandlerResult() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )
        try await fixture.manager.enable(pluginID: fixture.pluginID)
        _ = try await fixture.manager.activate(pluginID: fixture.pluginID)
        let firstGeneration = fixture.manager.generation(for: fixture.pluginID)?.sequence
        XCTAssertEqual(firstGeneration, 1)

        let call = try fixture.router.dispatch(
            commandID: fixture.commandID,
            input: .object(["text": .string("late")]),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        try await barrier.waitForArrivals(1, at: "exec:late")

        // 运行中停用（清理干净 → dormant），再重启（新代次 gen-2）。
        _ = try await fixture.manager.deactivate(
            pluginID: fixture.pluginID, reason: .disabled
        )
        _ = try await fixture.manager.activate(pluginID: fixture.pluginID)
        XCTAssertEqual(fixture.manager.generation(for: fixture.pluginID)?.sequence, 2)

        // 放行旧代次 Handler：迟到结果绝不交付。
        barrier.release(phase: "exec:late")
        do {
            _ = try await call.result()
            XCTFail("旧代次 Handler 迟到结果不应交付")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .staleGeneration)
        }
        try counter.assertNoLeaks()
    }

    // MARK: 取消：ack 不伪造完成，裁决为 cancelled 终态

    func testCancelAcksWithoutFabricatingCompletion() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )
        try await fixture.manager.enable(pluginID: fixture.pluginID)

        let call = try fixture.router.dispatch(
            commandID: fixture.commandID,
            input: .object(["text": .string("cancel")]),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        try await barrier.waitForArrivals(1, at: "exec:cancel")

        // 取消确认：accepted 只代表收到取消信号，不是终态。
        let ack = try await call.cancel()
        XCTAssertEqual(ack, .accepted)

        // 协作取消传递到 Handler 的异步任务 → cancelled 终态裁决，
        // 绝不伪造成功完成。
        do {
            _ = try await call.result()
            XCTFail("取消后不应成功交付")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled)
        }
        let committed = fixture.observer.committedSnapshots()
        XCTAssertEqual(committed.count, 1)
        XCTAssertEqual(committed.first?.status, .cancelled)
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 0)
        try counter.assertNoLeaks()
    }

    // MARK: 剩余预算随虚拟时钟递减；readOnly 超时裁决

    func testRemainingBudgetDecreasesAndDeadlineAdjudicationForReadOnly() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )
        try await fixture.manager.enable(pluginID: fixture.pluginID)

        // 虚拟时钟从 0 起：申请 200ms → 截止期限 200ms。
        let call = try fixture.router.dispatch(
            commandID: fixture.commandID,
            input: .object(["text": .string("budget")]),
            options: try CallOptions(requestedTotalBudgetMs: 200)
        )
        try await barrier.waitForArrivals(1, at: "exec:budget")
        XCTAssertEqual(handler.readingsSnapshot(), [200], "进入 Handler 时的剩余预算")

        // 推进虚拟时钟越过期限：readOnly/pure → deadlineExceeded。
        clock.advance(toMilliseconds: 250)
        barrier.release(phase: "exec:budget")
        try await barrier.waitForArrivals(1, at: "after:budget")
        XCTAssertEqual(
            handler.readingsSnapshot(), [200, 0], "期限到达后剩余预算归零"
        )
        do {
            _ = try await call.result()
            XCTFail("期限到达后不应交付成功结果")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .deadlineExceeded)
            XCTAssertEqual(error.outcome, .none)
        }
        try counter.assertNoLeaks()
    }

    // MARK: remoteMutation 超时裁决 outcomeUnknown

    func testDeadlineAdjudicationOutcomeUnknownForRemoteMutation() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            effect: .remoteMutation,
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )
        try await fixture.manager.enable(pluginID: fixture.pluginID)

        let call = try fixture.router.dispatch(
            commandID: fixture.commandID,
            input: .object(["text": .string("remote")]),
            options: try CallOptions(requestedTotalBudgetMs: 100)
        )
        try await barrier.waitForArrivals(1, at: "exec:remote")

        // nonIdempotentWrite：期限到达且副作用结果不明 → outcomeUnknown，
        // 禁止自动重试。
        clock.advance(toMilliseconds: 150)
        do {
            _ = try await call.result()
            XCTFail("结果不明的超时不应交付成功结果")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .outcomeUnknown)
            XCTAssertEqual(error.outcome, .unknown)
        }
        barrier.release(phase: "exec:remote")
        try await barrier.waitForArrivals(1, at: "after:remote")
        let committed = fixture.observer.committedSnapshots()
        XCTAssertEqual(committed.first?.status, .outcomeUnknown)
        try counter.assertNoLeaks()
    }

    // MARK: 会话并发键串行排队（异键并发）

    func testSessionConcurrencyKeySerializesSameKey() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "router-exec")
        let counter = ResourceCounter()
        let settingsRoute = try SettingsRoute(RouterFixtureConstant.settingsRoute)
        let handler = RouterTestHandler(barrier: barrier, settingsRoute: settingsRoute)
        let fixture = try makeFixture(
            handler: handler, plugin: RouterTestPlugin(),
            clock: clock, counter: counter
        )
        try await fixture.manager.enable(pluginID: fixture.pluginID)

        let sameKeyOptions = try CallOptions(
            requestedTotalBudgetMs: 30_000, sessionConcurrencyKey: "session-a"
        )
        let otherKeyOptions = try CallOptions(
            requestedTotalBudgetMs: 30_000, sessionConcurrencyKey: "session-b"
        )
        let call1 = try fixture.router.dispatch(
            commandID: fixture.commandID,
            input: .object(["text": .string("first")]),
            options: sameKeyOptions
        )
        let call2 = try fixture.router.dispatch(
            commandID: fixture.commandID,
            input: .object(["text": .string("second")]),
            options: sameKeyOptions
        )
        let call3 = try fixture.router.dispatch(
            commandID: fixture.commandID,
            input: .object(["text": .string("third")]),
            options: otherKeyOptions
        )
        try await barrier.waitForArrivals(1, at: "exec:first")
        try await barrier.waitForArrivals(1, at: "exec:third")

        // 同键串行：第二笔未执行；异键并发：第三笔已执行。
        XCTAssertEqual(barrier.arrivalCount(at: "exec:second"), 0)

        barrier.release(phase: "exec:first")
        try await barrier.waitForArrivals(1, at: "exec:second")
        barrier.release(phase: "exec:second")
        barrier.release(phase: "exec:third")

        let out1 = try await call1.result()
        let out2 = try await call2.result()
        let out3 = try await call3.result()
        XCTAssertEqual(out1["text"], .string("first"))
        XCTAssertEqual(out2["text"], .string("second"))
        XCTAssertEqual(out3["text"], .string("third"))
        try counter.assertNoLeaks()
    }
}
