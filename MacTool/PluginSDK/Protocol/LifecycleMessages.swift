//
// LifecycleMessages.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 生命周期方法 DTO（docs/plugin-sdk-protocol.md 第 7、8.1 节）：
// - plugin.initialize / plugin.activate / plugin.deactivate / plugin.health；
// - 控制消息：DTO 解码容忍新增可选字段（第 2.1、14 节兼容规则）；
// - 停用结果 released 为布尔值，residuals 仅列资源种类与数量，
//   非空时宿主不得重新使用该实例。
//

import CoreTypes
import Foundation

// MARK: - plugin.initialize

/// 初始化请求：宿主提供身份、会话、支持的协议版本、必需/可选特性
/// 与协商额度。
public struct InitializeParams: ProtocolDTO {
    /// 特性名字符串上限。
    static let featureMaxCodePoints = 64

    /// 插件命名空间 ID。
    public let pluginID: PluginID
    /// 会话标识。
    public let sessionID: SessionID
    /// 宿主支持的协议主版本（非空）。
    public let protocolVersions: [ProtocolVersion]
    /// 宿主 API 语义化版本（如 "1.0.0"）。
    public let hostAPI: SemanticVersion
    /// 必需特性：缺失则拒绝（第 7 节）。
    public let requiredFeatures: [String]
    /// 可选特性（可缺省）。
    public let optionalFeatures: [String]
    /// 宿主额度提案。
    public let limits: NegotiationLimits

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
        let sessionID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "sessionID", path: path),
            path: path.appending(key: "sessionID"), role: SessionIDRole.self
        )
        let protocolVersions = try Self.decodeProtocolVersions(
            try ProtocolJSON.require(object, "protocolVersions", path: path),
            path: path.appending(key: "protocolVersions")
        )
        let hostAPI = try ProtocolJSON.semanticVersion(
            try ProtocolJSON.require(object, "hostAPI", path: path),
            path: path.appending(key: "hostAPI")
        )
        let requiredFeatures = try Self.decodeFeatures(
            try ProtocolJSON.require(object, "requiredFeatures", path: path),
            path: path.appending(key: "requiredFeatures")
        )
        var optionalFeatures: [String] = []
        if let raw = ProtocolJSON.optional(object, "optionalFeatures") {
            optionalFeatures = try Self.decodeFeatures(
                raw, path: path.appending(key: "optionalFeatures")
            )
        }
        let limits = try NegotiationLimits(
            json: try ProtocolJSON.require(object, "limits", path: path),
            path: path.appending(key: "limits")
        )
        self.pluginID = pluginID
        self.sessionID = sessionID
        self.protocolVersions = protocolVersions
        self.hostAPI = hostAPI
        self.requiredFeatures = requiredFeatures
        self.optionalFeatures = optionalFeatures
        self.limits = limits
    }

    private static func decodeProtocolVersions(_ json: JSONValue, path: JSONPath) throws -> [ProtocolVersion] {
        guard case .array(let elements) = json, !elements.isEmpty else {
            throw ProtocolDecodeError(path: path, message: "protocolVersions 必须为非空数组")
        }
        var seen = Set<Int>()
        return try elements.enumerated().map { index, element -> ProtocolVersion in
            let version = try ProtocolJSON.protocolVersion(
                element, path: path.appending(index: index)
            )
            guard seen.insert(version.major).inserted else {
                throw ProtocolDecodeError(
                    path: path.appending(index: index),
                    message: "protocolVersions 存在重复版本 \(version.major)"
                )
            }
            return version
        }
    }

    static func decodeFeatures(_ json: JSONValue, path: JSONPath) throws -> [String] {
        guard case .array(let elements) = json else {
            throw ProtocolDecodeError(path: path, message: "特性列表必须为数组")
        }
        var seen = Set<String>()
        return try elements.enumerated().map { index, element -> String in
            let raw = try ProtocolJSON.string(
                element, path: path.appending(index: index),
                maxCodePoints: featureMaxCodePoints
            )
            guard seen.insert(raw).inserted else {
                throw ProtocolDecodeError(
                    path: path.appending(index: index), message: "特性重复：\(raw)"
                )
            }
            return raw
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "pluginID": .string(pluginID.rawValue),
            "sessionID": .string(sessionID.rawValue),
            "protocolVersions": .array(protocolVersions.map { .number(.int(Int64($0.major))) }),
            "hostAPI": .string(hostAPI.description),
            "requiredFeatures": .array(requiredFeatures.map { .string($0) }),
            "limits": limits.jsonRepresentation
        ]
        if !optionalFeatures.isEmpty {
            object["optionalFeatures"] = .array(optionalFeatures.map { .string($0) })
        }
        return .object(object)
    }
}

/// 初始化结果：插件自报身份与协商结果；宿主须与已验证清单及
/// 实际启动进程交叉核对，不能仅凭插件自报身份授权。
public struct InitializeResult: ProtocolDTO {
    /// 插件命名空间 ID（回显）。
    public let pluginID: PluginID
    /// 插件版本。
    public let pluginVersion: SemanticVersion
    /// 选定的协议主版本。
    public let protocolVersion: ProtocolVersion
    /// 实际支持的特性（包含 requiredFeatures）。
    public let features: [String]
    /// 协商后的额度（取双方较小值）。
    public let limits: NegotiationLimits
    /// 声明的服务契约绑定（1.0 示例为空数组）。
    public let serviceContracts: [JSONValue]

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
        let pluginVersion = try ProtocolJSON.semanticVersion(
            try ProtocolJSON.require(object, "pluginVersion", path: path),
            path: path.appending(key: "pluginVersion")
        )
        let protocolVersion = try ProtocolJSON.protocolVersion(
            try ProtocolJSON.require(object, "protocolVersion", path: path),
            path: path.appending(key: "protocolVersion")
        )
        let features = try InitializeParams.decodeFeatures(
            try ProtocolJSON.require(object, "features", path: path),
            path: path.appending(key: "features")
        )
        let limits = try NegotiationLimits(
            json: try ProtocolJSON.require(object, "limits", path: path),
            path: path.appending(key: "limits")
        )
        let serviceContracts = try Self.decodeServiceContracts(
            try ProtocolJSON.require(object, "serviceContracts", path: path),
            path: path.appending(key: "serviceContracts")
        )
        self.pluginID = pluginID
        self.pluginVersion = pluginVersion
        self.protocolVersion = protocolVersion
        self.features = features
        self.limits = limits
        self.serviceContracts = serviceContracts
    }

    private static func decodeServiceContracts(_ json: JSONValue, path: JSONPath) throws -> [JSONValue] {
        guard case .array(let elements) = json else {
            throw ProtocolDecodeError(path: path, message: "serviceContracts 必须为数组")
        }
        for (index, element) in elements.enumerated() {
            guard case .object = element else {
                throw ProtocolDecodeError(
                    path: path.appending(index: index),
                    message: "serviceContracts 元素必须是对象"
                )
            }
        }
        return elements
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "pluginID": .string(pluginID.rawValue),
            "pluginVersion": .string(pluginVersion.description),
            "protocolVersion": .number(.int(Int64(protocolVersion.major))),
            "features": .array(features.map { .string($0) }),
            "limits": limits.jsonRepresentation,
            "serviceContracts": .array(serviceContracts)
        ])
    }
}

// MARK: - plugin.activate

/// 激活请求：会话、新的代次与已批准能力描述。
public struct ActivateParams: ProtocolDTO {
    /// 会话标识。
    public let sessionID: SessionID
    /// 本代次唯一代次标识。
    public let generation: GenerationID
    /// 已批准能力描述（数组，每项为对象）。
    public let grantedCapabilities: [JSONValue]

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let sessionID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "sessionID", path: path),
            path: path.appending(key: "sessionID"), role: SessionIDRole.self
        )
        let generation = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "generation", path: path),
            path: path.appending(key: "generation"), role: GenerationIDRole.self
        )
        let grantedRaw = try ProtocolJSON.require(object, "grantedCapabilities", path: path)
        guard case .array(let elements) = grantedRaw else {
            throw ProtocolDecodeError(
                path: path.appending(key: "grantedCapabilities"),
                message: "grantedCapabilities 必须为数组"
            )
        }
        for (index, element) in elements.enumerated() {
            guard case .object = element else {
                throw ProtocolDecodeError(
                    path: path.appending(key: "grantedCapabilities").appending(index: index),
                    message: "已批准能力描述必须是对象"
                )
            }
        }
        self.sessionID = sessionID
        self.generation = generation
        self.grantedCapabilities = elements
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "sessionID": .string(sessionID.rawValue),
            "generation": .string(generation.rawValue),
            "grantedCapabilities": .array(grantedCapabilities)
        ])
    }
}

/// 激活结果：该代次实际绑定的命令与 Provider 清单；返回集必须与
/// 清单和当前策略匹配，不接受临时新增入口。
public struct ActivateResult: ProtocolDTO {
    /// 本代次代次标识。
    public let generation: GenerationID
    /// 实际绑定的命令 ID。
    public let commandIDs: [CommandID]
    /// 实际绑定的 Provider ID。
    public let providerIDs: [ProviderID]

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let generation = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "generation", path: path),
            path: path.appending(key: "generation"), role: GenerationIDRole.self
        )
        let commandIDs = try Self.decodeIDs(
            try ProtocolJSON.require(object, "commandIDs", path: path),
            path: path.appending(key: "commandIDs"),
            role: CommandIDRole.self
        )
        let providerIDs = try Self.decodeIDs(
            try ProtocolJSON.require(object, "providerIDs", path: path),
            path: path.appending(key: "providerIDs"),
            role: ProviderIDRole.self
        )
        self.generation = generation
        self.commandIDs = commandIDs
        self.providerIDs = providerIDs
    }

    private static func decodeIDs<Role: IdentifierRole>(
        _ json: JSONValue, path: JSONPath, role: Role.Type
    ) throws -> [TypedID<Role>] {
        guard case .array(let elements) = json else {
            throw ProtocolDecodeError(path: path, message: "绑定清单必须为数组")
        }
        var seen = Set<String>()
        return try elements.enumerated().map { index, element -> TypedID<Role> in
            let id = try ProtocolJSON.namespacedID(
                element, path: path.appending(index: index), role: role
            )
            guard seen.insert(id.rawValue).inserted else {
                throw ProtocolDecodeError(
                    path: path.appending(index: index), message: "绑定清单存在重复 ID：\(id.rawValue)"
                )
            }
            return id
        }
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "generation": .string(generation.rawValue),
            "commandIDs": .array(commandIDs.map { .string($0.rawValue) }),
            "providerIDs": .array(providerIDs.map { .string($0.rawValue) })
        ])
    }
}

// MARK: - plugin.deactivate

/// 停用原因（docs/plugin-sdk-protocol.md 第 3 节 / 第 8.1 节）。
public enum DeactivationReason: String, CaseIterable, Sendable, Hashable, Codable {
    case disabled
    case idle
    case shutdown
    case update
    case activationFailed
    case fault
}

/// 停用请求：会话、代次与停用原因。
public struct DeactivateParams: ProtocolDTO {
    /// 会话标识。
    public let sessionID: SessionID
    /// 目标代次。
    public let generation: GenerationID
    /// 停用原因。
    public let reason: DeactivationReason

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let sessionID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "sessionID", path: path),
            path: path.appending(key: "sessionID"), role: SessionIDRole.self
        )
        let generation = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "generation", path: path),
            path: path.appending(key: "generation"), role: GenerationIDRole.self
        )
        let reason = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "reason", path: path),
            path: path.appending(key: "reason"), allowed: DeactivationReason.allCases
        )
        self.sessionID = sessionID
        self.generation = generation
        self.reason = reason
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "sessionID": .string(sessionID.rawValue),
            "generation": .string(generation.rawValue),
            "reason": .string(reason.rawValue)
        ])
    }
}

/// 残留摘要：仅列资源种类与数量；非空时宿主不得重新使用该实例。
public struct ResourceResidualSummary: ProtocolDTO {
    /// 种类名上限。
    static let kindMaxCodePoints = 64

    /// 资源种类（如 "lease"、"task"、"listener"）。
    public let kind: String
    /// 数量（≥ 1；残留即存在）。
    public let count: Int64

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let kind = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "kind", path: path),
            path: path.appending(key: "kind"), maxCodePoints: Self.kindMaxCodePoints
        )
        let count = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "count", path: path),
            path: path.appending(key: "count"), minimum: 1
        )
        self.kind = kind
        self.count = count
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "kind": .string(kind),
            "count": .number(.int(count))
        ])
    }
}

/// 停用结果：清理是否完成与残留摘要。
public struct DeactivateResult: ProtocolDTO {
    /// 目标代次。
    public let generation: GenerationID
    /// 清理是否完成。
    public let released: Bool
    /// 残留资源种类与数量摘要。
    public let residuals: [ResourceResidualSummary]

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let generation = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "generation", path: path),
            path: path.appending(key: "generation"), role: GenerationIDRole.self
        )
        let released = try ProtocolJSON.boolean(
            try ProtocolJSON.require(object, "released", path: path),
            path: path.appending(key: "released")
        )
        let residualsRaw = try ProtocolJSON.require(object, "residuals", path: path)
        guard case .array(let elements) = residualsRaw else {
            throw ProtocolDecodeError(
                path: path.appending(key: "residuals"), message: "residuals 必须为数组"
            )
        }
        let residuals = try elements.enumerated().map { index, element -> ResourceResidualSummary in
            try ResourceResidualSummary(
                json: element, path: path.appending(key: "residuals").appending(index: index)
            )
        }
        self.generation = generation
        self.released = released
        self.residuals = residuals
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "generation": .string(generation.rawValue),
            "released": .bool(released),
            "residuals": .array(residuals.map(\.jsonRepresentation))
        ])
    }
}

// MARK: - plugin.health

/// 健康快照状态（对齐第 7 节连接状态机的运行态）。
public enum HealthState: String, CaseIterable, Sendable, Hashable, Codable {
    case ready
    case activating
    case active
    case stopping
}

/// 健康请求：仅检查消息循环与状态，不发起网络业务（第 13 节）。
public struct HealthParams: ProtocolDTO {
    /// 会话标识。
    public let sessionID: SessionID

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let sessionID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "sessionID", path: path),
            path: path.appending(key: "sessionID"), role: SessionIDRole.self
        )
        self.sessionID = sessionID
    }

    public var jsonRepresentation: JSONValue {
        .object(["sessionID": .string(sessionID.rawValue)])
    }
}

/// 健康结果：状态、可选代次、活跃操作数与资源计数。
public struct HealthResult: ProtocolDTO {
    /// 健康状态。
    public let state: HealthState
    /// 当前代次（可缺省，如尚未激活）。
    public let generation: GenerationID?
    /// 活跃操作数（≥ 0，可缺省）。
    public let activeOperations: Int64?
    /// 资源计数（≥ 0，可缺省）。
    public let resourceCount: Int64?

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let state = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "state", path: path),
            path: path.appending(key: "state"), allowed: HealthState.allCases
        )
        var generation: GenerationID?
        if let raw = ProtocolJSON.optional(object, "generation") {
            generation = try ProtocolJSON.opaqueID(
                raw, path: path.appending(key: "generation"), role: GenerationIDRole.self
            )
        }
        var activeOperations: Int64?
        if let raw = ProtocolJSON.optional(object, "activeOperations") {
            activeOperations = try ProtocolJSON.nonNegativeInteger(
                raw, path: path.appending(key: "activeOperations")
            )
        }
        var resourceCount: Int64?
        if let raw = ProtocolJSON.optional(object, "resourceCount") {
            resourceCount = try ProtocolJSON.nonNegativeInteger(
                raw, path: path.appending(key: "resourceCount")
            )
        }
        self.state = state
        self.generation = generation
        self.activeOperations = activeOperations
        self.resourceCount = resourceCount
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = ["state": .string(state.rawValue)]
        if let generation { object["generation"] = .string(generation.rawValue) }
        if let activeOperations {
            object["activeOperations"] = .number(.int(activeOperations))
        }
        if let resourceCount { object["resourceCount"] = .number(.int(resourceCount)) }
        return .object(object)
    }
}
