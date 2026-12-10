//
// KernelOperationCapabilityClient.swift
// MacTool 插件平台 · PluginKernel 模块 · Capabilities
//
// 内核操作能力客户端（docs/plugin-implementation-tasks.md T25；
// docs/plugin-sdk-protocol.md 第 4 节）：
// - PluginSDK.CapabilityClient 的内核实现，注入
//   KernelOperationContext.capabilities（替代 T12 的
//   UnroutedCapabilityClient）；
// - 绑定宿主权威调用者身份：request(operation:) 参数仅提供预算与
//   取消语义，授权一律以构造时绑定的 caller（+ 可选服务委托）裁决，
//   忽略调用方传入的任何自报身份；
// - 每次请求经 CapabilityAuthorizationRouter 授权并创建代理子操作
//   （继承并裁剪父预算，绝不重置总预算）。
//

import Foundation
import PluginSDK

/// 内核操作能力客户端：绑定宿主权威身份的能力代理出口。
public struct KernelOperationCapabilityClient: CapabilityClient, Sendable {
    /// 授权与代理路由。
    private let router: CapabilityAuthorizationRouter
    /// 宿主绑定的权威调用者身份。
    private let caller: CapabilityCallerIdentity
    /// 可选服务委托（经服务调用时代理请求能力时携带提供方）。
    private let delegation: CapabilityDelegation?

    /// 公开构造。
    public init(
        router: CapabilityAuthorizationRouter,
        caller: CapabilityCallerIdentity,
        delegation: CapabilityDelegation? = nil
    ) {
        self.router = router
        self.caller = caller
        self.delegation = delegation
    }

    /// 发起能力请求；授权以绑定身份裁决，预算取操作剩余值。
    public func request(
        definition: CapabilityDefinition,
        input: JSONValue,
        operation: any OperationContext
    ) async throws -> JSONValue {
        try await router.request(
            definition: definition,
            input: input,
            caller: caller,
            delegation: delegation,
            parentRemainingBudgetMs: operation.remainingBudgetMs
        )
    }
}
