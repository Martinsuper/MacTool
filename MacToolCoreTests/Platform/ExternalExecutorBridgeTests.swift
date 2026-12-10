//
// ExternalExecutorBridgeTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T20 外部执行器与内核桥接测试（docs/plugin-implementation-tasks.md T20；
// docs/plugin-sdk-protocol.md 第 5、7、8、9、12、13 节）：
// - 测试适配器：T17 BidirectionalRPCChannel（宿主侧）+ T19
//   ExternalPluginProcessEntry（经 InMemoryRPCTransportPair）接入 T20
//   ExternalPluginSessionProtocol（T18 ExternalProcessSession 由生产
//   宿主组装消费：其通道为进程会话私有，握手/健康/终止语义已镜像进
//   T20 协议层）；
// - 原生与外部共性行为套件（Shared Conformance Suite）：同一组语义断言
//   分别驱动 T12 原生执行器（CommandRouter）与 T20 外部执行器——
//   1) start 立即返回、正常结果校验与类型化交付；
//   2) 输入/输出 Schema 违规拒绝；
//   3) 取消：cancel() 返回 accepted（非终态），协作取消终态交付；
//   4) 停用重启切换代次后旧代次迟到结果不交付（staleGeneration）；
// - 外部专属场景：settings.snapshot / settings.update 反向读写 T13
//   PluginSettingsStore（revisionConflict 透传）；取消确认不是终态
//   （脚本会话先 accepted 再送达真实结果 / 期限到期唯一提交终态）；
//   突发断线按副作用分类（pure/localMutation → dependencyUnavailable，
//   remoteMutation → outcomeUnknown）；service.invoke 经外部桥接成功
//   且父子操作预算裁剪；健康检查成功与断线感知；disabled/removed 门禁；
//   ResourceCounter.assertNoLeaks() 归零。
// 全程零真实 Task.sleep：阻塞与推进用 TaskBarrier / VirtualClock。
//

import ExtensionTransport
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 夹具常量

/// 桥接测试夹具常量。
private enum BridgeFixture {
    static let pluginIDRaw = "com.example.ext"
    static let sessionIDRaw = "session-ext"
    static let settingsRouteRaw = "com.example.ext.general"
    static let contractIDRaw = "com.example.ext.contract"
    static let providerIDRaw = "com.example.ext.provider"
    static let methodIDRaw = "com.example.ext.transform"

    static func pluginID() throws -> PluginID { try PluginID(pluginIDRaw) }
    static func sessionID() throws -> SessionID { try SessionID(sessionIDRaw) }
    static func settingsRoute() throws -> SettingsRoute {
        try SettingsRoute(settingsRouteRaw)
    }

    static func commandID(_ suffix: String) throws -> CommandID {
        try CommandID("com.example.ext.\(suffix)")
    }

    static func contractID() throws -> ServiceContractID {
        try ServiceContractID(contractIDRaw)
    }

    static func providerID() throws -> ProviderID {
        try ProviderID(providerIDRaw)
    }

    static func methodID() throws -> MethodID { try MethodID(methodIDRaw) }
}

// MARK: - 命令/服务类型与 schema

private struct BridgeCommandInput: Codable, Sendable, Equatable {
    let text: String
}

private struct BridgeCommandOutput: Codable, Sendable, Equatable {
    let text: String
    let settingEnabled: Bool
    /// 非法输出哨兵：置位时输出携带清单 schema 拒绝的额外字段。
    var extra: Bool?
}

private struct BridgeServiceInput: Codable, Sendable, Equatable {
    let text: String
}

private struct BridgeServiceOutput: Codable, Sendable, Equatable {
    let text: String
    let uppercased: Bool
}

/// 类型化 schema 夹具（与清单一致）。
private enum BridgeSchema {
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
            "settingEnabled": JSONSchema(types: [.boolean])
        ],
        required: ["text", "settingEnabled"],
        additionalProperties: false
    )
    static let serviceInputSchema = inputSchema
    static let serviceOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "text": JSONSchema(types: [.string]),
            "uppercased": JSONSchema(types: [.boolean])
        ],
        required: ["text", "uppercased"],
        additionalProperties: false
    )
    /// 设置路由 schema：enabled 缺省 true（存储显式应用默认值）。
    static let settingsSchemaJSON: JSONValue = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "enabled": .object(["type": .string("boolean"), "default": .bool(true)])
        ])
    ])
}

// MARK: - 共享处理器状态

/// 命令/服务处理器共享状态（原生与外部插件实例共用同一组替身）。
private final class BridgeHandlerState: @unchecked Sendable {
    let barrier: TaskBarrier

    private let lock = NSLock()
    private var invalidOutput = false
    private var executions: [String: Int] = [:]
    private var serviceExecutions: [String: Int] = [:]
    private var conflictCount = 0
    private var successfulUpdateRevisions: [Int64] = []

    init(barrier: TaskBarrier) {
        self.barrier = barrier
    }

    /// 置位输出违规哨兵。
    func setInvalidOutput(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        invalidOutput = value
    }

    /// 记录命令执行并返回当前违规哨兵值。
    func recordExecution(_ text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        executions[text, default: 0] += 1
        return invalidOutput
    }

    /// 记录服务执行。
    func recordServiceExecution(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        serviceExecutions[text, default: 0] += 1
    }

    func recordConflict() {
        lock.lock()
        defer { lock.unlock() }
        conflictCount += 1
    }

    func conflictsSnapshot() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return conflictCount
    }

    func recordSuccessfulUpdate(revision: Int64) {
        lock.lock()
        defer { lock.unlock() }
        successfulUpdateRevisions.append(revision)
    }

    func successfulUpdatesSnapshot() -> [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return successfulUpdateRevisions
    }
}

// MARK: - 命令处理器与服务 Provider

/// 回显处理器：先读配置快照（原生本地存储 / 外部经反向 settings.snapshot），
/// 再到达以输入文本命名的屏障；text == "settings-update" 时执行一次
/// 成功写入与一次过期版本写入（revisionConflict 透传），不阻塞屏障。
private struct BridgeEchoHandler: CommandHandler {
    typealias Input = BridgeCommandInput
    typealias Output = BridgeCommandOutput

    let state: BridgeHandlerState
    let settingsRoute: SettingsRoute

    func execute(
        _ input: BridgeCommandInput, context: any OperationContext
    ) async throws -> BridgeCommandOutput {
        let invalid = state.recordExecution(input.text)
        let snapshot = try await context.settings.snapshot(as: settingsRoute)
        if input.text == "settings-update" {
            let newRevision = try await context.settings.update(
                expectedRevision: snapshot.revision,
                values: .object(["enabled": .bool(false)]),
                for: settingsRoute
            )
            state.recordSuccessfulUpdate(revision: newRevision)
            do {
                _ = try await context.settings.update(
                    expectedRevision: snapshot.revision,
                    values: .object(["enabled": .bool(false)]),
                    for: settingsRoute
                )
            } catch let error as PluginError {
                if error.kind == .revisionConflict {
                    state.recordConflict()
                }
            }
            // 写入后的生效值（enabled=false）。
            return BridgeCommandOutput(
                text: input.text, settingEnabled: false, extra: nil
            )
        }
        if input.text == "cancel" {
            // 「cancel」命令的屏障等待屏蔽任务取消：取消确认后处理器仍
            // 驻留屏障（ack 非终态窗口确定性成立），释放后返回输出并由
            // 协调器按协作取消裁决 cancelled 终态（而非屏障等待被取消
            // 唤醒直接终结，与「取消确认非终态」断言竞态）。
            let waitTask = Task.detached {
                try await state.barrier.arriveAndWait(at: "exec:\(input.text)")
            }
            try await waitTask.value
            if Task.isCancelled {
                throw CancellationError()
            }
        } else {
            try await state.barrier.arriveAndWait(at: "exec:\(input.text)")
        }
        return BridgeCommandOutput(
            text: input.text,
            settingEnabled: snapshot.bool("enabled") ?? false,
            extra: invalid ? true : nil
        )
    }
}

/// 服务 Provider：到达 svc:<text> 屏障后返回大写结果。
private struct BridgeTransformProvider: ServiceProvider {
    typealias Input = BridgeServiceInput
    typealias Output = BridgeServiceOutput

    let state: BridgeHandlerState

    func invoke(
        _ input: BridgeServiceInput, context: any OperationContext
    ) async throws -> BridgeServiceOutput {
        state.recordServiceExecution(input.text)
        try await state.barrier.arriveAndWait(at: "svc:\(input.text)")
        return BridgeServiceOutput(text: input.text.uppercased(), uppercased: true)
    }
}

// MARK: - 模块与插件替身（原生与外部共用）

/// 模块替身：绑定三条命令（pure / localMutation / remoteMutation）与
/// 一个服务 Provider。
@MainActor
private final class BridgeTestModule: PluginModule {
    private let state: BridgeHandlerState
    private let settingsRoute: SettingsRoute
    private let echoDefinition: CommandDefinition<BridgeCommandInput, BridgeCommandOutput>
    private let localDefinition: CommandDefinition<BridgeCommandInput, BridgeCommandOutput>
    private let remoteDefinition: CommandDefinition<BridgeCommandInput, BridgeCommandOutput>
    private let serviceDefinition: ServiceDefinition<BridgeServiceInput, BridgeServiceOutput>

    init(state: BridgeHandlerState, settingsRoute: SettingsRoute) throws {
        self.state = state
        self.settingsRoute = settingsRoute
        echoDefinition = CommandDefinition(
            id: try BridgeFixture.commandID("echo"),
            inputSchema: BridgeSchema.inputSchema,
            outputSchema: BridgeSchema.outputSchema,
            effect: .pure
        )
        localDefinition = CommandDefinition(
            id: try BridgeFixture.commandID("local"),
            inputSchema: BridgeSchema.inputSchema,
            outputSchema: BridgeSchema.outputSchema,
            effect: .localMutation
        )
        remoteDefinition = CommandDefinition(
            id: try BridgeFixture.commandID("remote"),
            inputSchema: BridgeSchema.inputSchema,
            outputSchema: BridgeSchema.outputSchema,
            effect: .remoteMutation
        )
        serviceDefinition = ServiceDefinition(
            contractID: try BridgeFixture.contractID(),
            contractVersion: try SemanticVersion(parsing: "1.0.0"),
            methodID: try BridgeFixture.methodID(),
            inputSchema: BridgeSchema.serviceInputSchema,
            outputSchema: BridgeSchema.serviceOutputSchema,
            effect: .pure
        )
    }

    func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(
            echoDefinition,
            handler: BridgeEchoHandler(state: state, settingsRoute: settingsRoute)
        )
        try registrar.command(
            localDefinition,
            handler: BridgeEchoHandler(state: state, settingsRoute: settingsRoute)
        )
        try registrar.command(
            remoteDefinition,
            handler: BridgeEchoHandler(state: state, settingsRoute: settingsRoute)
        )
        try registrar.service(
            serviceDefinition, provider: BridgeTransformProvider(state: state)
        )
    }
}

/// 插件替身：激活时读取插件级配置并记录调用；停用记录原因。
@MainActor
private final class BridgeTestPlugin: NativePlugin {
    private let settingsRoute: SettingsRoute
    private let reasons: LockBox<[String]>
    private(set) var activateCalls = 0

    init(settingsRoute: SettingsRoute, reasons: LockBox<[String]>) {
        self.settingsRoute = settingsRoute
        self.reasons = reasons
    }

    func activate(context: any PluginContext) async throws {
        activateCalls += 1
        _ = try await context.settings.snapshot(as: settingsRoute)
    }

    func deactivate(reason: DeactivationReason) async {
        reasons.append(reason.rawValue)
    }
}

/// 锁保护盒（诊断记录）。
private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        storage = initial
    }

    func append(_ element: Value.Element) where Value: RangeReplaceableCollection {
        lock.lock()
        defer { lock.unlock() }
        storage.append(element)
    }

    func snapshot() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

// MARK: - 清单构造

/// 构造最小但完整的外部/原生测试清单（三命令 + 设置贡献 + 服务提供）。
private func makeBridgeManifestJSON(executionMode: PluginExecutionMode) throws -> String {
    let executionJSON: String
    switch executionMode {
    case .process:
        executionJSON = #"""
          "execution": {
            "mode": "process",
            "protocolVersion": 1,
            "entrypoints": { "macos-arm64": "bin/macos-arm64/ext" }
          },
        """#
    case .inProcess:
        executionJSON = #"""
          "execution": { "mode": "inProcess", "module": "BridgeTestModule" },
        """#
    case .declarative:
        fatalError("桥接测试清单不使用 declarative")
    }
    let json = #"""
    {
      "manifestVersion": 1,
      "id": "\#(BridgeFixture.pluginIDRaw)",
      "name": "外部桥接测试",
      "version": "1.0.0",
      "hostAPI": ">=1.0.0 <2.0.0",
    \#(executionJSON)
      "activation": ["onCommand:com.example.ext.echo"],
      "capabilities": [],
      "requires": [],
      "provides": [{
        "contract": "\#(BridgeFixture.contractIDRaw)",
        "contractVersion": "1.0.0",
        "providerID": "\#(BridgeFixture.providerIDRaw)"
      }],
      "contributions": {
        "commands": [{
          "id": "com.example.ext.echo",
          "title": "回显",
          "inputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["text"],
            "properties": { "text": { "type": "string" } }
          },
          "outputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["text", "settingEnabled"],
            "properties": {
              "text": { "type": "string" },
              "settingEnabled": { "type": "boolean" }
            }
          },
          "effect": "pure"
        }, {
          "id": "com.example.ext.local",
          "title": "本地变更",
          "inputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["text"],
            "properties": { "text": { "type": "string" } }
          },
          "outputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["text", "settingEnabled"],
            "properties": {
              "text": { "type": "string" },
              "settingEnabled": { "type": "boolean" }
            }
          },
          "effect": "localMutation"
        }, {
          "id": "com.example.ext.remote",
          "title": "远端变更",
          "inputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["text"],
            "properties": { "text": { "type": "string" } }
          },
          "outputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["text", "settingEnabled"],
            "properties": {
              "text": { "type": "string" },
              "settingEnabled": { "type": "boolean" }
            }
          },
          "effect": "remoteMutation"
        }],
        "settings": [{
          "route": "\#(BridgeFixture.settingsRouteRaw)",
          "title": "通用配置",
          "schema": {
            "type": "object",
            "additionalProperties": false,
            "properties": { "enabled": { "type": "boolean", "default": true } }
          }
        }]
      }
    }
    """#
    let issues = ManifestValidator.validateManifest(json)
    XCTAssertTrue(issues.isEmpty, "夹具清单应通过校验：\(issues)")
    return json
}

/// 虚拟时钟期限句柄包装（OperationDeadlineHandle 适配）。
private struct BridgeDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// T07 VirtualClock 到 OperationClock 的适配器（读数为虚拟毫秒）。
private struct BridgeVirtualOperationClock: OperationClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        BridgeDeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadlineMilliseconds,
            identifier: identifier,
            callback: fire
        ))
    }
}

/// 协调器观察者：登记/终态记账 + ResourceCounter 记账 + 迟到诊断。
private final class BridgeCountingObserver:
    OperationCoordinatorObserver, @unchecked Sendable {
    let counter: ResourceCounter

    private let lock = NSLock()
    private var started: [OperationSnapshot] = []
    private var committed: [OperationTerminalSnapshot] = []
    private var lateDrops = 0

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    func startSnapshots() -> [OperationSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    func committedStatuses() -> [OperationTerminalStatus] {
        lock.lock()
        defer { lock.unlock() }
        return committed.map(\.status)
    }

    func lateDropCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return lateDrops
    }

    func operationDidStart(_ snapshot: OperationSnapshot) {
        lock.lock()
        started.append(snapshot)
        lock.unlock()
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
        lateDrops += 1
        lock.unlock()
    }
}

/// 操作 ID 生成器（锁保护计数）。
private final class BridgeOperationIDFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() throws -> OperationID {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return try OperationID("op-\(count)")
    }
}

// MARK: - 断线信号传输包装

/// 宿主侧传输包装：读侧 EOF / 写端故障 / 本地关闭时向适配器广播断线。
private final class SignallingHostTransport: RPCFrameTransport, @unchecked Sendable {
    private let underlying: any RPCFrameTransport
    private let note: @Sendable (String) -> Void
    private let lock = NSLock()
    private var fired = false

    init(underlying: any RPCFrameTransport, note: @escaping @Sendable (String) -> Void) {
        self.underlying = underlying
        self.note = note
    }

    func read() async throws -> Data? {
        let data = try await underlying.read()
        if data == nil { fire("传输 EOF") }
        return data
    }

    func write(_ data: Data) async throws {
        do {
            try await underlying.write(data)
        } catch {
            fire("写端故障")
            throw error
        }
    }

    func close() async {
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

// MARK: - T17/T19 → T20 会话适配器（测试）

/// 测试适配器：把 T17 BidirectionalRPCChannel（宿主侧，经内存管道对连
/// T19 ExternalPluginProcessEntry）适配为 T20 ExternalPluginSessionProtocol。
/// 传输错误归类：closed → disconnected；deadlineExceeded → requestTimeout；
/// 对端结构化错误 → PluginError 原样重抛。
private actor ChannelExternalSession: ExternalPluginSessionProtocol {
    let sessionID: SessionID

    private let channel: BidirectionalRPCChannel
    private let initializeParams: JSONValue

    init(
        channel: BidirectionalRPCChannel,
        sessionID: SessionID,
        initializeParams: JSONValue
    ) {
        self.channel = channel
        self.sessionID = sessionID
        self.initializeParams = initializeParams
    }

    /// 启动读写管线（在发起任何请求前调用一次）。
    func start() async {
        await channel.start()
    }

    /// 断线广播（由 SignallingHostTransport 触发）。
    func noteDisconnected(reason: String) {
        // 快照后逐个广播；注册表快照在 actor 内读取。
        fireDisconnect(reason: reason)
    }

    private func fireDisconnect(reason: String) {
        let handlers = disconnectHandlers
        for handler in handlers {
            Task { await handler(reason) }
        }
    }

    private var disconnectHandlers: [@Sendable (String) async -> Void] = []

    // MARK: ExternalPluginSessionProtocol

    func initialize() async throws -> ExternalHandshakeSummary {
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

    func healthSnapshot() async throws -> ExternalHealthSnapshot {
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

    func executeCommand(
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

    func invokeService(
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

    func cancelTask(_ params: TaskCancelParams) async throws -> TaskCancelResult {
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

    func cancelRPC(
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

    func terminate(gracePeriodMs: Int64) async {
        // 内存管道场景：关闭通道即令入口 EOF 优雅收尾（真实进程场景由
        // 生产会话适配器对接 ExternalProcessSession.terminate）。
        _ = gracePeriodMs
        await channel.close()
    }

    func setInboundRequestHandler(
        _ method: String, _ handler: ExternalInboundRequestHandler?
    ) async {
        let wrapped: RPCRequestHandler? = handler.map { handler in
            { request in
                do {
                    return try await handler(request.params)
                } catch let pluginError as PluginError {
                    throw try Self.rpcFailure(from: pluginError)
                }
            }
        }
        await channel.setRequestHandler(method, wrapped)
    }

    func setDisconnectHandler(
        _ handler: (@Sendable (String) async -> Void)?
    ) async {
        disconnectHandlers = handler.map { [$0] } ?? []
    }

    // MARK: 错误映射

    /// 传输/通道错误 → ExternalSessionError；对端结构化错误 → PluginError。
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

    /// 对端结构化错误响应 → PluginError（保留 kind 与副作用事实）。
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

    /// 入站处理器抛出的 PluginError → 结构化 RPC 失败（第 12 节）。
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

// MARK: - 脚本化会话替身（取消确认语义专用）

/// 脚本化外部会话替身：executeCommand 挂起直到测试定向送达结果/错误；
/// task.cancel 恒返回 accepted（取消确认语义专用验证）。
private actor ScriptedExternalSession: ExternalPluginSessionProtocol {
    let sessionID: SessionID

    private let barrier: TaskBarrier
    private let allCommandIDs: [CommandID]
    private let providerID: ProviderID
    private var pendingCommand: CheckedContinuation<InvocationResult, Error>?
    private(set) var cancelCalls = 0
    private(set) var activateCalls = 0

    init(
        sessionID: SessionID, barrier: TaskBarrier,
        allCommandIDs: [CommandID], providerID: ProviderID
    ) {
        self.sessionID = sessionID
        self.barrier = barrier
        self.allCommandIDs = allCommandIDs
        self.providerID = providerID
    }

    func initialize() async throws -> ExternalHandshakeSummary {
        ExternalHandshakeSummary(
            pluginID: try BridgeFixture.pluginID(),
            pluginVersion: try SemanticVersion(parsing: "1.0.0"),
            protocolVersion: .v1,
            declaredFeatures: ["typedCommands"],
            negotiatedLimits: NegotiationLimits.defaults,
            serviceContracts: []
        )
    }

    func activate(
        generation: GenerationID, grantedCapabilities: [JSONValue]
    ) async throws -> ExternalActivationBindings {
        activateCalls += 1
        return ExternalActivationBindings(
            generation: generation,
            commandIDs: allCommandIDs,
            providerIDs: [providerID]
        )
    }

    func deactivate(
        generation: GenerationID, reason: DeactivationReason
    ) async throws -> ExternalDeactivationSummary {
        ExternalDeactivationSummary(
            generation: generation, released: true, residuals: []
        )
    }

    func healthSnapshot() async throws -> ExternalHealthSnapshot {
        ExternalHealthSnapshot(
            state: .active, generation: nil,
            activeOperations: 0, resourceCount: 0
        )
    }

    func executeCommand(
        _ params: CommandExecuteParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        // 登记在途后挂起，等待测试定向送达结果/错误（无真实睡眠）。
        barrier.arrive(at: "mock-inflight")
        return try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<InvocationResult, Error>) in
            pendingCommand = continuation
        }
    }

    /// 送达成功结果（真实回包路径）。
    func fulfill(_ result: InvocationResult) {
        pendingCommand?.resume(returning: result)
        pendingCommand = nil
    }

    /// 送达错误（诊断路径）。
    func fail(_ error: Error) {
        pendingCommand?.resume(throwing: error)
        pendingCommand = nil
    }

    func invokeService(
        _ params: ServiceInvokeParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        throw PluginError.invalidState("脚本会话不支持服务调用")
    }

    func cancelTask(_ params: TaskCancelParams) async throws -> TaskCancelResult {
        cancelCalls += 1
        return try TaskCancelResult(
            json: .object([
                "operationID": .string(params.context.operationID.rawValue),
                "ack": .string(CancellationAck.accepted.rawValue)
            ]),
            path: .root
        )
    }

    func cancelRPC(
        _ requestID: RequestID, reason: String
    ) async throws -> ExternalRPCCancelOutcome {
        .cancelled
    }

    func terminate(gracePeriodMs: Int64) async {}

    func setInboundRequestHandler(
        _ method: String, _ handler: ExternalInboundRequestHandler?
    ) async {}

    func setDisconnectHandler(
        _ handler: (@Sendable (String) async -> Void)?
    ) async {}
}

// MARK: - 共性行为套件（Shared Conformance Suite）harness 抽象

/// 共性行为套件 harness：同一组语义断言分别驱动原生与外部执行器。
private protocol ConformanceHarness: AnyObject {
    var barrier: TaskBarrier { get }
    func prepare() async throws
    /// 启动一条阻塞在 exec:<text> 屏障的命令（激活按需完成）。
    func startTyped(
        _ text: String, effect: EffectKind
    ) async throws -> any OperationCall<BridgeCommandOutput>
    /// 触发输入 Schema 违规（缺失 text），返回捕获的结构化错误。
    func expectInputSchemaViolation() async throws -> PluginError
    /// 输出 Schema 违规的预期错误类别（原生：binding 校验
    /// businessFailure；外部：入口侧校验 invalidState）。
    var outputViolationKind: PlatformErrorKind { get }
    /// 置位输出违规哨兵（下一次执行返回非法输出）。
    func setInvalidOutput(_ value: Bool)
    /// 停用并重启（切换运行代次）。
    func deactivateAndRestart() async throws
    func executionCount(_ text: String) -> Int
    func activeOperationCount() -> Int
    func isTerminal(_ call: any OperationCall<BridgeCommandOutput>) -> Bool
    /// 已提交终态类别序列（观察者快照）。
    func committedStatuses() -> [OperationTerminalStatus]
    /// 收尾清理（幂等）。
    func shutdown() async
}

// MARK: - 原生 harness（T12 CommandRouter + NativeCommandExecutor）

@MainActor
private final class NativeConformanceHarness: ConformanceHarness {
    let barrier: TaskBarrier

    private let counter: ResourceCounter
    private let clock = VirtualClock()
    private let observer: BridgeCountingObserver
    private let coordinator: OperationCoordinator
    private let catalog: PluginCatalog
    private let manager: PluginLifecycleManager
    private let router: CommandRouter
    private let pluginID: PluginID
    private let definitions: [EffectKind: CommandDefinition<BridgeCommandInput, BridgeCommandOutput>]
    private let echoCommandID: CommandID
    private let state: BridgeHandlerState
    private let store: PluginSettingsStore
    private let factory: BridgeOperationIDFactory

    init(counter: ResourceCounter, barrier: TaskBarrier) throws {
        self.counter = counter
        self.barrier = barrier
        let pluginID = try BridgeFixture.pluginID()
        self.pluginID = pluginID
        let state = BridgeHandlerState(barrier: barrier)
        self.state = state
        let observer = BridgeCountingObserver(counter: counter)
        self.observer = observer
        let clock = self.clock
        let coordinator = OperationCoordinator(
            clock: BridgeVirtualOperationClock(clock: clock), observer: observer
        )
        self.coordinator = coordinator

        let manifestJSON = try makeBridgeManifestJSON(executionMode: .inProcess)
        let manifest = try PluginManifest(
            json: StrictJSON.parse(manifestJSON), path: .root
        )
        let catalog = PluginCatalog()
        try catalog.register(manifest)
        self.catalog = catalog

        let settingsRoute = try BridgeFixture.settingsRoute()
        let store = PluginSettingsStore()
        self.store = store

        let reasons = LockBox<[String]>([])
        let module = try BridgeTestModule(state: state, settingsRoute: settingsRoute)
        let plugin = BridgeTestPlugin(
            settingsRoute: settingsRoute, reasons: reasons
        )
        let environment = PluginActivationEnvironment(
            settings: store, services: ServiceClientsDouble()
        )
        let manager = PluginLifecycleManager(
            sessionID: try BridgeFixture.sessionID(),
            catalog: catalog,
            environment: environment,
            makeInstance: { _ in
                NativePluginInstance(module: module, plugin: plugin)
            }
        )
        self.manager = manager

        let factory = BridgeOperationIDFactory()
        self.factory = factory
        let router = CommandRouter(
            catalog: catalog,
            lifecycle: manager,
            coordinator: coordinator,
            sessionID: try BridgeFixture.sessionID(),
            settings: store,
            makeOperationID: { try factory.next() }
        )
        self.router = router
        self.definitions = [
            .pure: CommandDefinition(
                id: try BridgeFixture.commandID("echo"),
                inputSchema: BridgeSchema.inputSchema,
                outputSchema: BridgeSchema.outputSchema,
                effect: .pure
            ),
            .localMutation: CommandDefinition(
                id: try BridgeFixture.commandID("local"),
                inputSchema: BridgeSchema.inputSchema,
                outputSchema: BridgeSchema.outputSchema,
                effect: .localMutation
            ),
            .remoteMutation: CommandDefinition(
                id: try BridgeFixture.commandID("remote"),
                inputSchema: BridgeSchema.inputSchema,
                outputSchema: BridgeSchema.outputSchema,
                effect: .remoteMutation
            )
        ]
        self.echoCommandID = try BridgeFixture.commandID("echo")
    }

    func prepare() async throws {
        try await store.register(
            pluginID: pluginID,
            contribution: SettingsContribution(
                json: .object([
                    "route": .string(try BridgeFixture.settingsRoute().rawValue),
                    "title": .string("通用配置"),
                    "schema": BridgeSchema.settingsSchemaJSON
                ]),
                path: .root
            )
        )
        try await manager.enable(pluginID: pluginID)
    }

    func startTyped(
        _ text: String, effect: EffectKind
    ) async throws -> any OperationCall<BridgeCommandOutput> {
        guard let definition = definitions[effect] else {
            throw PluginError.invalidState("未知副作用类别：\(effect.rawValue)")
        }
        return try await router.start(
            definition,
            input: BridgeCommandInput(text: text),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
    }

    func expectInputSchemaViolation() async throws -> PluginError {
        do {
            _ = try router.dispatch(
                commandID: echoCommandID,
                input: .object(["wrong": .string("x")]),
                options: try CallOptions(requestedTotalBudgetMs: 1_000)
            )
        } catch let error as PluginError {
            return error
        }
        throw PluginError.invalidState("输入 Schema 违规未被拒绝")
    }

    var outputViolationKind: PlatformErrorKind { .businessFailure }

    func setInvalidOutput(_ value: Bool) {
        state.setInvalidOutput(value)
    }

    func deactivateAndRestart() async throws {
        _ = try await manager.deactivate(pluginID: pluginID, reason: .disabled)
        _ = try await manager.activate(pluginID: pluginID)
    }

    func executionCount(_ text: String) -> Int {
        barrier.arrivalCount(at: "exec:\(text)")
    }

    func activeOperationCount() -> Int {
        coordinator.activeOperationCount
    }

    func isTerminal(
        _ call: any OperationCall<BridgeCommandOutput>
    ) -> Bool {
        (call as? RoutedOperationCall<BridgeCommandOutput>)?.isTerminal ?? false
    }

    func committedStatuses() -> [OperationTerminalStatus] {
        observer.committedStatuses()
    }

    func shutdown() async {}
}

// MARK: - 外部 harness（T20 桥接 + T19 入口真实联调）

@MainActor
private final class ExternalConformanceHarness: ConformanceHarness {
    let barrier: TaskBarrier

    private let counter: ResourceCounter
    private let clock = VirtualClock()
    private let observer: BridgeCountingObserver
    private let coordinator: OperationCoordinator
    private let catalog: PluginCatalog
    private let lifecycle: ExternalPluginLifecycleCoordinator
    private let router: ExternalCommandRouter
    private let serviceBridge: ExternalServiceBridge
    private let pluginID: PluginID
    private let store: PluginSettingsStore
    private let definitions: [EffectKind: CommandDefinition<BridgeCommandInput, BridgeCommandOutput>]
    private let echoCommandID: CommandID
    private let serviceDefinition: ServiceDefinition<BridgeServiceInput, BridgeServiceOutput>
    private let providerID: ProviderID
    private let state: BridgeHandlerState
    private let factory: BridgeOperationIDFactory

    private var sessionAdapters: [ChannelExternalSession] = []
    private var hostEndpoints: [InMemoryRPCTransportEndpoint] = []
    private var sessionSequence = 0
    private var entryTasks: [Task<Void, Never>] = []

    init(counter: ResourceCounter, barrier: TaskBarrier) throws {
        self.counter = counter
        self.barrier = barrier
        let pluginID = try BridgeFixture.pluginID()
        self.pluginID = pluginID
        self.providerID = try BridgeFixture.providerID()
        let state = BridgeHandlerState(barrier: barrier)
        self.state = state
        let observer = BridgeCountingObserver(counter: counter)
        self.observer = observer
        let clock = self.clock
        let coordinator = OperationCoordinator(
            clock: BridgeVirtualOperationClock(clock: clock), observer: observer
        )
        self.coordinator = coordinator

        let manifestJSON = try makeBridgeManifestJSON(executionMode: .process)
        let manifest = try PluginManifest(
            json: StrictJSON.parse(manifestJSON), path: .root
        )
        let catalog = PluginCatalog()
        try catalog.register(manifest)
        self.catalog = catalog

        let store = PluginSettingsStore()
        self.store = store

        let settingsBridge = ExternalSettingsInboundBridge(
            pluginID: pluginID,
            store: store,
            routeOwner: { [store] route in
                await store.pluginID(for: route)
            }
        )
        let factory = BridgeOperationIDFactory()
        self.factory = factory
        // 会话工厂经弱引用盒解耦（生命周期协调器持有工厂闭包）。
        final class HarnessBox: @unchecked Sendable {
            weak var harness: ExternalConformanceHarness?
        }
        let box = HarnessBox()
        let lifecycle = ExternalPluginLifecycleCoordinator(
            catalog: catalog,
            operations: coordinator,
            makeSession: { _ in
                guard let harness = box.harness else {
                    throw PluginError.invalidState("harness 已释放")
                }
                return try await harness.makeSession()
            },
            settingsInbound: settingsBridge,
            deactivateGracePeriodMs: 200
        )
        self.lifecycle = lifecycle
        // 断线广播记账（断线感知验证用）。
        lifecycle.addDisconnectSink { [barrier] _ in
            barrier.arrive(at: "disconnect")
        }
        let router = ExternalCommandRouter(
            catalog: catalog,
            lifecycle: lifecycle,
            coordinator: coordinator,
            makeOperationID: { try factory.next() }
        )
        self.router = router
        self.serviceBridge = ExternalServiceBridge(
            pluginID: pluginID,
            catalog: catalog,
            lifecycle: lifecycle,
            coordinator: coordinator,
            makeOperationID: { try factory.next() }
        )
        self.definitions = [
            .pure: CommandDefinition(
                id: try BridgeFixture.commandID("echo"),
                inputSchema: BridgeSchema.inputSchema,
                outputSchema: BridgeSchema.outputSchema,
                effect: .pure
            ),
            .localMutation: CommandDefinition(
                id: try BridgeFixture.commandID("local"),
                inputSchema: BridgeSchema.inputSchema,
                outputSchema: BridgeSchema.outputSchema,
                effect: .localMutation
            ),
            .remoteMutation: CommandDefinition(
                id: try BridgeFixture.commandID("remote"),
                inputSchema: BridgeSchema.inputSchema,
                outputSchema: BridgeSchema.outputSchema,
                effect: .remoteMutation
            )
        ]
        self.echoCommandID = try BridgeFixture.commandID("echo")
        self.serviceDefinition = ServiceDefinition(
            contractID: try BridgeFixture.contractID(),
            contractVersion: try SemanticVersion(parsing: "1.0.0"),
            methodID: try BridgeFixture.methodID(),
            inputSchema: BridgeSchema.serviceInputSchema,
            outputSchema: BridgeSchema.serviceOutputSchema,
            effect: .pure
        )
        // 全部存储属性初始化完成后接通会话工厂。
        box.harness = self
    }

    /// 会话工厂：内存管道对连 T19 ExternalPluginProcessEntry，宿主侧经
    /// SignallingHostTransport + BidirectionalRPCChannel 适配 T20 协议。
    private func makeSession() async throws -> any ExternalPluginSessionProtocol {
        sessionSequence += 1
        let sequence = sessionSequence
        let pair = InMemoryRPCTransportPair()
        let descriptor = ExternalPluginDescriptor(
            identity: PluginIdentity(
                pluginID: try BridgeFixture.pluginID(),
                pluginVersion: try SemanticVersion(parsing: "1.0.0")
            ),
            supportedProtocolVersions: [.v1],
            supportedFeatures: ["typedCommands"],
            limits: .defaults,
            serviceContracts: [],
            declaredCommandIDs: [
                try BridgeFixture.commandID("echo"),
                try BridgeFixture.commandID("local"),
                try BridgeFixture.commandID("remote")
            ],
            declaredServices: [
                ProcessDeclaredService(
                    providerID: try BridgeFixture.providerID(),
                    contractID: try BridgeFixture.contractID(),
                    contractVersion: try SemanticVersion(parsing: "1.0.0"),
                    methodID: nil
                )
            ]
        )
        let state = self.state
        let settingsRoute = try BridgeFixture.settingsRoute()
        let reasons = LockBox<[String]>([])
        let entry = ExternalPluginProcessEntry(
            descriptor: descriptor,
            transport: pair.remote,
            makeInstance: {
                let module = try BridgeTestModule(
                    state: state, settingsRoute: settingsRoute
                )
                let plugin = BridgeTestPlugin(
                    settingsRoute: settingsRoute, reasons: reasons
                )
                return ExternalPluginInstance(module: module, plugin: plugin)
            },
            logHandler: { _ in }
        )
        // 断线广播盒：transport 先于适配器构造，经盒解耦。
        final class AdapterBox: @unchecked Sendable {
            weak var adapter: ChannelExternalSession?
        }
        let box = AdapterBox()
        let transport = SignallingHostTransport(underlying: pair.local) { reason in
            Task { await box.adapter?.noteDisconnected(reason: reason) }
        }
        let channel = BidirectionalRPCChannel(
            identifier: "host-ext-\(sequence)",
            transport: transport,
            limits: .standard,
            controlPolicy: .standard
        )
        let adapter = ChannelExternalSession(
            channel: channel,
            sessionID: try BridgeFixture.sessionID(),
            initializeParams: .object([
                "pluginID": .string(BridgeFixture.pluginIDRaw),
                "sessionID": .string(BridgeFixture.sessionIDRaw),
                "protocolVersions": .array([.number(.int(1))]),
                "hostAPI": .string("1.0.0"),
                "requiredFeatures": .array([.string("typedCommands")]),
                "optionalFeatures": .array([]),
                "limits": NegotiationLimits.defaults.jsonRepresentation
            ])
        )
        box.adapter = adapter
        await channel.start()
        // 入口运行任务（记账式；EOF/终止后自动归零）。
        counter.acquire(.task, identifier: "entry-run-\(sequence)")
        let counter = self.counter
        let entryTask = Task.detached {
            await entry.run()
            counter.release(.task, identifier: "entry-run-\(sequence)")
        }
        entryTasks.append(entryTask)
        sessionAdapters.append(adapter)
        hostEndpoints.append(pair.local)
        return adapter
    }

    func prepare() async throws {
        try await store.register(
            pluginID: pluginID,
            contribution: SettingsContribution(
                json: .object([
                    "route": .string(try BridgeFixture.settingsRoute().rawValue),
                    "title": .string("通用配置"),
                    "schema": BridgeSchema.settingsSchemaJSON
                ]),
                path: .root
            )
        )
        try lifecycle.enable(pluginID: pluginID)
    }

    func startTyped(
        _ text: String, effect: EffectKind
    ) async throws -> any OperationCall<BridgeCommandOutput> {
        guard let definition = definitions[effect] else {
            throw PluginError.invalidState("未知副作用类别：\(effect.rawValue)")
        }
        return try await router.start(
            definition,
            input: BridgeCommandInput(text: text),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
    }

    func expectInputSchemaViolation() async throws -> PluginError {
        do {
            _ = try router.dispatch(
                commandID: echoCommandID,
                input: .object(["wrong": .string("x")]),
                options: try CallOptions(requestedTotalBudgetMs: 1_000)
            )
        } catch let error as PluginError {
            return error
        }
        throw PluginError.invalidState("输入 Schema 违规未被拒绝")
    }

    /// 外部执行器：入口侧（T19 绑定）输出校验先于内核，违规以
    /// invalidState 结构化拒绝（内核 manifest outputSchema 校验为
    /// 纵深防御）。
    var outputViolationKind: PlatformErrorKind { .invalidState }

    func setInvalidOutput(_ value: Bool) {
        state.setInvalidOutput(value)
    }

    func deactivateAndRestart() async throws {
        _ = try await lifecycle.deactivate(pluginID: pluginID, reason: .disabled)
        _ = try await lifecycle.activateIfNeeded(pluginID: pluginID)
    }

    func executionCount(_ text: String) -> Int {
        barrier.arrivalCount(at: "exec:\(text)")
    }

    func activeOperationCount() -> Int {
        coordinator.activeOperationCount
    }

    func isTerminal(
        _ call: any OperationCall<BridgeCommandOutput>
    ) -> Bool {
        (call as? ExternalOperationCall<BridgeCommandOutput>)?.isTerminal ?? false
    }

    func committedStatuses() -> [OperationTerminalStatus] {
        observer.committedStatuses()
    }

    // MARK: 外部专属辅助

    /// 显式激活（返回运行事实）。
    func activate() async throws -> ExternalActivationLease {
        try await lifecycle.activateIfNeeded(pluginID: pluginID)
    }

    /// 健康检查（经生命周期协调器转发）。
    func healthCheck() async -> ExternalHealthSnapshot? {
        await lifecycle.healthCheck(pluginID: pluginID)
    }

    /// 触发最近会话的宿主读侧 EOF（突发断线）。
    func triggerEOF() {
        hostEndpoints.last?.deliverEOF()
    }

    /// 启动服务调用（经外部桥接；可挂父操作）。
    func startService(
        _ text: String, parentOperationID: OperationID?, budgetMs: Int64
    ) async throws -> any OperationCall<BridgeServiceOutput> {
        try await serviceBridge.start(
            definition: serviceDefinition,
            selection: ServiceSelection(
                providerID: providerID,
                configurationID: "acct-1"
            ),
            input: BridgeServiceInput(text: text),
            parentOperationID: parentOperationID,
            options: try CallOptions(requestedTotalBudgetMs: budgetMs)
        )
    }

    /// 成功写入的 revision 序列（处理器记账）。
    func successfulUpdateRevisions() -> [Int64] {
        state.successfulUpdatesSnapshot()
    }

    /// revisionConflict 透传次数（处理器记账）。
    func conflictsCount() -> Int {
        state.conflictsSnapshot()
    }

    /// 配置存储当前 revision。
    func storeRevision() async throws -> Int64 {
        try await store.snapshot(as: try BridgeFixture.settingsRoute()).revision
    }

    /// 配置存储 enabled 值。
    func storeEnabled() async throws -> Bool {
        try await store.snapshot(as: try BridgeFixture.settingsRoute())
            .bool("enabled") ?? false
    }

    /// 观察者登记快照（父子预算核对）。
    func startSnapshot(of operationID: OperationID) -> OperationSnapshot? {
        observer.startSnapshots().first { $0.operationID == operationID }
    }

    /// 观察者登记快照（按父操作过滤）。
    func childSnapshot(of parentID: OperationID) -> OperationSnapshot? {
        observer.startSnapshots().first { $0.parentOperationID == parentID }
    }

    /// 收尾：终止余留会话并等待入口运行任务归零（幂等）。
    func shutdown() async {
        for adapter in sessionAdapters {
            await adapter.terminate(gracePeriodMs: 100)
        }
        for task in entryTasks {
            await task.value
        }
    }

    // MARK: 门禁与协调器辅助

    /// 关闭启用意图（active/dormant 幂等收敛）。
    func disable() async throws {
        try await lifecycle.disable(pluginID: pluginID)
    }

    /// 恢复启用意图。
    func enableAgain() throws {
        try lifecycle.enable(pluginID: pluginID)
    }

    /// 卸载（终态）。
    func remove() async throws {
        try await lifecycle.remove(pluginID: pluginID)
    }

    /// 创建父根操作（服务桥接父子预算核对用）。
    func coordinatorStart(
        operationID: OperationID,
        generation: GenerationID,
        requestedBudgetMilliseconds: Int64
    ) async throws -> ManagedOperation<JSONValue> {
        try coordinator.start(
            operationID: operationID,
            pluginID: pluginID,
            generation: generation,
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: requestedBudgetMilliseconds
        )
    }
}

// MARK: - 测试主体

@MainActor
final class ExternalExecutorBridgeTests: XCTestCase {
    // MARK: 共性行为套件驱动

    /// 同一组断言分别驱动原生与外部 harness。
    private func runSharedSuite(
        _ body: (any ConformanceHarness) async throws -> Void
    ) async throws {
        let suite: [(String, (ResourceCounter, TaskBarrier) async throws -> any ConformanceHarness)] = [
            ("native", { counter, barrier in
                try await NativeConformanceHarness(counter: counter, barrier: barrier)
            }),
            ("external", { counter, barrier in
                try ExternalConformanceHarness(counter: counter, barrier: barrier)
            })
        ]
        for (name, factory) in suite {
            let counter = ResourceCounter()
            let barrier = TaskBarrier(name: "conformance-\(name)")
            let harness = try await factory(counter, barrier)
            try await body(harness)
            await harness.shutdown()
            assertNoLeaks(counter, name)
        }
    }

    // MARK: 共性 1：start 立即返回、正常结果校验与类型化交付

    func testSharedSuiteImmediateStartTypedDeliveryAndSettings() async throws {
        try await runSharedSuite { harness in
            try await harness.prepare()
            let call = try await harness.startTyped("hello", effect: .pure)
            try await harness.barrier.waitForArrivals(1, at: "exec:hello")
            // Handler 已到达屏障但调用尚未终态：start 立即返回，未阻塞
            // 等待业务结果。
            XCTAssertFalse(harness.isTerminal(call))
            XCTAssertEqual(harness.executionCount("hello"), 1)
            XCTAssertEqual(harness.activeOperationCount(), 1)
            harness.barrier.release(phase: "exec:hello")
            let output = try await call.result()
            XCTAssertEqual(output.text, "hello")
            // 配置读取经宿主侧（外部为反向 settings.snapshot，原生为
            // 本地存储）：schema 默认值 enabled=true。
            XCTAssertEqual(output.settingEnabled, true)
            XCTAssertEqual(harness.activeOperationCount(), 0)
        }
    }

    // MARK: 共性 2：输入/输出 Schema 违规拒绝

    func testSharedSuiteSchemaViolationsRejected() async throws {
        try await runSharedSuite { harness in
            try await harness.prepare()
            // 输入违规：从 start/dispatch 抛出结构化错误，不创建操作、
            // 不执行 Handler。
            let inputError = try await harness.expectInputSchemaViolation()
            XCTAssertEqual(inputError.kind, .businessFailure)
            XCTAssertEqual(harness.activeOperationCount(), 0)
            XCTAssertEqual(harness.executionCount("bad"), 0)

            // 输出违规：提交结构化失败终态，非法输出绝不交付。
            harness.setInvalidOutput(true)
            let call = try await harness.startTyped("bad-out", effect: .pure)
            try await harness.barrier.waitForArrivals(1, at: "exec:bad-out")
            harness.barrier.release(phase: "exec:bad-out")
            do {
                _ = try await call.result()
                XCTFail("非法输出不应交付")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, harness.outputViolationKind)
                XCTAssertTrue(
                    error.message.lowercased().contains("schema"),
                    "错误信息应包含 schema 描述：\(error.message)"
                )
            }
            harness.setInvalidOutput(false)
            XCTAssertEqual(harness.committedStatuses(), [.failed])
            XCTAssertEqual(harness.activeOperationCount(), 0)
        }
    }

    // MARK: 共性 3：取消确认非终态 + 协作取消终态交付

    func testSharedSuiteCancelAckNonTerminalThenCooperativeTerminal() async throws {
        try await runSharedSuite { harness in
            try await harness.prepare()
            let call = try await harness.startTyped("cancel", effect: .pure)
            try await harness.barrier.waitForArrivals(1, at: "exec:cancel")

            // cancel() 返回 accepted：只代表收到取消信号，不是终态。
            let ack = try await call.cancel()
            XCTAssertEqual(ack, .accepted)
            XCTAssertFalse(harness.isTerminal(call))

            // 协作取消：外部入口/原生命令在取消后以 cancelled 终态交付，
            // 绝不伪造成功完成。
            harness.barrier.release(phase: "exec:cancel")
            do {
                _ = try await call.result()
                XCTFail("取消后不应成功交付")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .cancelled)
            }
            XCTAssertEqual(harness.committedStatuses(), [.cancelled])
            XCTAssertEqual(harness.activeOperationCount(), 0)
        }
    }

    // MARK: 共性 4：停用重启切换代次，旧代次迟到结果不交付

    func testSharedSuiteGenerationSwitchDropsLateResult() async throws {
        try await runSharedSuite { harness in
            try await harness.prepare()
            let call = try await harness.startTyped("late", effect: .pure)
            try await harness.barrier.waitForArrivals(1, at: "exec:late")

            // 停用 + 重启：代次切换后旧代次结果一律不交付。
            try await harness.deactivateAndRestart()
            harness.barrier.release(phase: "exec:late")
            do {
                _ = try await call.result()
                XCTFail("旧代次迟到结果不应交付")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .staleGeneration)
            }
            XCTAssertEqual(harness.committedStatuses(), [.failed])
            XCTAssertEqual(harness.activeOperationCount(), 0)
        }
    }

    // MARK: 外部专属：反向 settings 读写 + revisionConflict 透传

    func testExternalReverseSettingsReadWriteAndRevisionConflict() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "ext-settings")
        let harness = try ExternalConformanceHarness(counter: counter, barrier: barrier)
        try await harness.prepare()

        // settings-update 命令：经反向 RPC 读取快照 → 成功整份替换写入
        // → 再用过期 revision 触发 revisionConflict（透传给插件侧）。
        let call = try await harness.startTyped("settings-update", effect: .pure)
        let output = try await call.result()
        XCTAssertEqual(output.settingEnabled, false)
        XCTAssertEqual(harness.successfulUpdateRevisions(), [1])
        XCTAssertEqual(harness.conflictsCount(), 1)

        // 存储侧核对：写入确实落库、revision 单调递增、未被静默覆盖。
        let revision = try await harness.storeRevision()
        XCTAssertEqual(revision, 1)
        let enabled = try await harness.storeEnabled()
        XCTAssertEqual(enabled, false)

        await harness.shutdown()
        assertNoLeaks(counter)
    }

    // MARK: 外部专属：取消确认不是终态，真实结果唯一提交终态

    func testExternalCancelAckNotTerminalRealResultWins() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "ext-cancel-ack")
        let fixture = try await makeScriptedFixture(counter: counter, barrier: barrier)
        try await fixture.harness.prepare()

        let call = try await fixture.harness.startTyped("cancel")
        try await barrier.waitForArrivals(1, at: "mock-inflight")

        // 外部 task.cancel -> accepted：记录取消确认时间戳，但绝不是终态。
        let ack = try await call.cancel()
        XCTAssertEqual(ack, .accepted)
        XCTAssertFalse(call.isTerminal)
        XCTAssertNotNil(call.cancellationAcknowledgedAtMilliseconds)
        let cancelCalls = await fixture.session.cancelCalls
        XCTAssertEqual(cancelCalls, 1)

        // 随后送达真实成功结果：以真实结果唯一提交终态。
        await fixture.session.fulfill(InvocationResult(
            operationID: call.operationID,
            output: .object([
                "text": .string("done"),
                "settingEnabled": .bool(true)
            ]),
            streams: []
        ))
        let output = try await call.result()
        XCTAssertEqual(output.text, "done")
        XCTAssertEqual(output.settingEnabled, true)
        XCTAssertEqual(fixture.harness.committedStatuses(), [.succeeded])
        XCTAssertEqual(fixture.harness.activeOperationCount(), 0)
        try counter.assertNoLeaks()
    }

    // MARK: 外部专属：取消确认后期限到期，超时唯一提交终态

    func testExternalCancelAckThenDeadlineAdjudication() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "ext-cancel-timeout")
        let fixture = try await makeScriptedFixture(counter: counter, barrier: barrier)
        try await fixture.harness.prepare()

        let call = try await fixture.harness.startTyped("cancel", budgetMs: 200)
        try await barrier.waitForArrivals(1, at: "mock-inflight")
        let ack = try await call.cancel()
        XCTAssertEqual(ack, .accepted)
        XCTAssertFalse(call.isTerminal)

        // 期限到期（虚拟时钟推进）：readOnly/pure → expiredDeadline 终态。
        fixture.clock.advance(toMilliseconds: 250)
        do {
            _ = try await call.result()
            XCTFail("期限到达后不应交付成功结果")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .deadlineExceeded)
            XCTAssertEqual(error.outcome, .none)
        }

        // 迟到的真实成功结果绝不覆盖已提交终态（终态仍为 expiredDeadline）。
        await fixture.session.fulfill(InvocationResult(
            operationID: call.operationID,
            output: .object(["text": .string("late"), "settingEnabled": .bool(true)]),
            streams: []
        ))
        XCTAssertEqual(fixture.harness.committedStatuses(), [.expiredDeadline])
        try counter.assertNoLeaks()
    }

    // MARK: 外部专属：突发断线按副作用分类裁决

    func testExternalSuddenDisconnectClassifiesBySideEffect() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "ext-disconnect")
        let harness = try ExternalConformanceHarness(counter: counter, barrier: barrier)
        try await harness.prepare()

        // 三笔不同副作用类别的命令同时在外部入口阻塞。
        let pure = try await harness.startTyped("d-pure", effect: .pure)
        let local = try await harness.startTyped("d-local", effect: .localMutation)
        let remote = try await harness.startTyped("d-remote", effect: .remoteMutation)
        try await barrier.waitForArrivals(1, at: "exec:d-pure")
        try await barrier.waitForArrivals(1, at: "exec:d-local")
        try await barrier.waitForArrivals(1, at: "exec:d-remote")

        // 通道突发 EOF（宿主读侧）：所有未终结外部操作按副作用裁决。
        harness.triggerEOF()

        do {
            _ = try await pure.result()
            XCTFail("pure 操作断线后不应成功交付")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertEqual(error.outcome, .none)
            XCTAssertEqual(error.retry, .safe)
        }
        do {
            _ = try await local.result()
            XCTFail("localMutation 操作断线后不应成功交付")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertEqual(error.outcome, .none)
            XCTAssertEqual(error.retry, .safe)
        }
        do {
            _ = try await remote.result()
            XCTFail("remoteMutation 操作断线后不应成功交付")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .outcomeUnknown)
            XCTAssertEqual(error.outcome, .unknown)
            XCTAssertEqual(error.retry, .never)
        }

        // 断线广播已到达（断线感知）；在途操作全部收敛。
        try await barrier.waitForArrivals(1, at: "disconnect")
        XCTAssertEqual(harness.activeOperationCount(), 0)

        await harness.shutdown()
        assertNoLeaks(counter)
    }

    // MARK: 外部专属：service.invoke 经桥接成功 + 父子预算裁剪

    func testExternalServiceInvokeBudgetTrimmingAndSuccess() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "ext-service")
        let harness = try ExternalConformanceHarness(counter: counter, barrier: barrier)
        try await harness.prepare()

        // 显式激活后创建父操作（预算 1000ms）。
        let lease = try await harness.activate()
        let parentID = try OperationID("op-parent")
        let parentOp = try await harness.coordinatorStart(
            operationID: parentID,
            generation: lease.generation.token,
            requestedBudgetMilliseconds: 1_000
        )

        // 服务调用创建子操作：申请 500ms，被父期限裁剪且不重置父预算。
        let serviceCall = try await harness.startService(
            "hello", parentOperationID: parentID, budgetMs: 500
        )
        try await barrier.waitForArrivals(1, at: "svc:hello")
        let parent = try XCTUnwrap(harness.startSnapshot(of: parentID))
        let child = try XCTUnwrap(harness.childSnapshot(of: parentID))
        XCTAssertEqual(child.parentOperationID, parentID)
        XCTAssertEqual(child.grantedBudgetMilliseconds, 500)
        XCTAssertTrue(
            child.deadlineMilliseconds <= parent.deadlineMilliseconds,
            "子操作截止期限必须被父期限裁剪"
        )
        XCTAssertEqual(child.sideEffectClass, .readOnly)

        harness.barrier.release(phase: "svc:hello")
        let output = try await serviceCall.result()
        XCTAssertEqual(output.text, "HELLO")
        XCTAssertTrue(output.uppercased)
        // 收尾父操作（测试用例自身管理其生命周期）。
        _ = parentOp.cancel(reason: "测试收尾")
        XCTAssertEqual(harness.activeOperationCount(), 0)

        await harness.shutdown()
        assertNoLeaks(counter)
    }

    // MARK: 外部专属：健康检查成功与断线感知

    func testExternalHealthCheckAndDisconnectAwareness() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "ext-health")
        let harness = try ExternalConformanceHarness(counter: counter, barrier: barrier)
        try await harness.prepare()

        let lease = try await harness.activate()
        let health = try await harness.healthCheck()
        XCTAssertEqual(health?.state, .active)
        XCTAssertEqual(health?.generation, lease.generation.token)
        XCTAssertEqual(health?.activeOperations, 0)

        // 通道突发 EOF：断线广播到达，健康检查按断线回收处理返回 nil。
        harness.triggerEOF()
        try await barrier.waitForArrivals(1, at: "disconnect")
        let after = try await harness.healthCheck()
        XCTAssertNil(after)

        await harness.shutdown()
        assertNoLeaks(counter)
    }

    // MARK: 外部专属：disabled / removed 门禁拒绝执行

    func testExternalGatesRejectDisabledAndRemoved() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "ext-gates")
        let harness = try ExternalConformanceHarness(counter: counter, barrier: barrier)
        try await harness.prepare()

        // disabled：拒绝执行命令。
        try await harness.disable()
        do {
            _ = try await harness.startTyped("gated", effect: .pure)
            XCTFail("未启用插件命令应被拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(harness.activeOperationCount(), 0)

        // removed：终态拒绝执行命令。
        try await harness.enableAgain()
        try await harness.remove()
        do {
            _ = try await harness.startTyped("gated", effect: .pure)
            XCTFail("已卸载插件命令应被拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(harness.activeOperationCount(), 0)

        assertNoLeaks(counter)
    }

    // MARK: 脚本化夹具

    private struct ScriptedFixture {
        let harness: ScriptedHarness
        let session: ScriptedExternalSession
        let clock: VirtualClock
        let observer: BridgeCountingObserver
    }

    /// 脚本化会话的最小内核装配（取消确认语义专用；不启动真实入口）。
    @MainActor
    private final class ScriptedHarness {
        let catalog: PluginCatalog
        let lifecycle: ExternalPluginLifecycleCoordinator
        let router: ExternalCommandRouter
        let coordinator: OperationCoordinator
        private let observer: BridgeCountingObserver
        private let pluginID: PluginID
        private let sessionProvider: @Sendable () async throws ->
            ScriptedExternalSession

        init(
            catalog: PluginCatalog,
            clock: VirtualClock,
            observer: BridgeCountingObserver,
            sessionProvider: @escaping @Sendable () async throws ->
                ScriptedExternalSession
        ) {
            self.catalog = catalog
            self.observer = observer
            let pluginID = try! BridgeFixture.pluginID()
            self.pluginID = pluginID
            self.sessionProvider = sessionProvider
            let coordinator = OperationCoordinator(
                clock: BridgeVirtualOperationClock(clock: clock),
                observer: observer
            )
            self.coordinator = coordinator
            let lifecycle = ExternalPluginLifecycleCoordinator(
                catalog: catalog,
                operations: coordinator,
                makeSession: { _ in
                    try await sessionProvider()
                }
            )
            self.lifecycle = lifecycle
            self.router = ExternalCommandRouter(
                catalog: catalog,
                lifecycle: lifecycle,
                coordinator: coordinator
            )
        }

        func prepare() async throws {
            try lifecycle.enable(pluginID: pluginID)
        }

        func startTyped(
            _ text: String, budgetMs: Int64 = 30_000
        ) async throws -> ExternalOperationCall<BridgeCommandOutput> {
            let call = try await router.start(
                CommandDefinition<BridgeCommandInput, BridgeCommandOutput>(
                    id: try BridgeFixture.commandID("echo"),
                    inputSchema: BridgeSchema.inputSchema,
                    outputSchema: BridgeSchema.outputSchema,
                    effect: .pure
                ),
                input: BridgeCommandInput(text: text),
                options: try CallOptions(requestedTotalBudgetMs: budgetMs)
            )
            return try XCTUnwrap(call as? ExternalOperationCall<BridgeCommandOutput>)
        }

        func committedStatuses() -> [OperationTerminalStatus] {
            observer.committedStatuses()
        }

        func activeOperationCount() -> Int {
            coordinator.activeOperationCount
        }
    }

    @MainActor
    private func makeScriptedFixture(
        counter: ResourceCounter, barrier: TaskBarrier
    ) async throws -> ScriptedFixture {
        let clock = VirtualClock()
        let observer = BridgeCountingObserver(counter: counter)
        let manifestJSON = try makeBridgeManifestJSON(executionMode: .process)
        let manifest = try PluginManifest(
            json: StrictJSON.parse(manifestJSON), path: .root
        )
        let catalog = PluginCatalog()
        try catalog.register(manifest)
        let session = ScriptedExternalSession(
            sessionID: try BridgeFixture.sessionID(),
            barrier: barrier,
            allCommandIDs: [
                try BridgeFixture.commandID("echo"),
                try BridgeFixture.commandID("local"),
                try BridgeFixture.commandID("remote")
            ],
            providerID: try BridgeFixture.providerID()
        )
        let harness = ScriptedHarness(
            catalog: catalog, clock: clock, observer: observer,
            sessionProvider: { session }
        )
        return ScriptedFixture(
            harness: harness, session: session, clock: clock, observer: observer
        )
    }
}
