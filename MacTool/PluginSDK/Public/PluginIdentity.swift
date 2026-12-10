//
// PluginIdentity.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 身份值类型（docs/plugin-sdk-protocol.md 第 2 节）：
// - PluginIdentity：插件命名空间 ID + 语义化版本（显示名称不参与路由）；
// - RuntimeIdentity：会话 + 运行代次（每次激活唯一，原生实例同样具备）；
// - OperationIdentity：操作 + 可选父操作（子操作归属由内核核验）；
// - 全部字段复用 CoreTypes 已校验的 TypedID / SemanticVersion：公开
//   初始化器接受已通过校验的强类型值，非法 ID 在 CoreTypes 构造层
//   即被拒绝；Hashable/Sendable/Codable 完整，可跨并发域传递。
//

import CoreTypes
import Foundation

/// 插件身份：命名空间 ID 与插件版本。
public struct PluginIdentity: Sendable, Hashable, Codable, CustomStringConvertible {
    /// 插件命名空间 ID（来自清单，稳定不变）。
    public let pluginID: PluginID
    /// 插件语义化版本（来自清单）。
    public let pluginVersion: SemanticVersion

    /// 公开构造：两个分量均已通过各自格式校验。
    public init(pluginID: PluginID, pluginVersion: SemanticVersion) {
        self.pluginID = pluginID
        self.pluginVersion = pluginVersion
    }

    public var description: String {
        "\(pluginID.rawValue)@\(pluginVersion.description)"
    }
}

/// 运行身份：会话与代次；一次会话可有多次激活，每次激活是新代次。
public struct RuntimeIdentity: Sendable, Hashable, Codable, CustomStringConvertible {
    /// 会话标识（宿主生成，连接内唯一）。
    public let sessionID: SessionID
    /// 运行代次（每次激活唯一，不透明字符串）。
    public let generation: GenerationID

    /// 公开构造：两个分量均已通过格式校验。
    public init(sessionID: SessionID, generation: GenerationID) {
        self.sessionID = sessionID
        self.generation = generation
    }

    public var description: String {
        "\(sessionID.rawValue)/\(generation.rawValue)"
    }
}

/// 操作身份：一次业务调用的唯一标识与可选父操作。
public struct OperationIdentity: Sendable, Hashable, Codable, CustomStringConvertible {
    /// 操作标识（宿主任务协调器生成）。
    public let operationID: OperationID
    /// 可选父操作标识（子操作由内核核验归属）。
    public let parentOperationID: OperationID?

    /// 公开构造。
    public init(operationID: OperationID, parentOperationID: OperationID? = nil) {
        self.operationID = operationID
        self.parentOperationID = parentOperationID
    }

    public var description: String {
        if let parentOperationID {
            return "\(parentOperationID.rawValue)→\(operationID.rawValue)"
        }
        return operationID.rawValue
    }
}
