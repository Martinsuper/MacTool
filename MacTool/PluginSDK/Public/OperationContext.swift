//
// OperationContext.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 操作上下文接口（docs/plugin-sdk-protocol.md 第 4 节）：
// - 记录操作身份、运行身份与剩余毫秒预算；预算由宿主按单调时钟
//   生成，SDK 不提供任何延长预算的入口，宿主原始计时器始终是
//   最终上限；
// - checkCancellation()：长循环与分块工作必须主动检查取消；
// - events/capabilities/resources/settings：操作内的进度、能力、
//   资源与配置访问（第 4 节 Operation → 组件依赖边；
//   docs/plugin-development.md 第 5.2 节 Handler 读取一次配置快照）；
// - 面向协议定义，便于 T07 TestKit 注入测试替身；并提供一个完整
//   公开初始化的静态实现（StaticOperationContext）供测试与夹具。
//

import CoreTypes
import Foundation

/// 操作上下文：一次业务调用的身份、期限、取消与访问出口。
public protocol OperationContext: Sendable {
    /// 操作身份（操作 ID 与可选父操作）。
    var identity: OperationIdentity { get }
    /// 运行身份（会话与代次）。
    var runtime: RuntimeIdentity { get }
    /// 剩余毫秒预算（单调时间预算；0 ≤ 预算 ≤ 宿主总预算上限）。
    /// 只读：不能自行延长预算；子调用预算不大于父操作剩余值。
    var remainingBudgetMs: Int64 { get }

    /// 进度与流式正文出口。
    var events: any OperationEvents { get }
    /// 系统能力代理（请求始终绑定本操作）。
    var capabilities: any CapabilityClient { get }
    /// 资源句柄与数据租约访问。
    var resources: any ResourceAccess { get }
    /// 配置快照访问（一次操作以一次快照为准）。
    var settings: any SettingsAccess { get }

    /// 检查取消；已取消时抛 `PluginError`（kind: cancelled）。
    /// 长循环和分块工作必须主动调用；取消后释放资源但不提交成功。
    func checkCancellation() throws
}

/// 操作上下文的静态实现：全部成员以公开初始化注入，预算构造时
/// 校验；取消状态在构造时固定（供测试夹具与确定性用例使用）。
public struct StaticOperationContext: OperationContext {
    /// 操作身份。
    public let identity: OperationIdentity
    /// 运行身份。
    public let runtime: RuntimeIdentity
    /// 剩余毫秒预算（构造后不可修改：不可延长预算）。
    public let remainingBudgetMs: Int64
    /// 进度与流式正文出口。
    public let events: any OperationEvents
    /// 系统能力代理。
    public let capabilities: any CapabilityClient
    /// 资源访问。
    public let resources: any ResourceAccess
    /// 配置快照访问。
    public let settings: any SettingsAccess
    /// 构造时固定的取消标记。
    public let isCancelled: Bool

    /// 公开构造：预算必须落在 0...宿主总预算上限（1 小时），
    /// 否则抛 `PluginError`（kind: quotaExceeded）。
    public init(
        identity: OperationIdentity,
        runtime: RuntimeIdentity,
        remainingBudgetMs: Int64,
        events: any OperationEvents,
        capabilities: any CapabilityClient,
        resources: any ResourceAccess,
        settings: any SettingsAccess,
        isCancelled: Bool = false
    ) throws {
        guard remainingBudgetMs >= 0 else {
            throw PluginError.quotaExceeded("操作预算不能为负数")
        }
        guard remainingBudgetMs <= ProtocolDeadlines.maxTotalBudgetMs else {
            throw PluginError.quotaExceeded(
                "操作预算 \(remainingBudgetMs)ms 超过宿主总预算上限 "
                    + "\(ProtocolDeadlines.maxTotalBudgetMs)ms"
            )
        }
        self.identity = identity
        self.runtime = runtime
        self.remainingBudgetMs = remainingBudgetMs
        self.events = events
        self.capabilities = capabilities
        self.resources = resources
        self.settings = settings
        self.isCancelled = isCancelled
    }

    public func checkCancellation() throws {
        if isCancelled {
            throw PluginError.cancelled(
                "操作已被取消", operationID: identity.operationID
            )
        }
    }
}
