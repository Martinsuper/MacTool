//
// PublicSDKDoubles.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T06 公开 SDK 的测试替身（全部只实现公开协议，为 T07 TestKit 验证
// 面向协议的注入边界）：
// - 事件、配置、能力、资源、作用域、服务客户端与调用句柄替身；
// - 替身按公开契约执行校验（重复 ID 拒绝、作用域关闭拒绝、流块
//   32 KiB 额度等），供正反例测试复用；
// - 全部为 actor 或 @MainActor 隔离类型，天然满足 Sendable 边界。
//

import CoreTypes
import Foundation
import PluginSDK

// MARK: - 常量夹具

/// 测试夹具常量：合法 SHA-256（空串摘要）与通用 ID。
enum SDKFixture {
    /// SHA-256("") 的 64 位小写十六进制表示。
    static let sha256Empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    static func sessionID(_ raw: String = "session-a") throws -> SessionID {
        try SessionID(raw)
    }

    static func generationID(_ raw: String = "gen-a") throws -> GenerationID {
        try GenerationID(raw)
    }

    static func operationID(_ raw: String = "op-1") throws -> OperationID {
        try OperationID(raw)
    }

    /// 标准身份三元组。
    static func identities() throws -> (plugin: PluginIdentity, runtime: RuntimeIdentity) {
        (
            PluginIdentity(
                pluginID: try PluginID("com.example.text-tools"),
                pluginVersion: try SemanticVersion(parsing: "1.0.0")
            ),
            RuntimeIdentity(
                sessionID: try sessionID(),
                generation: try generationID()
            )
        )
    }
}

// MARK: - 事件替身

/// 进度与流式正文替身：记录全部事件；流块按公开契约校验 32 KiB。
actor EventsDouble: OperationEvents {
    private(set) var progressEvents: [ProgressEvent] = []
    private(set) var appendedChunks: [(streamID: StreamID, text: String)] = []
    private var failAppendWithError: PluginError?

    func progress(_ event: ProgressEvent) {
        progressEvents.append(event)
    }

    func append(_ text: String, to stream: StreamID) async throws {
        if let error = failAppendWithError { throw error }
        guard text.utf8.count <= ProtocolQuotas.maxStreamChunkBytes else {
            throw PluginError.quotaExceeded(
                "流块 \(text.utf8.count) 字节超过单块上限 "
                    + "\(ProtocolQuotas.maxStreamChunkBytes)"
            )
        }
        appendedChunks.append((streamID: stream, text: text))
    }

    func setAppendFailure(_ error: PluginError?) {
        failAppendWithError = error
    }
}

// MARK: - 配置替身

/// 配置替身：按路由保存 revision 与 values；update 按公开契约做
/// expectedRevision 比较，冲突抛 revisionConflict。
actor SettingsDouble: SettingsAccess {
    private var state: [String: (revision: Int64, values: JSONValue)] = [:]

    init(route: SettingsRoute, revision: Int64, values: JSONValue) {
        state[route.rawValue] = (revision: revision, values: values)
    }

    func snapshot(as route: SettingsRoute) async throws -> SettingsSnapshot {
        guard let entry = state[route.rawValue] else {
            throw PluginError.dependencyUnavailable("配置路由未提供：\(route.rawValue)")
        }
        return try SettingsSnapshot(route: route, revision: entry.revision, values: entry.values)
    }

    func update(
        expectedRevision: Int64, values: JSONValue, for route: SettingsRoute
    ) async throws -> Int64 {
        guard let entry = state[route.rawValue] else {
            throw PluginError.dependencyUnavailable("配置路由未提供：\(route.rawValue)")
        }
        guard entry.revision == expectedRevision else {
            throw PluginError.revisionConflict(
                "配置版本冲突：预期 \(expectedRevision)，实际 \(entry.revision)"
            )
        }
        let newRevision = entry.revision + 1
        state[route.rawValue] = (revision: newRevision, values: values)
        return newRevision
    }
}

// MARK: - 能力替身

/// 能力替身：记录请求；可注入成功输出或失败错误。
actor CapabilityDouble: CapabilityClient {
    struct RecordedRequest {
        let capabilityID: CapabilityID
        let input: JSONValue
        let operationID: OperationID
    }

    private(set) var requests: [RecordedRequest] = []
    private let outcome: Result<JSONValue, PluginError>

    init(outcome: Result<JSONValue, PluginError>) {
        self.outcome = outcome
    }

    func request(
        definition: CapabilityDefinition, input: JSONValue, operation: any OperationContext
    ) async throws -> JSONValue {
        requests.append(
            RecordedRequest(
                capabilityID: definition.capabilityID,
                input: input,
                operationID: operation.identity.operationID
            )
        )
        return try outcome.get()
    }
}

// MARK: - 资源替身

/// 资源替身：记录各方法调用并返回预置结果；统计在途租约用于
/// 泄漏断言（T07 资源计数的先行示范）。
actor ResourcesDouble: ResourceAccess {
    private(set) var createCalls = 0
    private(set) var readCalls: [ResourceReadRequest] = []
    private(set) var writeCalls: [ResourceWriteRequest] = []
    private(set) var sealCalls: [ResourceSealRequest] = []
    private(set) var retainCalls: [ResourceRetainRequest] = []
    private(set) var releaseCalls: [ResourceReleaseRequest] = []
    private(set) var outstandingLeases = 0

    private let cannedLease: ResourceLease?
    private let cannedChunk: ResourceReadChunk?

    init(cannedLease: ResourceLease? = nil, cannedChunk: ResourceReadChunk? = nil) {
        self.cannedLease = cannedLease
        self.cannedChunk = cannedChunk
    }

    func create(
        _ request: ResourceCreateRequest, operation: any OperationContext
    ) async throws -> ResourceLease {
        createCalls += 1
        outstandingLeases += 1
        if let cannedLease { return cannedLease }
        return try ResourceLease(
            resourceID: try ResourceID("res-\(createCalls)"),
            leaseID: try LeaseID("lease-\(createCalls)"),
            access: .writable,
            byteLength: request.expectedByteLength,
            expiresInMs: 60_000
        )
    }

    func read(
        _ request: ResourceReadRequest, operation: any OperationContext
    ) async throws -> ResourceReadChunk {
        readCalls.append(request)
        if let cannedChunk { return cannedChunk }
        return try ResourceReadChunk(data: Data(), sha256: SDKFixture.sha256Empty, isFinal: true)
    }

    func write(
        _ request: ResourceWriteRequest, operation: any OperationContext
    ) async throws -> ResourceWriteConfirmation {
        writeCalls.append(request)
        return try ResourceWriteConfirmation(
            committedOffset: request.offset + Int64(request.data.count)
        )
    }

    func seal(
        _ request: ResourceSealRequest, operation: any OperationContext
    ) async throws -> SealedResource {
        sealCalls.append(request)
        return try SealedResource(
            resourceID: request.resourceID,
            byteLength: request.totalByteLength,
            sha256: request.sha256
        )
    }

    func retain(
        _ request: ResourceRetainRequest, operation: any OperationContext
    ) async throws -> ResourceRetainedLease {
        retainCalls.append(request)
        return try ResourceRetainedLease(
            newLeaseID: try LeaseID("lease-retained-\(retainCalls.count)"),
            expiresInMs: request.requestedDurationMs
        )
    }

    func release(
        _ request: ResourceReleaseRequest, operation: any OperationContext
    ) async throws -> Bool {
        releaseCalls.append(request)
        if outstandingLeases > 0 { outstandingLeases -= 1 }
        return true
    }
}

// MARK: - 作用域替身

/// 作用域替身：跟踪令牌与任务；关闭后按公开契约拒绝新增。
actor ScopeDouble: PluginScope {
    private(set) var tokens: [ScopeTrackedToken] = []
    private(set) var spawnedOperations = 0
    private(set) var closedCount = 0
    private(set) var isClosed = false

    func track(token: ScopeTrackedToken) async throws {
        if isClosed {
            throw PluginError.invalidState("作用域已关闭，拒绝新增令牌")
        }
        tokens.append(token)
    }

    func spawn(operation: @Sendable () async throws -> Void) async throws {
        if isClosed {
            throw PluginError.invalidState("作用域已关闭，拒绝新增任务")
        }
        spawnedOperations += 1
        try await operation()
    }

    func close() async {
        if !isClosed {
            isClosed = true
            closedCount += 1
        }
    }
}

// MARK: - 服务与调用替身

/// 类型化调用句柄替身：result() 返回预置结果；cancel() 记录并确认。
actor OperationCallDouble<Output: Codable & Sendable>: OperationCall {
    private let outcome: Result<Output, PluginError>
    private(set) var cancelCalls = 0

    init(outcome: Result<Output, PluginError>) {
        self.outcome = outcome
    }

    func result() async throws -> Output {
        try outcome.get()
    }

    func cancel() async throws -> CancellationAck {
        cancelCalls += 1
        return .accepted
    }
}

/// 类型化服务客户端替身：记录输入与选项，返回调用句柄替身。
actor ServiceClientDouble<Input: Codable & Sendable, Output: Codable & Sendable>:
    ServiceClient {
    private(set) var startedInputs: [Input] = []
    private(set) var startedOptions: [CallOptions] = []
    private let outcome: Result<Output, PluginError>

    init(outcome: Result<Output, PluginError>) {
        self.outcome = outcome
    }

    func start(_ input: Input, options: CallOptions)
        async throws -> any OperationCall<Output> {
        startedInputs.append(input)
        startedOptions.append(options)
        return OperationCallDouble(outcome: outcome)
    }
}

/// 服务依赖替身：记录 selection 与契约；按预置 JSON 解码出类型化
/// 成功输出；可注入解析失败（dependencyUnavailable）。
actor ServiceClientsDouble: ServiceClients {
    private(set) var lastSelection: ServiceSelection?
    private(set) var lastContractID: ServiceContractID?
    private(set) var lastContractVersion: SemanticVersion?

    private let cannedResultJSON: JSONValue?
    private let failure: PluginError?

    init(cannedResultJSON: JSONValue? = nil, failure: PluginError? = nil) {
        self.cannedResultJSON = cannedResultJSON
        self.failure = failure
    }

    func client<I: Codable & Sendable, O: Codable & Sendable>(
        for selection: ServiceSelection,
        definition: ServiceDefinition<I, O>
    ) async throws -> any ServiceClient<I, O> {
        lastSelection = selection
        lastContractID = definition.contractID
        lastContractVersion = definition.contractVersion
        if let failure { throw failure }
        let output: O
        if let cannedResultJSON {
            let data = Data(StrictJSON.encode(cannedResultJSON))
            output = try JSONDecoder().decode(O.self, from: data)
        } else if let placeholder = try? JSONDecoder().decode(O.self, from: Data("{}".utf8)) {
            output = placeholder
        } else {
            throw PluginError.invalidState("未预置服务输出且类型无法从空对象解码")
        }
        return ServiceClientDouble<I, O>(outcome: .success(output))
    }
}

// MARK: - 注册器替身

/// 注册器替身：记录绑定；按公开契约拒绝重复 ID。
@MainActor
final class RegistrarDouble: PluginRegistrar {
    struct RecordedCommand {
        let commandID: CommandID
        let inputSchema: JSONSchema
        let outputSchema: JSONSchema
        let effect: EffectKind
        let handler: Any
    }

    struct RecordedService {
        let contractID: ServiceContractID
        let contractVersion: SemanticVersion
        let methodID: MethodID
        let inputSchema: JSONSchema
        let outputSchema: JSONSchema
        let effect: EffectKind
        let provider: Any
    }

    private(set) var commands: [RecordedCommand] = []
    private(set) var services: [RecordedService] = []
    private var commandKeys = Set<String>()
    private var serviceKeys = Set<String>()

    func command<H: CommandHandler>(
        _ definition: CommandDefinition<H.Input, H.Output>, handler: H
    ) throws {
        let key = definition.id.rawValue
        guard commandKeys.insert(key).inserted else {
            throw PluginError.invalidState("命令 ID 重复绑定：\(key)")
        }
        commands.append(
            RecordedCommand(
                commandID: definition.id,
                inputSchema: definition.inputSchema,
                outputSchema: definition.outputSchema,
                effect: definition.effect,
                handler: handler
            )
        )
    }

    func service<P: ServiceProvider>(
        _ definition: ServiceDefinition<P.Input, P.Output>, provider: P
    ) throws {
        let key = "\(definition.contractID.rawValue)#\(definition.methodID.rawValue)"
        guard serviceKeys.insert(key).inserted else {
            throw PluginError.invalidState("服务重复绑定：\(key)")
        }
        services.append(
            RecordedService(
                contractID: definition.contractID,
                contractVersion: definition.contractVersion,
                methodID: definition.methodID,
                inputSchema: definition.inputSchema,
                outputSchema: definition.outputSchema,
                effect: definition.effect,
                provider: provider
            )
        )
    }
}

// MARK: - 插件上下文替身

/// 插件上下文替身：全部依赖以公开协议注入。
struct PluginContextDouble: PluginContext {
    let identity: PluginIdentity
    let runtime: RuntimeIdentity
    let settings: any SettingsAccess
    let services: any ServiceClients
    let scope: any PluginScope
    let nativeLifecycle: (any NativeLifecycleAccess)?

    init(
        identity: PluginIdentity,
        runtime: RuntimeIdentity,
        settings: any SettingsAccess,
        services: any ServiceClients,
        scope: any PluginScope,
        nativeLifecycle: (any NativeLifecycleAccess)? = nil
    ) {
        self.identity = identity
        self.runtime = runtime
        self.settings = settings
        self.services = services
        self.scope = scope
        self.nativeLifecycle = nativeLifecycle
    }
}

// MARK: - 正文收集器

/// 正文收集器：@Sendable 回调安全落盘（锁保护）。
final class ChunkCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [StreamID: [String]] = [:]

    func append(_ streamID: StreamID, _ chunk: String) {
        lock.lock()
        defer { lock.unlock() }
        storage[streamID, default: []].append(chunk)
    }

    var snapshot: [StreamID: [String]] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

// MARK: - 操作上下文夹具

/// 操作上下文夹具：用公开初始化器组装 StaticOperationContext。
enum OperationContextFixture {
    /// 组装默认上下文（30 秒预算、未取消、示例配置快照）。
    static func makeContext(
        identities: (plugin: PluginIdentity, runtime: RuntimeIdentity)? = nil,
        remainingBudgetMs: Int64 = ProtocolDeadlines.commandMs,
        isCancelled: Bool = false,
        events: any OperationEvents = EventsDouble(),
        capabilities: any CapabilityClient = CapabilityDouble(
            outcome: .success(.object([:]))
        ),
        resources: any ResourceAccess = ResourcesDouble(),
        settings: (any SettingsAccess)? = nil,
        operationIDRaw: String = "op-1"
    ) throws -> StaticOperationContext {
        let ids = try identities ?? SDKFixture.identities()
        let settingsAccess = try settings ?? SettingsDouble(
            route: SettingsRoute(NormalizeCommandHandler.settingsRoute),
            revision: 3,
            values: .object(["collapseSpaces": .bool(true)])
        )
        return try StaticOperationContext(
            identity: OperationIdentity(operationID: try SDKFixture.operationID(operationIDRaw)),
            runtime: ids.runtime,
            remainingBudgetMs: remainingBudgetMs,
            events: events,
            capabilities: capabilities,
            resources: resources,
            settings: settingsAccess,
            isCancelled: isCancelled
        )
    }
}
