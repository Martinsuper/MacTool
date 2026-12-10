//
// CapabilityBackendRegistry.swift
// MacTool 插件平台 · PluginKernel 模块 · Capabilities
//
// 能力后端注册表（docs/plugin-implementation-tasks.md T25；
// docs/plugin-sdk-protocol.md 第 4 节）：
// - CapabilityBackendHandler：按 CapabilityID 分发的底层平台适配
//   入口（文件/网络/剪贴板/屏幕等由 T26/T27/T39 注入；T25 仅定义
//   分发边界，内核不内置任何真实系统副作用）；
// - CapabilityBackendContext：后端可见的调用上下文（调用方、代次、
//   父/子操作标识与剩余预算 + 协作取消检查点）；
// - CapabilityBackendRegistry：线程安全的 ID → Handler 映射；未注册
//   的能力一律 dependencyUnavailable 拒绝，绝不静默放行。
//

import Foundation
import PluginSDK

// MARK: - 后端上下文

/// 能力后端上下文：后端执行期可见的调用事实（只读）。
/// 后端不得据此扩大授权；长循环与分块工作必须主动调用
/// checkCancellation()。
public struct CapabilityBackendContext: Sendable {
    /// 调用方插件（宿主权威身份）。
    public let callerPluginID: PluginID
    /// 调用方运行代次。
    public let generation: GenerationID
    /// 父操作标识（调用方业务操作）。
    public let parentOperationID: OperationID
    /// 本次代理子操作标识。
    public let childOperationID: OperationID
    /// 进入后端时的剩余预算毫秒（只读，不可延长）。
    public let remainingBudgetMs: Int64

    private let cancellationChecker: @Sendable () -> Bool

    /// 公开构造（由路由装配；cancellationChecker 捕获子操作句柄）。
    public init(
        callerPluginID: PluginID,
        generation: GenerationID,
        parentOperationID: OperationID,
        childOperationID: OperationID,
        remainingBudgetMs: Int64,
        cancellationChecker: @Sendable @escaping () -> Bool
    ) {
        self.callerPluginID = callerPluginID
        self.generation = generation
        self.parentOperationID = parentOperationID
        self.childOperationID = childOperationID
        self.remainingBudgetMs = remainingBudgetMs
        self.cancellationChecker = cancellationChecker
    }

    /// 检查取消；已请求取消时抛 `PluginError`（kind: cancelled）。
    public func checkCancellation() throws {
        if cancellationChecker() {
            throw PluginError.cancelled(
                "能力后端执行已被取消",
                operationID: childOperationID
            )
        }
    }
}

// MARK: - 后端协议

/// 能力后端：底层平台适配（T26/T27/T39 注入；测试注入假后端）。
/// 实现不得信任调用方自报身份 Cable——身份以 context 为准；
/// 不得自行扩大授权；取消时抛 CancellationError 或
/// PluginError.cancelled，由路由统一裁决终态。
public protocol CapabilityBackendHandler: Sendable {
    /// 执行能力请求；返回能力输出（路由按 definition.outputSchema
    /// 校验后提交为子操作终态）。
    func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: CapabilityBackendContext
    ) async throws -> JSONValue
}

// MARK: - 注册表

/// 能力后端注册表：按 CapabilityID 分发的线程安全映射。
/// 未注册能力的请求一律拒绝（dependencyUnavailable），绝不静默
/// 放行或回退到默认实现。
public final class CapabilityBackendRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [CapabilityID: any CapabilityBackendHandler] = [:]

    /// 空注册表（后端由宿主组装时注入）。
    public init() {}

    /// 注册/覆盖指定能力的后端。
    public func register(
        _ capability: CapabilityID, handler: any CapabilityBackendHandler
    ) {
        lock.lock()
        defer { lock.unlock() }
        handlers[capability] = handler
    }

    /// 移除指定能力的后端；返回是否确实移除了注册。
    @discardableResult
    public func remove(_ capability: CapabilityID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return handlers.removeValue(forKey: capability) != nil
    }

    /// 查询指定能力的后端；未注册返回 nil。
    public func handler(for capability: CapabilityID) -> (any CapabilityBackendHandler)? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[capability]
    }

    /// 已注册能力数量。
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return handlers.count
    }

    /// 已注册能力 ID（按原始字符串排序）。
    public var registeredCapabilities: [CapabilityID] {
        lock.lock()
        defer { lock.unlock() }
        return handlers.keys.sorted { $0.rawValue < $1.rawValue }
    }
}
