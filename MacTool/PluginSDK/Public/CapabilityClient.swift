//
// CapabilityClient.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 系统能力代理（docs/plugin-sdk-protocol.md 第 1、4 节）：
// - CapabilityClient.request：申请已声明的系统能力；声明校验、
//   插件授权、系统权限和操作用途由内核裁决；
// - 能力请求始终绑定操作（capability.request 携带完整操作上下文）；
// - 能力调用不替调用方扩大授权；调用服务也不放大授权。
//

import CoreTypes
import Foundation

/// 能力定义：ID、用途与可选输入输出 schema 及副作用类别。
public struct CapabilityDefinition: Sendable, Hashable {
    /// 能力 ID（如 clipboard.write；必须在清单 capabilities 中声明）。
    public let capabilityID: CapabilityID
    /// 用途说明（非空，≤ 128 码点）。
    public let purpose: String
    /// 输入 schema（可缺省；宿主按声明校验）。
    public let inputSchema: JSONSchema?
    /// 输出 schema（可缺省）。
    public let outputSchema: JSONSchema?
    /// 副作用类别：pure / localMutation / remoteMutation。
    public let effect: EffectKind

    /// 公开构造：purpose 非空且 ≤ 128 码点，否则抛 `PluginError`。
    public init(
        capabilityID: CapabilityID,
        purpose: String,
        inputSchema: JSONSchema? = nil,
        outputSchema: JSONSchema? = nil,
        effect: EffectKind
    ) throws {
        self.capabilityID = capabilityID
        self.purpose = try SDKValueValidation.purpose(purpose)
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.effect = effect
    }
}

/// 系统能力代理：在操作上下文内申请已声明的能力。
/// 授权取调用方可委托权限、服务声明与宿主策略的交集；未授权、
/// 系统权限缺失或额度超限抛 `PluginError`。
public protocol CapabilityClient: Sendable {
    /// 发起能力请求；返回能力输出（由 outputSchema/宿主校验）。
    /// operation 标识本次申请所属操作；能力请求不脱离操作存活。
    func request(
        definition: CapabilityDefinition,
        input: JSONValue,
        operation: any OperationContext
    ) async throws -> JSONValue
}
