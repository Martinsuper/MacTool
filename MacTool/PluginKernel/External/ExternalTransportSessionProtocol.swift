//
// ExternalTransportSessionProtocol.swift
// MacTool 插件平台 · PluginKernel 模块 · External
//
// 外部执行器与内核桥接的传输抽象（T20，docs/plugin-implementation-tasks.md
// T20；docs/plugin-sdk-protocol.md 第 7、8、9、12、13 节）：
// - 本目录只定义基于 PluginSDK / JSONValue / ProtocolMethod 的外部传输
//   抽象协议（ExternalPluginSessionProtocol）与桥接结果值类型；真实接入
//   ExtensionTransport（T17/T18/T19）的具体适配器由宿主组装（T39）或
//   测试（MacToolCoreTests/Platform）提供，内核不依赖任何具体传输；
// - 协议覆盖：initialize 握手、plugin.activate、plugin.deactivate、
//   plugin.health / health.ping、command.execute、service.invoke、
//   task.cancel、rpc.cancel、terminate(gracePeriodMs:)，以及入站请求
//   处理器注册（对接 T13 PluginSettingsStore 的 settings.snapshot /
//   settings.update、capability.request 等）与断线事件订阅；
// - 错误分类：传输断线以 ExternalSessionError.disconnected 表达，内核
//   桥接据此按副作用类别裁决（readOnly/idempotentWrite →
//   dependencyUnavailable；nonIdempotentWrite → outcomeUnknown）。
//

import Foundation
import PluginSDK

// MARK: - 会话错误分类

/// 外部会话错误：内核桥接据此裁决终态（不引入具体传输错误类型）。
public enum ExternalSessionError: Error, Sendable, Equatable, CustomStringConvertible {
    /// 传输断线 / EOF / 进程消失：按副作用类别裁决（第 9、12 节）。
    case disconnected(String)
    /// 请求期限到期（注入时钟判定；会话未在期限前应答）。
    case requestTimeout(String)
    /// 应答形态非法（无法解析为冻结 DTO）。
    case malformedResponse(String)

    public var description: String {
        switch self {
        case .disconnected(let reason): return "外部会话已断线：\(reason)"
        case .requestTimeout(let detail): return "外部会话请求期限到期：\(detail)"
        case .malformedResponse(let detail): return "外部会话应答形态非法：\(detail)"
        }
    }
}

// MARK: - 桥接结果值类型

/// 握手结果摘要（对齐第 7 节 plugin.initialize 协商结果；宿主须与已验证
/// 清单及实际启动进程交叉核对，不能仅凭插件自报身份授权）。
public struct ExternalHandshakeSummary: Sendable, Equatable {
    /// 插件命名空间 ID（插件自报；宿主交叉核对）。
    public let pluginID: PluginID
    /// 插件版本（插件自报）。
    public let pluginVersion: SemanticVersion
    /// 选定的协议主版本。
    public let protocolVersion: ProtocolVersion
    /// 插件声明的特性集合（已覆盖必需特性）。
    public let declaredFeatures: [String]
    /// 协商生效额度（取双方较小值）。
    public let negotiatedLimits: NegotiationLimits
    /// 声明的服务契约绑定。
    public let serviceContracts: [JSONValue]

    /// 公开构造。
    public init(
        pluginID: PluginID,
        pluginVersion: SemanticVersion,
        protocolVersion: ProtocolVersion,
        declaredFeatures: [String],
        negotiatedLimits: NegotiationLimits,
        serviceContracts: [JSONValue]
    ) {
        self.pluginID = pluginID
        self.pluginVersion = pluginVersion
        self.protocolVersion = protocolVersion
        self.declaredFeatures = declaredFeatures
        self.negotiatedLimits = negotiatedLimits
        self.serviceContracts = serviceContracts
    }
}

/// 激活绑定清单（plugin.activate 返回；返回集必须与清单和当前策略
/// 匹配，不接受临时新增入口）。
public struct ExternalActivationBindings: Sendable, Equatable {
    /// 本代次代次标识。
    public let generation: GenerationID
    /// 实际绑定的命令 ID。
    public let commandIDs: [CommandID]
    /// 实际绑定的 Provider ID。
    public let providerIDs: [ProviderID]

    /// 公开构造。
    public init(
        generation: GenerationID, commandIDs: [CommandID], providerIDs: [ProviderID]
    ) {
        self.generation = generation
        self.commandIDs = commandIDs
        self.providerIDs = providerIDs
    }
}

/// 停用结果摘要（plugin.deactivate 返回；residuals 非空时宿主不得
/// 重新使用该实例）。
public struct ExternalDeactivationSummary: Sendable, Equatable {
    /// 目标代次。
    public let generation: GenerationID
    /// 清理是否完成。
    public let released: Bool
    /// 残留资源种类与数量摘要（原样保留）。
    public let residuals: [JSONValue]

    /// 公开构造。
    public init(
        generation: GenerationID, released: Bool, residuals: [JSONValue]
    ) {
        self.generation = generation
        self.released = released
        self.residuals = residuals
    }
}

/// 健康快照（plugin.health / health.ping 转发结果）。
public struct ExternalHealthSnapshot: Sendable, Equatable {
    /// 健康状态（对齐第 7 节连接状态机运行态）。
    public let state: HealthState
    /// 当前代次（可缺省，如尚未激活）。
    public let generation: GenerationID?
    /// 活跃操作数（可缺省）。
    public let activeOperations: Int64?
    /// 资源计数（可缺省）。
    public let resourceCount: Int64?

    /// 公开构造。
    public init(
        state: HealthState, generation: GenerationID?,
        activeOperations: Int64?, resourceCount: Int64?
    ) {
        self.state = state
        self.generation = generation
        self.activeOperations = activeOperations
        self.resourceCount = resourceCount
    }
}

/// 传输层 rpc.cancel 的应答状态（对端视角请求 ID）。
public enum ExternalRPCCancelOutcome: String, Sendable, Equatable {
    /// 已取消对端在途分发任务。
    case cancelled
    /// 目标请求未知（未在执行或已完成）。
    case notFound
}

/// 入站（插件 → 宿主）请求处理器：params JSON → result JSON；
/// 抛出 PluginError 时由适配器映射为结构化 RPC 错误（第 12 节）。
public typealias ExternalInboundRequestHandler =
    @Sendable (JSONValue) async throws -> JSONValue

// MARK: - 出站请求追踪

/// 出站业务请求追踪盒：适配器在发起 command.execute / service.invoke
/// 时登记传输层请求 ID，供桥接在取消路径做传输层 rpc.cancel（尽力而为；
/// 失败不影响协议级 task.cancel 语义）。线程安全。
public final class ExternalRequestTracking: @unchecked Sendable {
    private let lock = NSLock()
    private var requestIDs: [RequestID] = []

    /// 公开构造。
    public init() {}

    /// 登记一次出站请求 ID（适配器在真实发送前调用；重复登记幂等）。
    public func record(_ requestID: RequestID) {
        lock.lock()
        defer { lock.unlock() }
        guard !requestIDs.contains(requestID) else { return }
        requestIDs.append(requestID)
    }

    /// 已登记的全部请求 ID（快照）。
    public var recordedRequestIDs: [RequestID] {
        lock.lock()
        defer { lock.unlock() }
        return requestIDs
    }
}

// MARK: - 外部会话协议

/// 外部插件会话传输抽象：宿主与外部插件进程之间一次连接的内核视角。
/// 实现方负责把方法调用落到具体传输（JSON-RPC 双向通道 / 进程会话），
/// 并把传输错误归类为 ExternalSessionError / PluginError：
/// - 断线（EOF / 进程退出 / 通道关闭）→ `ExternalSessionError.disconnected`；
/// - 期限到期 → `ExternalSessionError.requestTimeout`；
/// - 对端结构化错误响应 → 以 PluginError 原样重抛（保留 kind 与
///   副作用事实）；
/// - 应答无法解析为冻结 DTO → `ExternalSessionError.malformedResponse`。
public protocol ExternalPluginSessionProtocol: AnyObject, Sendable {
    /// 本会话唯一定向 SessionID（宿主生成）。
    var sessionID: SessionID { get }

    /// 握手（plugin.initialize）：返回协商摘要；失败绝不进入业务。
    func initialize() async throws -> ExternalHandshakeSummary

    /// 激活（plugin.activate）：绑定本代次命令与 Provider 清单。
    func activate(
        generation: GenerationID, grantedCapabilities: [JSONValue]
    ) async throws -> ExternalActivationBindings

    /// 优雅停用（plugin.deactivate）：返回清理结果与残留摘要。
    func deactivate(
        generation: GenerationID, reason: DeactivationReason
    ) async throws -> ExternalDeactivationSummary

    /// 健康探测（plugin.health / health.ping 转发；不发起网络业务）。
    func healthSnapshot() async throws -> ExternalHealthSnapshot

    /// 命令执行（command.execute；业务请求）。
    /// - Parameters:
    ///   - params: 冻结 DTO（含完整操作上下文）。
    ///   - tracking: 出站请求追踪盒（适配器登记传输层请求 ID）。
    func executeCommand(
        _ params: CommandExecuteParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult

    /// 服务调用（service.invoke；业务请求）。
    func invokeService(
        _ params: ServiceInvokeParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult

    /// 协议级取消（task.cancel）：返回取消确认；确认不代表终态。
    func cancelTask(_ params: TaskCancelParams) async throws -> TaskCancelResult

    /// 传输层取消（rpc.cancel）：取消对端在途入站分发任务（尽力而为）。
    func cancelRPC(
        _ requestID: RequestID, reason: String
    ) async throws -> ExternalRPCCancelOutcome

    /// 终止回收（terminate(gracePeriodMs:)）：EOF 优雅关闭，期限升级
    /// 强杀并收割；幂等。
    func terminate(gracePeriodMs: Int64) async

    /// 注册入站（插件 → 宿主）请求处理器（settings.snapshot /
    /// settings.update / capability.request 等；nil 移除）。
    func setInboundRequestHandler(
        _ method: String, _ handler: ExternalInboundRequestHandler?
    ) async

    /// 订阅断线事件（传输 EOF / 进程退出 / 本地关闭）；nil 取消订阅。
    func setDisconnectHandler(
        _ handler: (@Sendable (String) async -> Void)?
    ) async
}

// MARK: - 调用参数便捷装配

/// command.execute / service.invoke 参数装配助手（完整操作上下文由
/// 内核装配后经冻结 DTO 校验）。
public enum ExternalInvocationParams {
    /// 构造 command.execute 参数。
    public static func makeCommandParams(
        context: OperationWireContext, commandID: CommandID,
        input: JSONValue, streams: [StreamDescriptor] = []
    ) throws -> CommandExecuteParams {
        var object: [String: JSONValue] = [
            "context": context.jsonRepresentation,
            "commandID": .string(commandID.rawValue),
            "input": input
        ]
        if !streams.isEmpty {
            object["streams"] = .array(streams.map(\.jsonRepresentation))
        }
        return try CommandExecuteParams(json: .object(object), path: .root)
    }

    /// 构造 service.invoke 参数。
    public static func makeServiceParams(
        context: OperationWireContext, providerID: ProviderID,
        configurationID: String, contractID: ServiceContractID,
        contractVersion: SemanticVersion, methodID: MethodID,
        input: JSONValue, streams: [StreamDescriptor] = []
    ) throws -> ServiceInvokeParams {
        var object: [String: JSONValue] = [
            "context": context.jsonRepresentation,
            "providerID": .string(providerID.rawValue),
            "configurationID": .string(configurationID),
            "contractID": .string(contractID.rawValue),
            "contractVersion": .string(contractVersion.description),
            "methodID": .string(methodID.rawValue),
            "input": input
        ]
        if !streams.isEmpty {
            object["streams"] = .array(streams.map(\.jsonRepresentation))
        }
        return try ServiceInvokeParams(json: .object(object), path: .root)
    }
}
