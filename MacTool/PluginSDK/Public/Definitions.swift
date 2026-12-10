//
// Definitions.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 命令与服务的类型化定义及服务选择（docs/plugin-sdk-protocol.md
// 第 5 节）：
// - CommandDefinition：ID、输入输出 schema、副作用类别；并发和期限
//   取清单策略与宿主限制；
// - ServiceDefinition：契约 ID、精确契约版本、方法 ID、输入输出
//   schema、副作用类别；匹配主版本后协商到具体契约版本，不在一次
//   操作中热切换实现；
// - ServiceSelection：Provider ID、账户配置 ID、所需能力；解析后
//   绑定具体版本与客户端。
//

import CoreTypes
import Foundation

/// 类型化命令定义：`Input`/`Output` 与处理器泛型一一对应。
public struct CommandDefinition<Input: Codable & Sendable, Output: Codable & Sendable>:
    Sendable, Hashable {
    /// 命令 ID（命名空间；必须已在清单声明）。
    public let id: CommandID
    /// 输入 schema（执行前校验输入）。
    public let inputSchema: JSONSchema
    /// 输出 schema（提交前校验输出）。
    public let outputSchema: JSONSchema
    /// 副作用类别：pure / localMutation / remoteMutation。
    public let effect: EffectKind

    /// 公开构造。
    public init(
        id: CommandID,
        inputSchema: JSONSchema,
        outputSchema: JSONSchema,
        effect: EffectKind
    ) {
        self.id = id
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.effect = effect
    }
}

/// 类型化服务定义：按冻结契约声明精确版本与方法。
public struct ServiceDefinition<Input: Codable & Sendable, Output: Codable & Sendable>:
    Sendable, Hashable {
    /// 服务契约 ID。
    public let contractID: ServiceContractID
    /// 精确契约版本（不在一次操作中热切换实现）。
    public let contractVersion: SemanticVersion
    /// 契约内方法 ID。
    public let methodID: MethodID
    /// 输入 schema（执行前校验输入）。
    public let inputSchema: JSONSchema
    /// 输出 schema（提交前校验输出）。
    public let outputSchema: JSONSchema
    /// 副作用类别。
    public let effect: EffectKind

    /// 公开构造。
    public init(
        contractID: ServiceContractID,
        contractVersion: SemanticVersion,
        methodID: MethodID,
        inputSchema: JSONSchema,
        outputSchema: JSONSchema,
        effect: EffectKind
    ) {
        self.contractID = contractID
        self.contractVersion = contractVersion
        self.methodID = methodID
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.effect = effect
    }
}

/// 服务选择：解析后绑定具体 Provider 版本与客户端。
/// 调用服务不能替调用方扩大授权；账户必须位于该 Provider 的授权
/// 配置范围内（宿主裁决）。
public struct ServiceSelection: Sendable, Hashable, Codable {
    /// 目标 Provider ID。
    public let providerID: ProviderID
    /// 该 Provider 的账户配置 ID（非空，最长 128 码点）。
    public let configurationID: String
    /// 本调用所需能力（调用方可委托权限与宿主策略取交集）。
    public let requiredCapabilities: [CapabilityID]

    /// 公开构造：configurationID 非空且 ≤ 128 码点，否则抛
    /// `PluginError`（kind: invalidState）。
    public init(
        providerID: ProviderID,
        configurationID: String,
        requiredCapabilities: [CapabilityID] = []
    ) throws {
        guard !configurationID.isEmpty else {
            throw PluginError.invalidState("服务选择的 configurationID 不能为空")
        }
        guard configurationID.unicodeScalars.count <= 128 else {
            throw PluginError.invalidState("configurationID 超过 128 码点")
        }
        self.providerID = providerID
        self.configurationID = configurationID
        self.requiredCapabilities = requiredCapabilities
    }
}
