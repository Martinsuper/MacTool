//
// InvocationMessages.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 命令、服务与能力方法 DTO（docs/plugin-sdk-protocol.md 第 8.1 节）：
// - command.execute / service.invoke / capability.request；
// - 业务消息：未知字段拒绝（第 2.1 节）；
// - 请求 streams 是宿主已分配的 {streamID, mediaType} 数组，结果
//   streams 为 {streamID, lastSeq} 数组；普通调用使用空数组；
// - service.invoke 的契约版本为精确语义化版本，账户必须位于该
//   Provider 的授权配置范围内。
//

import CoreTypes
import Foundation

// MARK: - command.execute

/// 命令执行请求：操作上下文、命令 ID、输入与已分配流。
public struct CommandExecuteParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["context", "commandID", "input", "streams"]

    /// 操作上下文。
    public let context: OperationWireContext
    /// 命令 ID（命名空间）。
    public let commandID: CommandID
    /// 业务输入（由命令 inputSchema 校验）。
    public let input: JSONValue
    /// 宿主已分配的流；普通调用为空数组。
    public let streams: [StreamDescriptor]

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let commandID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "commandID", path: path),
            path: path.appending(key: "commandID"), role: CommandIDRole.self
        )
        let input = try ProtocolJSON.require(object, "input", path: path)
        var streams: [StreamDescriptor] = []
        if let raw = ProtocolJSON.optional(object, "streams") {
            streams = try Self.decodeStreams(raw, path: path.appending(key: "streams"))
        }
        self.context = context
        self.commandID = commandID
        self.input = input
        self.streams = streams
    }

    static func decodeStreams(_ json: JSONValue, path: JSONPath) throws -> [StreamDescriptor] {
        guard case .array(let elements) = json else {
            throw ProtocolDecodeError(path: path, message: "streams 必须为数组")
        }
        return try elements.enumerated().map { index, element in
            try StreamDescriptor(json: element, path: path.appending(index: index))
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "context": context.jsonRepresentation,
            "commandID": .string(commandID.rawValue),
            "input": input
        ]
        if !streams.isEmpty {
            object["streams"] = .array(streams.map(\.jsonRepresentation))
        }
        return .object(object)
    }
}

// MARK: - service.invoke

/// 服务调用请求：调用者身份、代次与子操作上下文由宿主重建，
/// 不信任 input 中自报的身份字段。
public struct ServiceInvokeParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = [
        "context", "providerID", "configurationID", "contractID",
        "contractVersion", "methodID", "input", "streams"
    ]
    /// 账户配置 ID 上限。
    static let configurationIDMaxCodePoints = 128

    /// 操作上下文（含子操作标识）。
    public let context: OperationWireContext
    /// Provider ID。
    public let providerID: ProviderID
    /// 账户配置 ID（必须位于该 Provider 的授权配置范围内）。
    public let configurationID: String
    /// 服务契约 ID。
    public let contractID: ServiceContractID
    /// 精确契约版本（匹配后不在一次操作中热切换实现）。
    public let contractVersion: SemanticVersion
    /// 契约内方法 ID。
    public let methodID: MethodID
    /// 业务输入。
    public let input: JSONValue
    /// 宿主已分配的流；普通调用为空数组。
    public let streams: [StreamDescriptor]

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let providerID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "providerID", path: path),
            path: path.appending(key: "providerID"), role: ProviderIDRole.self
        )
        let configurationID = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "configurationID", path: path),
            path: path.appending(key: "configurationID"),
            maxCodePoints: Self.configurationIDMaxCodePoints
        )
        let contractID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "contractID", path: path),
            path: path.appending(key: "contractID"), role: ServiceContractIDRole.self
        )
        let contractVersion = try ProtocolJSON.semanticVersion(
            try ProtocolJSON.require(object, "contractVersion", path: path),
            path: path.appending(key: "contractVersion")
        )
        let methodID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "methodID", path: path),
            path: path.appending(key: "methodID"), role: MethodIDRole.self
        )
        let input = try ProtocolJSON.require(object, "input", path: path)
        var streams: [StreamDescriptor] = []
        if let raw = ProtocolJSON.optional(object, "streams") {
            streams = try CommandExecuteParams.decodeStreams(
                raw, path: path.appending(key: "streams")
            )
        }
        self.context = context
        self.providerID = providerID
        self.configurationID = configurationID
        self.contractID = contractID
        self.contractVersion = contractVersion
        self.methodID = methodID
        self.input = input
        self.streams = streams
    }

    public var jsonRepresentation: JSONValue {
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
        return .object(object)
    }
}

// MARK: - capability.request

/// 能力请求：插件 → 宿主；能力声明校验、插件授权、系统权限与
/// 操作用途由内核裁决。
public struct CapabilityRequestParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["context", "capabilityID", "input"]

    /// 操作上下文。
    public let context: OperationWireContext
    /// 能力 ID。
    public let capabilityID: CapabilityID
    /// 能力输入。
    public let input: JSONValue

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let capabilityID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "capabilityID", path: path),
            path: path.appending(key: "capabilityID"), role: CapabilityIDRole.self
        )
        let input = try ProtocolJSON.require(object, "input", path: path)
        self.context = context
        self.capabilityID = capabilityID
        self.input = input
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "capabilityID": .string(capabilityID.rawValue),
            "input": input
        ])
    }
}

/// 能力请求结果：子操作标识与能力输出。
public struct CapabilityRequestResult: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["operationID", "output"]

    /// 子操作标识。
    public let operationID: OperationID
    /// 能力输出。
    public let output: JSONValue

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let operationID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "operationID", path: path),
            path: path.appending(key: "operationID"), role: OperationIDRole.self
        )
        let output = try ProtocolJSON.require(object, "output", path: path)
        self.operationID = operationID
        self.output = output
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "operationID": .string(operationID.rawValue),
            "output": output
        ])
    }
}
