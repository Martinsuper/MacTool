//
// SwiftExternalPluginEntryTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T19 Swift 外部插件入口测试（docs/plugin-implementation-tasks.md T19；
// docs/plugin-sdk-protocol.md 第 3、4、6、7、8、9 节）：
// - 未握手 / 握手后未激活直接调用命令 → invalidState 拒绝且 Handler 未运行；
// - 正常握手 → plugin.activate → 命令成功（含经反向 RPC 读取宿主
//   settings.snapshot、task.progress 通知）→ plugin.deactivate 清理；
// - 激活部分失败：作用域令牌与后台任务登记后抛错 → 全部回滚回收、
//   后续业务仍被拒绝，ResourceCounter 归零；
// - task.cancel 与 rpc.cancel 协作取消阻塞中的 Handler；
// - stdin EOF（对端 deliverEOF / 关闭 Pipe 写端）→ run() 自动完成
//   作用域/实例清理并干净返回；
// - 真实 Pipe（PipeFrameTransport.makeCrossedPair）完整流程逐字节经
//   ContentLengthFrameReader 读取，全部字节 100% 为合法 RPC 帧、
//   零非帧日志污染（finishAtEOF + 字节记账双重验证）；
// - 全程零真实 Task.sleep：阻塞用 TaskBarrier，结尾 assertNoLeaks()。
//

import ExtensionTransport
import Foundation
import PluginSDK
import XCTest

// MARK: - 夹具常量与小工具盒

private enum EntryFixture {
    static let pluginIDRaw = "com.example.entry"
    static let commandIDRaw = "com.example.entry.echo"
    static let settingsRouteRaw = "com.example.entry.general"
    static let sessionIDRaw = "session-entry"
    static let generationIDRaw = "gen-entry"
}

private final class EntryIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0

    func increment() {
        lock.lock()
        stored += 1
        lock.unlock()
    }

    func get() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private final class EntryStringListBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func append(_ value: String) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

// MARK: - 命令类型与处理器

private struct EntryEchoInput: Codable, Sendable, Equatable {
    let text: String
}

private struct EntryEchoOutput: Codable, Sendable, Equatable {
    let text: String
    let settingEnabled: Bool
}

/// 回显处理器：正常路径发进度并经反向 RPC 读取宿主配置；
/// text == "block" 时卡在屏障等待取消（取消确定性测试）。
private struct EntryEchoHandler: CommandHandler {
    typealias Input = EntryEchoInput
    typealias Output = EntryEchoOutput

    let executions: EntryIntBox
    let barrier: TaskBarrier

    func execute(
        _ input: EntryEchoInput, context: any OperationContext
    ) async throws -> EntryEchoOutput {
        executions.increment()
        if input.text == "block" {
            try await barrier.arriveAndWait(at: "handler-block")
            try context.checkCancellation()
            return EntryEchoOutput(text: input.text, settingEnabled: false)
        }
        await context.events.progress(try ProgressEvent(message: "working"))
        let snapshot = try await context.settings.snapshot(
            as: try SettingsRoute(EntryFixture.settingsRouteRaw)
        )
        return EntryEchoOutput(
            text: input.text,
            settingEnabled: snapshot.bool("enabled") ?? false
        )
    }
}

// MARK: - 模块与插件替身

@MainActor
private final class EntryTestModule: PluginModule {
    private let definition: CommandDefinition<EntryEchoInput, EntryEchoOutput>
    private let executions: EntryIntBox
    private let barrier: TaskBarrier

    init(executions: EntryIntBox, barrier: TaskBarrier) throws {
        self.executions = executions
        self.barrier = barrier
        definition = CommandDefinition(
            id: try CommandID(EntryFixture.commandIDRaw),
            inputSchema: JSONSchema(
                types: [.object],
                properties: ["text": JSONSchema(types: [.string])],
                required: ["text"],
                additionalProperties: false
            ),
            outputSchema: JSONSchema(
                types: [.object],
                properties: [
                    "text": JSONSchema(types: [.string]),
                    "settingEnabled": JSONSchema(types: [.boolean])
                ],
                required: ["text", "settingEnabled"],
                additionalProperties: false
            ),
            effect: .pure
        )
    }

    func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(
            definition,
            handler: EntryEchoHandler(executions: executions, barrier: barrier)
        )
    }
}

/// 插件替身：激活时读取插件级配置、登记带释放器的租约令牌并启动
/// 阻塞屏障的受管后台任务；partialFailure 在登记后抛错（回滚用例）。
@MainActor
private final class EntryTestPlugin: NativePlugin {
    enum Behavior: Sendable {
        case normal
        case partialFailure
    }

    private let behavior: Behavior
    private let counter: ResourceCounter
    private let barrier: TaskBarrier
    private let reasons: EntryStringListBox
    private let activateCalls: EntryIntBox

    init(
        behavior: Behavior,
        counter: ResourceCounter,
        barrier: TaskBarrier,
        reasons: EntryStringListBox,
        activateCalls: EntryIntBox
    ) {
        self.behavior = behavior
        self.counter = counter
        self.barrier = barrier
        self.reasons = reasons
        self.activateCalls = activateCalls
    }

    func activate(context: any PluginContext) async throws {
        activateCalls.increment()
        // 插件级配置读取（经反向 RPC 的合成操作上下文）。
        _ = try await context.settings.snapshot(
            as: try SettingsRoute(EntryFixture.settingsRouteRaw)
        )
        guard let scope = context.scope as? ProcessPluginScope else {
            throw PluginError.invalidState("激活上下文作用域不是 ProcessPluginScope")
        }

        if behavior == .partialFailure {
            counter.acquire(.lease, identifier: "partial-lease")
            let token = try ScopeTrackedToken(kind: .lease, identifier: "partial-lease")
            try await scope.track(token: token, releaser: { [counter] in
                _ = counter.release(.lease, identifier: "partial-lease")
            })
            counter.acquire(.task, identifier: "partial-task")
            try await scope.spawnManagedTask(identifier: "partial-task") { [counter, barrier] in
                defer { _ = counter.release(.task, identifier: "partial-task") }
                _ = try? await barrier.arriveAndWait(at: "partial-task")
            }
            throw PluginError.businessFailure("注入的激活失败（部分登记后抛错）")
        }

        counter.acquire(.lease, identifier: "entry-lease")
        let token = try ScopeTrackedToken(kind: .lease, identifier: "entry-lease")
        try await scope.track(token: token, releaser: { [counter] in
            _ = counter.release(.lease, identifier: "entry-lease")
        })
        counter.acquire(.task, identifier: "entry-bg-task")
        try await scope.spawnManagedTask(identifier: "entry-bg-task") { [counter, barrier] in
            defer { _ = counter.release(.task, identifier: "entry-bg-task") }
            _ = try? await barrier.arriveAndWait(at: "entry-bg")
        }
    }

    func deactivate(reason: DeactivationReason) async {
        reasons.append(reason.rawValue)
    }
}

// MARK: - 测试主体

final class SwiftExternalPluginEntryTests: XCTestCase {
    // MARK: 辅助

    /// 记账式并发任务（与 BidirectionalRPCTests 同模式）。
    private func spawn<T: Sendable>(
        _ counter: ResourceCounter,
        identifier: String,
        _ body: @escaping @Sendable () async throws -> T
    ) -> Task<T, Error> {
        counter.acquire(.task, identifier: identifier)
        return Task.detached {
            do {
                let result = try await body()
                counter.release(.task, identifier: identifier)
                return result
            } catch {
                counter.release(.task, identifier: identifier)
                throw error
            }
        }
    }

    private func wireContext(
        operationID: String = "op-1",
        generation: String = EntryFixture.generationIDRaw
    ) throws -> JSONValue {
        OperationWireContext(
            sessionID: try SessionID(EntryFixture.sessionIDRaw),
            generation: try GenerationID(generation),
            operationID: try OperationID(operationID),
            remainingBudgetMs: 30_000
        ).jsonRepresentation
    }

    private func initializeParams() throws -> JSONValue {
        .object([
            "pluginID": .string(EntryFixture.pluginIDRaw),
            "sessionID": .string(EntryFixture.sessionIDRaw),
            "protocolVersions": .array([.number(.int(1))]),
            "hostAPI": .string("1.0.0"),
            "requiredFeatures": .array([]),
            "optionalFeatures": .array([.string("typedCommands")]),
            "limits": NegotiationLimits.defaults.jsonRepresentation
        ])
    }

    private func activateParams() -> JSONValue {
        .object([
            "sessionID": .string(EntryFixture.sessionIDRaw),
            "generation": .string(EntryFixture.generationIDRaw),
            "grantedCapabilities": .array([])
        ])
    }

    private func deactivateParams(reason: String = "disabled") -> JSONValue {
        .object([
            "sessionID": .string(EntryFixture.sessionIDRaw),
            "generation": .string(EntryFixture.generationIDRaw),
            "reason": .string(reason)
        ])
    }

    private func commandParams(text: String, operationID: String = "op-1") throws -> JSONValue {
        .object([
            "context": try wireContext(operationID: operationID),
            "commandID": .string(EntryFixture.commandIDRaw),
            "input": .object(["text": .string(text)])
        ])
    }

    /// 断言调用以结构化 RPC 错误失败（保留 code + kind）。
    private func assertRPCFailure(
        code: Int,
        kind: PlatformErrorKind,
        _ body: () async throws -> JSONValue
    ) async {
        do {
            _ = try await body()
            XCTFail("应以结构化错误失败（code \(code) / kind \(kind.rawValue)）")
        } catch let error as RPCResponseError {
            XCTAssertEqual(error.code, code)
            XCTAssertEqual(error.response.error?.errorData?.kind, kind)
        } catch {
            XCTFail("错误类型不符（期望 RPCResponseError \(code)）：\(error)")
        }
    }

    private func makeEntry(
        transport: any RPCFrameTransport,
        behavior: EntryTestPlugin.Behavior,
        counter: ResourceCounter,
        barrier: TaskBarrier,
        executions: EntryIntBox,
        reasons: EntryStringListBox,
        activateCalls: EntryIntBox
    ) async throws -> ExternalPluginProcessEntry {
        let descriptor = ExternalPluginDescriptor(
            identity: PluginIdentity(
                pluginID: try PluginID(EntryFixture.pluginIDRaw),
                pluginVersion: try SemanticVersion(parsing: "1.0.0")
            ),
            supportedProtocolVersions: [.v1],
            supportedFeatures: ["typedCommands"],
            limits: .defaults,
            serviceContracts: [],
            declaredCommandIDs: [try CommandID(EntryFixture.commandIDRaw)],
            declaredServices: []
        )
        let factory: ExternalPluginInstanceFactory = {
            let module = try EntryTestModule(executions: executions, barrier: barrier)
            let plugin = EntryTestPlugin(
                behavior: behavior, counter: counter, barrier: barrier,
                reasons: reasons, activateCalls: activateCalls
            )
            return ExternalPluginInstance(module: module, plugin: plugin)
        }
        return await MainActor.run {
            ExternalPluginProcessEntry(
                descriptor: descriptor,
                transport: transport,
                makeInstance: factory,
                logHandler: { _ in }
            )
        }
    }

    /// 宿主通道：注册 settings/capability/stream 反向处理器与进度通知记录。
    private func makeHost(
        transport: any RPCFrameTransport,
        barrier: TaskBarrier
    ) async -> BidirectionalRPCChannel {
        let host = BidirectionalRPCChannel(identifier: "host", transport: transport)
        await host.setRequestHandler(ProtocolMethod.settingsSnapshot.rawValue) { request in
            _ = try SettingsSnapshotParams(json: request.params, path: .root)
            let result = try SettingsSnapshotResult(
                json: .object([
                    "revision": .number(.int(7)),
                    "values": .object(["enabled": .bool(true)])
                ]),
                path: .root
            )
            return result.jsonRepresentation
        }
        await host.setRequestHandler(ProtocolMethod.settingsUpdate.rawValue) { request in
            _ = try SettingsUpdateParams(json: request.params, path: .root)
            let result = try SettingsUpdateResult(
                json: .object(["revision": .number(.int(8))]), path: .root
            )
            return result.jsonRepresentation
        }
        await host.setRequestHandler(ProtocolMethod.capabilityRequest.rawValue) { request in
            let params = try CapabilityRequestParams(json: request.params, path: .root)
            let result = try CapabilityRequestResult(
                json: .object([
                    "operationID": .string(params.context.operationID.rawValue),
                    "output": .object(["ok": .bool(true)])
                ]),
                path: .root
            )
            return result.jsonRepresentation
        }
        await host.setRequestHandler(ProtocolMethod.streamAppend.rawValue) { request in
            let params = try StreamAppendParams(json: request.params, path: .root)
            let result = try StreamAppendResult(
                json: .object([
                    "operationID": .string(params.context.operationID.rawValue),
                    "streamID": .string(params.streamID.rawValue),
                    "ackSeq": .number(.int(params.seq))
                ]),
                path: .root
            )
            return result.jsonRepresentation
        }
        await host.setNotificationHandler(ProtocolMethod.taskProgress.rawValue) { _ in
            barrier.arrive(at: "progress")
        }
        return host
    }

    // MARK: 未握手 / 未激活拒绝业务

    func testCommandRejectedBeforeHandshakeAndBeforeActivation() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "entry-reject")
        let executions = EntryIntBox()
        let reasons = EntryStringListBox()
        let activateCalls = EntryIntBox()
        let pair = InMemoryRPCTransportPair()
        let entry = try await makeEntry(
            transport: pair.remote, behavior: .normal, counter: counter,
            barrier: barrier, executions: executions, reasons: reasons,
            activateCalls: activateCalls
        )
        let host = await makeHost(transport: pair.local, barrier: barrier)
        let entryTask = spawn(counter, identifier: "entry-run") { await entry.run() }
        await host.start()

        // 未握手直接调用 → invalidState 且 Handler 未运行。
        await assertRPCFailure(code: 1001, kind: .invalidState) {
            try await host.call(
                method: ProtocolMethod.commandExecute.rawValue,
                params: try self.commandParams(text: "hello")
            )
        }
        XCTAssertEqual(executions.get(), 0)

        // 正常握手（plugin.initialize → InitializeResult 协商）。
        let initResult = try await host.call(
            method: ProtocolMethod.pluginInitialize.rawValue,
            params: try initializeParams()
        )
        let parsedInit = try InitializeResult(json: initResult, path: .root)
        XCTAssertEqual(parsedInit.pluginID.rawValue, EntryFixture.pluginIDRaw)
        XCTAssertEqual(parsedInit.protocolVersion, .v1)
        XCTAssertTrue(parsedInit.features.contains("typedCommands"))

        // 握手后未激活直接调用 → 仍 invalidState 且 Handler 未运行。
        await assertRPCFailure(code: 1001, kind: .invalidState) {
            try await host.call(
                method: ProtocolMethod.commandExecute.rawValue,
                params: try self.commandParams(text: "hello")
            )
        }
        XCTAssertEqual(executions.get(), 0)
        XCTAssertEqual(activateCalls.get(), 0)

        // stdin EOF 干净收尾。
        pair.remote.deliverEOF()
        try await entryTask.value
        await host.close()
        assertNoLeaks(counter)
    }

    // MARK: 正常握手 → 激活 → 命令（含反向读配置）→ 停用清理

    func testHandshakeActivateCommandAndDeactivateCleanup() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "entry-normal")
        let executions = EntryIntBox()
        let reasons = EntryStringListBox()
        let activateCalls = EntryIntBox()
        let pair = InMemoryRPCTransportPair()
        let entry = try await makeEntry(
            transport: pair.remote, behavior: .normal, counter: counter,
            barrier: barrier, executions: executions, reasons: reasons,
            activateCalls: activateCalls
        )
        let host = await makeHost(transport: pair.local, barrier: barrier)
        let entryTask = spawn(counter, identifier: "entry-run") { await entry.run() }
        await host.start()

        _ = try await host.call(
            method: ProtocolMethod.pluginInitialize.rawValue,
            params: try initializeParams()
        )
        let activateResult = try await host.call(
            method: ProtocolMethod.pluginActivate.rawValue, params: activateParams()
        )
        let parsedActivate = try ActivateResult(json: activateResult, path: .root)
        XCTAssertEqual(parsedActivate.generation.rawValue, EntryFixture.generationIDRaw)
        XCTAssertEqual(
            parsedActivate.commandIDs.map(\.rawValue), [EntryFixture.commandIDRaw]
        )
        XCTAssertEqual(activateCalls.get(), 1)

        // 命令成功：Handler 经反向 settings.snapshot 读到 enabled=true。
        let commandResult = try await host.call(
            method: ProtocolMethod.commandExecute.rawValue,
            params: try commandParams(text: "hello")
        )
        let invocation = try InvocationResult(json: commandResult, path: .root)
        XCTAssertEqual(invocation.output["text"], .string("hello"))
        XCTAssertEqual(invocation.output["settingEnabled"], .bool(true))
        XCTAssertEqual(executions.get(), 1)
        // 进度通知已到达宿主（屏障确定性等待，无真实睡眠）。
        try await barrier.waitForArrivals(1, at: "progress")

        // 停用：作用域关闭回收租约与后台任务，残留为空。
        let deactivateResult = try await host.call(
            method: ProtocolMethod.pluginDeactivate.rawValue, params: deactivateParams()
        )
        let parsedDeactivate = try DeactivateResult(json: deactivateResult, path: .root)
        XCTAssertTrue(parsedDeactivate.released)
        XCTAssertTrue(parsedDeactivate.residuals.isEmpty)
        XCTAssertEqual(reasons.snapshot(), ["disabled"])
        XCTAssertTrue(counter.activeIdentifiers(.lease).isEmpty)
        XCTAssertFalse(counter.activeIdentifiers(.task).contains("entry-bg-task"))

        // 停用后业务再次被拒绝且 Handler 不再运行。
        await assertRPCFailure(code: 1001, kind: .invalidState) {
            try await host.call(
                method: ProtocolMethod.commandExecute.rawValue,
                params: try self.commandParams(text: "again")
            )
        }
        XCTAssertEqual(executions.get(), 1)

        pair.remote.deliverEOF()
        try await entryTask.value
        await host.close()
        assertNoLeaks(counter)
    }

    // MARK: 激活部分失败清理

    func testActivationPartialFailureRollsBackTokensAndTasks() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "entry-partial")
        let executions = EntryIntBox()
        let reasons = EntryStringListBox()
        let activateCalls = EntryIntBox()
        let pair = InMemoryRPCTransportPair()
        let entry = try await makeEntry(
            transport: pair.remote, behavior: .partialFailure, counter: counter,
            barrier: barrier, executions: executions, reasons: reasons,
            activateCalls: activateCalls
        )
        let host = await makeHost(transport: pair.local, barrier: barrier)
        let entryTask = spawn(counter, identifier: "entry-run") { await entry.run() }
        await host.start()

        _ = try await host.call(
            method: ProtocolMethod.pluginInitialize.rawValue,
            params: try initializeParams()
        )

        // 激活在登记租约令牌 + 后台任务后抛错 → 结构化业务失败回传。
        await assertRPCFailure(code: 1100, kind: .businessFailure) {
            try await host.call(
                method: ProtocolMethod.pluginActivate.rawValue,
                params: self.activateParams()
            )
        }
        XCTAssertEqual(activateCalls.get(), 1)
        // 回滚已执行：deactivate(.activationFailed) 已调用，令牌/任务归零。
        XCTAssertEqual(reasons.snapshot(), ["activationFailed"])
        XCTAssertTrue(counter.activeIdentifiers(.lease).isEmpty)
        XCTAssertFalse(counter.activeIdentifiers(.task).contains("partial-task"))

        // 后续业务仍被拒绝（保持未激活态，绝不留下半残绑定），Handler 未运行。
        await assertRPCFailure(code: 1001, kind: .invalidState) {
            try await host.call(
                method: ProtocolMethod.commandExecute.rawValue,
                params: try self.commandParams(text: "hello")
            )
        }
        XCTAssertEqual(executions.get(), 0)

        pair.remote.deliverEOF()
        try await entryTask.value
        await host.close()
        assertNoLeaks(counter)
    }

    // MARK: task.cancel 协作取消

    func testTaskCancelCooperativelyCancelsBlockedHandler() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "entry-cancel")
        let executions = EntryIntBox()
        let reasons = EntryStringListBox()
        let activateCalls = EntryIntBox()
        let pair = InMemoryRPCTransportPair()
        let entry = try await makeEntry(
            transport: pair.remote, behavior: .normal, counter: counter,
            barrier: barrier, executions: executions, reasons: reasons,
            activateCalls: activateCalls
        )
        let host = await makeHost(transport: pair.local, barrier: barrier)
        let entryTask = spawn(counter, identifier: "entry-run") { await entry.run() }
        await host.start()

        _ = try await host.call(
            method: ProtocolMethod.pluginInitialize.rawValue,
            params: try initializeParams()
        )
        _ = try await host.call(
            method: ProtocolMethod.pluginActivate.rawValue, params: activateParams()
        )

        let blockedParams = try commandParams(text: "block")
        let blocked = spawn(counter, identifier: "blocked-command") {
            try await host.call(
                method: ProtocolMethod.commandExecute.rawValue,
                params: blockedParams
            )
        }
        try await barrier.waitForArrivals(1, at: "handler-block")

        let cancelResult = try await host.call(
            method: ProtocolMethod.taskCancel.rawValue,
            params: .object([
                "context": try wireContext(),
                "reason": .string("user-cancelled")
            ])
        )
        let parsedCancel = try TaskCancelResult(json: cancelResult, path: .root)
        XCTAssertEqual(parsedCancel.operationID.rawValue, "op-1")
        XCTAssertEqual(parsedCancel.ack, .accepted)

        barrier.release(phase: "handler-block")
        do {
            _ = try await blocked.value
            XCTFail("被取消的操作应以 cancelled 终态返回")
        } catch let error as RPCResponseError {
            XCTAssertEqual(error.code, 1004)
            XCTAssertEqual(error.response.error?.errorData?.kind, .cancelled)
        }
        XCTAssertEqual(executions.get(), 1)

        _ = try await host.call(
            method: ProtocolMethod.pluginDeactivate.rawValue, params: deactivateParams()
        )
        pair.remote.deliverEOF()
        try await entryTask.value
        await host.close()
        assertNoLeaks(counter)
    }

    // MARK: rpc.cancel 协作取消（通道层按请求 ID 取消在途分发）

    func testRPCCancelCooperativelyCancelsBlockedHandler() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "entry-rpc-cancel")
        let executions = EntryIntBox()
        let reasons = EntryStringListBox()
        let activateCalls = EntryIntBox()
        let pair = InMemoryRPCTransportPair()
        let entry = try await makeEntry(
            transport: pair.remote, behavior: .normal, counter: counter,
            barrier: barrier, executions: executions, reasons: reasons,
            activateCalls: activateCalls
        )
        let host = await makeHost(transport: pair.local, barrier: barrier)
        let entryTask = spawn(counter, identifier: "entry-run") { await entry.run() }
        await host.start()

        // 请求 ID 序：initialize=req-1、activate=req-2、command=req-3
        // （宿主通道单调生成，反向请求不消耗宿主序列）。
        _ = try await host.call(
            method: ProtocolMethod.pluginInitialize.rawValue,
            params: try initializeParams()
        )
        _ = try await host.call(
            method: ProtocolMethod.pluginActivate.rawValue, params: activateParams()
        )

        let blockedParams = try commandParams(text: "block")
        let blocked = spawn(counter, identifier: "blocked-command") {
            try await host.call(
                method: ProtocolMethod.commandExecute.rawValue,
                params: blockedParams
            )
        }
        try await barrier.waitForArrivals(1, at: "handler-block")

        let outcome = try await host.cancelRequest(
            try RequestID("req-3"), reason: "transport-cancel"
        )
        XCTAssertEqual(outcome, .cancelled)

        do {
            _ = try await blocked.value
            XCTFail("被 rpc.cancel 的操作应以 cancelled 终态返回")
        } catch let error as RPCResponseError {
            XCTAssertEqual(error.code, 1004)
            XCTAssertEqual(error.response.error?.errorData?.kind, .cancelled)
        }
        XCTAssertEqual(executions.get(), 1)

        _ = try await host.call(
            method: ProtocolMethod.pluginDeactivate.rawValue, params: deactivateParams()
        )
        pair.remote.deliverEOF()
        try await entryTask.value
        await host.close()
        assertNoLeaks(counter)
    }

    // MARK: stdin EOF 自动清理退出

    func testEOFOnInputAutomaticallyCleansUpAndReturns() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "entry-eof")
        let executions = EntryIntBox()
        let reasons = EntryStringListBox()
        let activateCalls = EntryIntBox()
        let pair = InMemoryRPCTransportPair()
        let entry = try await makeEntry(
            transport: pair.remote, behavior: .normal, counter: counter,
            barrier: barrier, executions: executions, reasons: reasons,
            activateCalls: activateCalls
        )
        let host = await makeHost(transport: pair.local, barrier: barrier)
        let entryTask = spawn(counter, identifier: "entry-run") { await entry.run() }
        await host.start()

        _ = try await host.call(
            method: ProtocolMethod.pluginInitialize.rawValue,
            params: try initializeParams()
        )
        _ = try await host.call(
            method: ProtocolMethod.pluginActivate.rawValue, params: activateParams()
        )
        XCTAssertEqual(activateCalls.get(), 1)

        // 闭合插件侧输入端（stdin EOF）：run() 自动停用清理并干净返回。
        pair.remote.deliverEOF()
        try await entryTask.value

        XCTAssertEqual(reasons.snapshot(), ["shutdown"])
        XCTAssertTrue(counter.activeIdentifiers(.lease).isEmpty)
        XCTAssertFalse(counter.activeIdentifiers(.task).contains("entry-bg-task"))

        await host.close()
        assertNoLeaks(counter)
    }

    // MARK: 真实 Pipe 逐字节帧校验（stdout 零日志污染）

    /// 写入一个完整协议帧（手工请求/响应）。
    private func writePipeMessage(
        transport: any RPCFrameTransport, message: JSONRPCMessage
    ) async throws {
        let body = Data(StrictJSON.encode(message.jsonRepresentation))
        try await transport.write(try ContentLengthFrameWriter.encode(body: body))
    }

    /// 逐字节喂入读取器，直到目标响应到达；期间自动应答插件反向请求
    /// （settings.snapshot），进度等通知仅计数于帧集合。
    private func readPipeUntilResponse(
        transport: any RPCFrameTransport,
        targetID: String,
        reader: inout ContentLengthFrameReader,
        totalBytes: inout Int,
        frameBodies: inout [Data]
    ) async throws -> JSONRPCResponse {
        while true {
            guard let chunk = try await transport.read() else {
                XCTFail("Pipe 提前 EOF，未收到目标响应 \(targetID)")
                return try JSONRPCResponse(
                    id: try RequestID(targetID), result: .null, error: nil
                )
            }
            for byte in chunk {
                totalBytes += 1
                // 逐字节喂入：任何非帧字节都会在此以 FramingError 暴露。
                try reader.append(Data([byte]))
                while let frame = try reader.nextFrame() {
                    frameBodies.append(frame)
                    let message = try JSONRPCMessage.parse(Array(frame))
                    switch message {
                    case .response(let response):
                        if response.id.rawValue == targetID { return response }
                    case .request(let reverseRequest):
                        try await respondToPipeReverseRequest(
                            transport: transport, request: reverseRequest
                        )
                    case .notification:
                        break
                    }
                }
            }
        }
    }

    private func respondToPipeReverseRequest(
        transport: any RPCFrameTransport, request: JSONRPCRequest
    ) async throws {
        switch request.method {
        case ProtocolMethod.settingsSnapshot.rawValue:
            _ = try SettingsSnapshotParams(json: request.params, path: .root)
            let result = try SettingsSnapshotResult(
                json: .object([
                    "revision": .number(.int(7)),
                    "values": .object(["enabled": .bool(true)])
                ]),
                path: .root
            )
            let response = try JSONRPCResponse(
                id: request.id, result: result.jsonRepresentation, error: nil
            )
            try await writePipeMessage(transport: transport, message: .response(response))
        case ProtocolMethod.streamAppend.rawValue:
            let params = try StreamAppendParams(json: request.params, path: .root)
            let result = try StreamAppendResult(
                json: .object([
                    "operationID": .string(params.context.operationID.rawValue),
                    "streamID": .string(params.streamID.rawValue),
                    "ackSeq": .number(.int(params.seq))
                ]),
                path: .root
            )
            let response = try JSONRPCResponse(
                id: request.id, result: result.jsonRepresentation, error: nil
            )
            try await writePipeMessage(transport: transport, message: .response(response))
        case ProtocolMethod.capabilityRequest.rawValue:
            let params = try CapabilityRequestParams(json: request.params, path: .root)
            let result = try CapabilityRequestResult(
                json: .object([
                    "operationID": .string(params.context.operationID.rawValue),
                    "output": .object(["ok": .bool(true)])
                ]),
                path: .root
            )
            let response = try JSONRPCResponse(
                id: request.id, result: result.jsonRepresentation, error: nil
            )
            try await writePipeMessage(transport: transport, message: .response(response))
        default:
            XCTFail("Pipe 流程中未预期的反向请求：\(request.method)")
        }
    }

    func testPipeTransportZeroLogPollutionBytewise() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "entry-pipe")
        let executions = EntryIntBox()
        let reasons = EntryStringListBox()
        let activateCalls = EntryIntBox()
        let (hostTransport, pluginTransport) = try PipeFrameTransport.makeCrossedPair()
        let entry = try await makeEntry(
            transport: pluginTransport, behavior: .normal, counter: counter,
            barrier: barrier, executions: executions, reasons: reasons,
            activateCalls: activateCalls
        )
        let entryTask = spawn(counter, identifier: "entry-run") { await entry.run() }

        var reader = ContentLengthFrameReader()
        var totalBytes = 0
        var frameBodies: [Data] = []

        // initialize（h-1）
        try await writePipeMessage(
            transport: hostTransport,
            message: .request(JSONRPCRequest(
                id: try RequestID("h-1"),
                method: ProtocolMethod.pluginInitialize.rawValue,
                params: try initializeParams()
            ))
        )
        let initResponse = try await readPipeUntilResponse(
            transport: hostTransport, targetID: "h-1",
            reader: &reader, totalBytes: &totalBytes, frameBodies: &frameBodies
        )
        XCTAssertNil(initResponse.error)
        _ = try InitializeResult(json: initResponse.result ?? .null, path: .root)

        // activate（h-2；插件级 settings 反向请求在同一读取循环中应答）
        try await writePipeMessage(
            transport: hostTransport,
            message: .request(JSONRPCRequest(
                id: try RequestID("h-2"),
                method: ProtocolMethod.pluginActivate.rawValue,
                params: activateParams()
            ))
        )
        let activateResponse = try await readPipeUntilResponse(
            transport: hostTransport, targetID: "h-2",
            reader: &reader, totalBytes: &totalBytes, frameBodies: &frameBodies
        )
        XCTAssertNil(activateResponse.error)
        _ = try ActivateResult(json: activateResponse.result ?? .null, path: .root)

        // command.execute（h-3；含 task.progress 通知帧 + settings 反向请求帧）
        try await writePipeMessage(
            transport: hostTransport,
            message: .request(JSONRPCRequest(
                id: try RequestID("h-3"),
                method: ProtocolMethod.commandExecute.rawValue,
                params: try commandParams(text: "hello")
            ))
        )
        let commandResponse = try await readPipeUntilResponse(
            transport: hostTransport, targetID: "h-3",
            reader: &reader, totalBytes: &totalBytes, frameBodies: &frameBodies
        )
        XCTAssertNil(commandResponse.error)
        let invocation = try InvocationResult(
            json: commandResponse.result ?? .null, path: .root
        )
        XCTAssertEqual(invocation.output["text"], .string("hello"))
        XCTAssertEqual(invocation.output["settingEnabled"], .bool(true))
        XCTAssertEqual(executions.get(), 1)

        // deactivate（h-4）
        try await writePipeMessage(
            transport: hostTransport,
            message: .request(JSONRPCRequest(
                id: try RequestID("h-4"),
                method: ProtocolMethod.pluginDeactivate.rawValue,
                params: deactivateParams()
            ))
        )
        let deactivateResponse = try await readPipeUntilResponse(
            transport: hostTransport, targetID: "h-4",
            reader: &reader, totalBytes: &totalBytes, frameBodies: &frameBodies
        )
        XCTAssertNil(deactivateResponse.error)
        let parsedDeactivate = try DeactivateResult(
            json: deactivateResponse.result ?? .null, path: .root
        )
        XCTAssertTrue(parsedDeactivate.released)

        // 零日志污染双重验证：全部到达字节恰好由合法帧组成（逐字节记账
        // 与已解帧头+正文长度完全相等），且读取器在帧边界干净收尾。
        let accountedBytes = frameBodies.reduce(0) { sum, body in
            sum + "Content-Length: \(body.count)\r\n\r\n".utf8.count + body.count
        }
        XCTAssertEqual(totalBytes, accountedBytes)
        XCTAssertGreaterThanOrEqual(frameBodies.count, 6)
        try reader.finishAtEOF()

        // 关闭宿主写端 → 插件 stdin EOF → run() 干净返回。
        await hostTransport.close()
        try await entryTask.value
        assertNoLeaks(counter)
    }
}
