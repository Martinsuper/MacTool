//
// TypedCalls.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 命令与服务的类型化调用客户端（docs/plugin-sdk-protocol.md 第 5 节）：
// - OperationCall：立即返回的可取消调用句柄；result() 等待唯一
//   终态，cancel() 返回取消确认（确认不是终态）；
// - CommandClient / ServiceClient：先校验输入再进入激活与调度；
//   start 在内核接受并创建操作后返回句柄，不等待业务结果；激活、
//   排队或执行失败由 result() 返回；创建操作前的参数和授权错误
//   直接从 start 抛出；
// - CallOptions：申请的总期限（≤ 宿主总预算上限）、会话并发键与
//   可选正文流消费回调；宿主生成操作 ID，不接受插件伪造；
// - ServiceClients：按 ServiceSelection 与类型化定义解析具体
//   ServiceClient（解析后绑定契约版本与账户配置）。
//

import CoreTypes
import Foundation

// MARK: - 调用句柄

/// 调用句柄：等待唯一终态或请求取消。
/// `result()` 返回即提交终态；取消确认（accepted）不代表终态。
public protocol OperationCall<Output>: Sendable {
    /// 类型化结果（提交前已按 outputSchema 校验）。
    associatedtype Output: Codable & Sendable
    /// 等待唯一终态；成功、失败、取消与 unknown 由实现裁决，
    /// 只提交一次。
    func result() async throws -> Output
    /// 请求取消；返回取消确认，不改变终态提交责任。
    func cancel() async throws -> CancellationAck
}

// MARK: - 调用选项

/// 调用选项：申请的总期限、会话并发键与可选正文流消费者。
/// 正文消费者是可发送的异步回调；返回代表接收该块，抛错则终止流
/// 并取消所属操作，UI 消费者需自行切换 MainActor。
public struct CallOptions: Sendable {
    /// 申请的总期限毫秒（1...宿主总预算上限 1 小时）；
    /// 排队、协商和重试不得重置总预算。
    public let requestedTotalBudgetMs: Int64
    /// 会话并发键（同键调用由宿主按业务并发策略排队；可缺省）。
    public let sessionConcurrencyKey: String?
    /// 可选正文流消费回调 `(streamID, chunk)`；有界交付，不丢正文。
    public let bodyConsumer: (@Sendable (StreamID, String) async throws -> Void)?

    /// 默认命令期限（30 秒，第 13 节）。
    public static let commandDefaultBudgetMs = ProtocolDeadlines.commandMs
    /// 默认服务期限（60 秒，第 13 节）。
    public static let serviceDefaultBudgetMs = ProtocolDeadlines.serviceMs

    /// 公开构造：期限必须在 1...maxTotalBudgetMs，并发键非空时
    /// 最长 256 字节可见 ASCII，否则抛 `PluginError`。
    public init(
        requestedTotalBudgetMs: Int64,
        sessionConcurrencyKey: String? = nil,
        bodyConsumer: (@Sendable (StreamID, String) async throws -> Void)? = nil
    ) throws {
        guard requestedTotalBudgetMs >= 1 else {
            throw PluginError.invalidState("申请总期限必须 ≥ 1 毫秒")
        }
        guard requestedTotalBudgetMs <= ProtocolDeadlines.maxTotalBudgetMs else {
            throw PluginError.quotaExceeded(
                "申请总期限 \(requestedTotalBudgetMs)ms 超过宿主总预算上限 "
                    + "\(ProtocolDeadlines.maxTotalBudgetMs)ms"
            )
        }
        if let sessionConcurrencyKey {
            self.sessionConcurrencyKey = try SDKValueValidation.opaqueIdentifier(sessionConcurrencyKey)
        } else {
            self.sessionConcurrencyKey = nil
        }
        self.requestedTotalBudgetMs = requestedTotalBudgetMs
        self.bodyConsumer = bodyConsumer
    }
}

// MARK: - 客户端

/// 命令客户端：类型化启动命令调用。
public protocol CommandClient: Sendable {
    /// 启动命令；内核接受并创建操作后返回句柄。
    /// 参数与授权错误直接抛出；业务结果由 `result()` 等待。
    func start<I: Codable & Sendable, O: Codable & Sendable>(
        _ definition: CommandDefinition<I, O>,
        input: I,
        options: CallOptions
    ) async throws -> any OperationCall<O>
}

/// 类型化服务客户端：按契约与账户配置调用选定 Provider。
public protocol ServiceClient<Input, Output>: Sendable {
    /// 类型化输入。
    associatedtype Input: Codable & Sendable
    /// 类型化输出。
    associatedtype Output: Codable & Sendable
    /// 启动服务调用；流式服务需先在 options 中注册正文消费者。
    func start(_ input: Input, options: CallOptions)
        async throws -> any OperationCall<Output>
}

// MARK: - 服务依赖解析

/// 服务依赖出口：按选择与类型化定义解析具体服务客户端。
/// 解析绑定精确契约版本与账户配置；缺失可选依赖抛
/// `PluginError`（kind: dependencyUnavailable）。
public protocol ServiceClients: Sendable {
    /// 解析并返回类型化服务客户端；selection 必须位于该 Provider
    /// 的授权配置范围内（宿主核验）。
    func client<I: Codable & Sendable, O: Codable & Sendable>(
        for selection: ServiceSelection,
        definition: ServiceDefinition<I, O>
    ) async throws -> any ServiceClient<I, O>
}
