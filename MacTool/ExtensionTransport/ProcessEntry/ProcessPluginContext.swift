//
// ProcessPluginContext.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ProcessEntry
//
// 进程侧插件上下文与反向 RPC 访问器（T19；
// docs/plugin-sdk-protocol.md 第 4、8、8.1、12 节）：
// - ProcessPluginContext：身份/运行身份由描述与激活代次注入，
//   settings/services 经 RPC 回调宿主，scope 为本代次
//   ProcessPluginScope，nativeLifecycle 恒为 nil（外部插件不获得
//   原生实时监听接口）；
// - ProcessSettingsAccess：settings.snapshot/update 反向调用；
//   操作级实例携带真实操作上下文，插件级实例为每个请求合成
//   一次性操作上下文（UUID 操作标识 + 本代次运行身份）；
// - ProcessServiceClients：经 capability.request 代理宿主服务
//   路由（携带结构化选择与类型化输入），结果解码为类型化输出；
// - ProcessRPCErrorConversion：对端结构化错误响应、通道错误与
//   PluginError 之间按第 12 节错误模型互转。
//

import Foundation
import PluginSDK

// MARK: - 错误互转

/// 进程侧反向 RPC 错误转换（第 12 节错误模型）。
enum ProcessRPCErrorConversion {
    /// 对端 error 响应 → PluginError（保留结构化 kind/outcome/retry）。
    static func pluginError(from responseError: RPCResponseError) -> PluginError {
        if let errorData = responseError.response.error?.errorData {
            return PluginError(
                kind: errorData.kind,
                message: responseError.response.error?.message ?? responseError.message,
                outcome: errorData.outcome,
                retry: errorData.retry,
                operationID: errorData.operationID,
                details: errorData.details
            )
        }
        if responseError.code > 0,
            let applicationCode = try? ApplicationErrorCode(responseError.code) {
            return PluginError(
                applicationCode: applicationCode,
                message: responseError.message
            )
        }
        return PluginError.businessFailure(responseError.message)
    }

    /// 反向调用失败 → PluginError（通道断线归类依赖不可用，配额/期限透传）。
    static func pluginError(from error: Error) -> PluginError {
        if let pluginError = error as? PluginError { return pluginError }
        if let responseError = error as? RPCResponseError {
            return pluginError(from: responseError)
        }
        if let channelError = error as? RPCChannelError {
            switch channelError {
            case .closed:
                return PluginError.dependencyUnavailable(
                    "宿主通道已断开，反向请求无法完成：\(channelError)"
                )
            case .quotaExceeded(let violation):
                return PluginError.quotaExceeded(
                    "反向请求配额超限：\(violation)",
                    details: .object(["violation": .string(String(describing: violation))])
                )
            case .deadlineExceeded(let method):
                return PluginError.deadlineExceeded(
                    "反向请求 \(method) 期限已到",
                    details: .object(["method": .string(method)])
                )
            case .reservedMethodForbidden, .invalidArgument:
                return PluginError.invalidState(
                    "反向请求参数非法：\(channelError)"
                )
            }
        }
        if error is CancellationError {
            return PluginError.cancelled("反向请求被取消，结果未知")
        }
        return PluginError.businessFailure("反向请求失败")
    }

    /// PluginError → 通道处理器结构化失败（透传保留/应用 code 与 ErrorData）。
    static func rpcFailure(
        from pluginError: PluginError, operationID: OperationID? = nil
    ) -> RPCRequestFailure {
        let effectiveOperationID = pluginError.operationID ?? operationID
        let errorData = PluginError(
            kind: pluginError.kind ?? .businessFailure,
            message: pluginError.message,
            outcome: pluginError.outcome,
            retry: pluginError.retry,
            operationID: effectiveOperationID,
            details: pluginError.details
        ).errorData
        let code: ProtocolErrorCode
        switch pluginError.source {
        case .platform(let kind):
            code = .platform(kind)
        case .application(let applicationCode):
            code = .application(applicationCode)
        }
        do {
            return try RPCRequestFailure(
                code: code,
                message: pluginError.message,
                data: errorData.jsonRepresentation
            )
        } catch {
            // PluginError 的 code 与 ErrorData 按构造互洽，此分支不可达；
            // 保守回退为标准内部错误（标准 code 无 data 组合恒合法，模块内已验证构造）。
            return RPCRequestFailure(
                validatedStandardCode: .internalError,
                message: "处理器执行失败"
            )
        }
    }

    /// 任意处理器错误 → 结构化失败（PluginError 透传、取消归类 cancelled、
    /// 参数解码归类 invalidParams、其余归类 internalError）。
    static func rpcFailure(
        from error: Error, operationID: OperationID? = nil
    ) -> RPCRequestFailure {
        if let failure = error as? RPCRequestFailure { return failure }
        if let pluginError = error as? PluginError {
            return rpcFailure(from: pluginError, operationID: operationID)
        }
        if error is CancellationError {
            return rpcFailure(
                from: PluginError.cancelled("操作已被取消", operationID: operationID)
            )
        }
        if error is ProtocolDecodeError || error is ProtocolEnvelopeError {
            return standardFailure(.invalidParams, message: "请求参数不合法")
        }
        if error is JSONSchemaValidationFailure {
            let invalidState = PluginError.invalidState(
                "输入或输出不符合 schema", operationID: operationID
            )
            return rpcFailure(from: invalidState)
        }
        return standardFailure(.internalError, message: "处理器执行失败")
    }

    /// 标准 JSON-RPC 错误失败（code 与 data 组合恒合法）。
    static func standardFailure(
        _ code: JSONRPCStandardCode, message: String
    ) -> RPCRequestFailure {
        // 标准错误不携带结构化 data，构造恒成功（模块内已验证构造）。
        RPCRequestFailure(validatedStandardCode: code, message: message)
    }

    /// 结构化 invalidState 失败（缺少激活拒绝业务等状态守卫）。
    static func invalidStateFailure(
        _ message: String, operationID: OperationID? = nil
    ) -> RPCRequestFailure {
        rpcFailure(
            from: PluginError.invalidState(message, operationID: operationID)
        )
    }

    /// 结构化 staleGeneration 失败（代次不符）。
    static func staleGenerationFailure(
        _ message: String, operationID: OperationID? = nil
    ) -> RPCRequestFailure {
        rpcFailure(
            from: PluginError.staleGeneration(message, operationID: operationID)
        )
    }
}

// MARK: - 插件上下文

/// 进程侧插件上下文：激活时由进程入口注入的身份与依赖出口。
public struct ProcessPluginContext: PluginContext {
    /// 插件身份（描述携带）。
    public let identity: PluginIdentity
    /// 运行身份（宿主会话 + 本次激活代次）。
    public let runtime: RuntimeIdentity
    /// 配置快照与条件写入（经反向 RPC 读取宿主）。
    public let settings: any SettingsAccess
    /// 类型化服务依赖解析（经反向 RPC 代理宿主路由）。
    public let services: any ServiceClients
    /// 本代次进程作用域。
    public let scope: any PluginScope
    /// 原生监听入口：外部插件恒为 nil。
    public let nativeLifecycle: (any NativeLifecycleAccess)?

    /// 公开构造。
    public init(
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

    /// 进程入口装配工厂：设置/服务访问器绑定通道与本代次运行身份。
    static func make(
        identity: PluginIdentity,
        runtime: RuntimeIdentity,
        channel: BidirectionalRPCChannel,
        scope: ProcessPluginScope
    ) -> ProcessPluginContext {
        ProcessPluginContext(
            identity: identity,
            runtime: runtime,
            settings: ProcessSettingsAccess(channel: channel, runtime: runtime),
            services: ProcessServiceClients(channel: channel, runtime: runtime),
            scope: scope,
            nativeLifecycle: nil
        )
    }
}

// MARK: - 配置访问（反向 RPC）

/// 进程侧配置访问：经 settings.snapshot / settings.update 回调宿主。
/// 操作级实例固定携带真实操作上下文；插件级实例每次合成一次性
/// 操作上下文（新 UUID 操作标识、本代次运行身份、默认预算）。
public final class ProcessSettingsAccess: SettingsAccess, @unchecked Sendable {
    private let channel: BidirectionalRPCChannel
    private let runtime: RuntimeIdentity?
    private let fixedContext: OperationWireContext?
    private let lock = NSLock()
    private var sequence = 0

    /// 操作级构造：固定使用该次操作的线上上下文。
    public init(channel: BidirectionalRPCChannel, wireContext: OperationWireContext) {
        self.channel = channel
        self.runtime = nil
        self.fixedContext = wireContext
    }

    /// 插件级构造：按本代次运行身份合成上下文。
    public init(channel: BidirectionalRPCChannel, runtime: RuntimeIdentity) {
        self.channel = channel
        self.runtime = runtime
        self.fixedContext = nil
    }

    private func makeContext() throws -> OperationWireContext {
        if let fixedContext { return fixedContext }
        guard let runtime else {
            throw PluginError.invalidState("配置访问缺少操作上下文与运行身份")
        }
        lock.lock()
        sequence += 1
        let current = sequence
        lock.unlock()
        // UUID 串恒为合法不透明标识；current 保证同一时刻构造亦不碰撞。
        let raw = "p-settings-\(current)-\(UUID().uuidString)"
        guard let operationID = try? OperationID(raw) else {
            throw PluginError.invalidState("合成操作标识失败")
        }
        return OperationWireContext(
            sessionID: runtime.sessionID,
            generation: runtime.generation,
            operationID: operationID,
            remainingBudgetMs: ProtocolDeadlines.commandMs
        )
    }

    /// 读取一次配置快照（反向 settings.snapshot）。
    public func snapshot(as route: SettingsRoute) async throws -> SettingsSnapshot {
        let context = try makeContext()
        let params: JSONValue = .object([
            "context": context.jsonRepresentation,
            "route": .string(route.rawValue)
        ])
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.settingsSnapshot.rawValue, params: params
            )
        } catch {
            throw ProcessRPCErrorConversion.pluginError(from: error)
        }
        do {
            let parsed = try SettingsSnapshotResult(json: result, path: .root)
            return try SettingsSnapshot(
                route: route, revision: parsed.revision, values: parsed.values
            )
        } catch let pluginError as PluginError {
            throw pluginError
        } catch {
            throw PluginError.invalidState("settings.snapshot 结果不合法：\(error)")
        }
    }

    /// 整份替换写入（反向 settings.update）；版本冲突由宿主以
    /// revisionConflict 结构化返回并原样透传。
    public func update(
        expectedRevision: Int64, values: JSONValue, for route: SettingsRoute
    ) async throws -> Int64 {
        let context = try makeContext()
        let params: JSONValue = .object([
            "context": context.jsonRepresentation,
            "route": .string(route.rawValue),
            "expectedRevision": .number(.int(expectedRevision)),
            "values": values
        ])
        let result: JSONValue
        do {
            result = try await channel.call(
                method: ProtocolMethod.settingsUpdate.rawValue, params: params
            )
        } catch {
            throw ProcessRPCErrorConversion.pluginError(from: error)
        }
        do {
            let parsed = try SettingsUpdateResult(json: result, path: .root)
            return parsed.revision
        } catch {
            throw PluginError.invalidState("settings.update 结果不合法：\(error)")
        }
    }
}

// MARK: - 服务依赖（反向 RPC 代理）

/// 进程侧服务依赖出口：按选择与类型化定义返回经 capability.request
/// 代理的类型化客户端。线上传输携带结构化选择与输入（第 8 节：
/// 插件调用服务经能力请求由宿主重建身份与子操作，不信任自报身份）。
public final class ProcessServiceClients: ServiceClients, @unchecked Sendable {
    private let channel: BidirectionalRPCChannel
    private let runtime: RuntimeIdentity

    /// 公开构造。
    public init(channel: BidirectionalRPCChannel, runtime: RuntimeIdentity) {
        self.channel = channel
        self.runtime = runtime
    }

    /// 解析并返回类型化服务客户端（懒调用：实际往返发生在 start）。
    public func client<I: Codable & Sendable, O: Codable & Sendable>(
        for selection: ServiceSelection,
        definition: ServiceDefinition<I, O>
    ) async throws -> any ServiceClient<I, O> {
        ProcessServiceClient<I, O>(
            channel: channel, runtime: runtime,
            selection: selection, definition: definition
        )
    }
}

/// 经反向 capability.request 代理的类型化服务客户端。
final class ProcessServiceClient<Input: Codable & Sendable, Output: Codable & Sendable>:
    ServiceClient, @unchecked Sendable {
    private let channel: BidirectionalRPCChannel
    private let runtime: RuntimeIdentity
    private let selection: ServiceSelection
    private let definition: ServiceDefinition<Input, Output>

    init(
        channel: BidirectionalRPCChannel,
        runtime: RuntimeIdentity,
        selection: ServiceSelection,
        definition: ServiceDefinition<Input, Output>
    ) {
        self.channel = channel
        self.runtime = runtime
        self.selection = selection
        self.definition = definition
    }

    func start(_ input: Input, options: CallOptions)
        async throws -> any OperationCall<Output> {
        let outcome: Result<Output, PluginError>
        do {
            let inputJSON = try ProcessJSONCoding.encode(input)
            let rawOperationID = "p-service-\(UUID().uuidString)"
            guard let childOperationID = try? OperationID(rawOperationID) else {
                throw PluginError.invalidState("合成子操作标识失败")
            }
            let context = OperationWireContext(
                sessionID: runtime.sessionID,
                generation: runtime.generation,
                operationID: childOperationID,
                remainingBudgetMs: options.requestedTotalBudgetMs
            )
            let params: JSONValue = .object([
                "context": context.jsonRepresentation,
                "capabilityID": .string(definition.contractID.rawValue),
                "input": .object([
                    "providerID": .string(selection.providerID.rawValue),
                    "configurationID": .string(selection.configurationID),
                    "contractID": .string(definition.contractID.rawValue),
                    "contractVersion": .string(definition.contractVersion.description),
                    "methodID": .string(definition.methodID.rawValue),
                    "input": inputJSON
                ])
            ])
            let result = try await channel.call(
                method: ProtocolMethod.capabilityRequest.rawValue, params: params
            )
            let parsed = try CapabilityRequestResult(json: result, path: .root)
            let output: Output = try ProcessJSONCoding.decode(parsed.output)
            outcome = .success(output)
        } catch {
            outcome = .failure(ProcessRPCErrorConversion.pluginError(from: error))
        }
        return ProcessServiceOperationCall<Output>(outcome: outcome)
    }
}

/// 预置结果的服务调用句柄（反向往返已完成后立即返回的句柄形态）。
final class ProcessServiceOperationCall<Output: Codable & Sendable>: OperationCall {
    private let outcome: Result<Output, PluginError>

    init(outcome: Result<Output, PluginError>) {
        self.outcome = outcome
    }

    func result() async throws -> Output {
        try outcome.get()
    }

    func cancel() async throws -> CancellationAck {
        .accepted
    }
}

// MARK: - JSON 编解码助手

/// 类型化值与 JSONValue 的互转（严格 JSON 字节为唯一中间表示）。
enum ProcessJSONCoding {
    static func encode<T: Encodable>(_ value: T) throws -> JSONValue {
        do {
            let data = try JSONEncoder().encode(value)
            return try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw PluginError.invalidState("类型化值无法编码为 JSON：\(error)")
        }
    }

    static func decode<T: Decodable>(_ value: JSONValue) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: Data(StrictJSON.encode(value)))
        } catch {
            throw PluginError.invalidState("JSON 无法解码为类型化值：\(error)")
        }
    }
}
