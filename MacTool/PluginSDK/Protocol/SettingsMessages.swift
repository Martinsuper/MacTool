//
// SettingsMessages.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 设置方法 DTO（docs/plugin-sdk-protocol.md 第 8.1 节）：
// - settings.snapshot / settings.update；
// - 快照含配置版本 revision；写入为整份替换，并发写入使用
//   expectedRevision 比较，版本冲突返回 revisionConflict（1001 类），
//   绝不静默覆盖；
// - 业务消息：未知字段拒绝；values 必须为对象；revision 非负安全整数。
//

import CoreTypes
import Foundation

// MARK: - settings.snapshot

/// 配置快照请求：操作上下文与命名空间路由。
public struct SettingsSnapshotParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["context", "route"]

    /// 操作上下文。
    public let context: OperationWireContext
    /// 设置路由（命名空间 ID 形式）。
    public let route: String

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let route = try ProtocolJSON.settingsRoute(
            try ProtocolJSON.require(object, "route", path: path),
            path: path.appending(key: "route")
        )
        self.context = context
        self.route = route
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "route": .string(route)
        ])
    }
}

/// 配置快照结果：配置版本与完整值对象。
public struct SettingsSnapshotResult: ProtocolDTO {
    /// result 对象允许的字段。
    static let allowedFields: Set<String> = ["revision", "values"]

    /// 配置版本（非负安全整数）。
    public let revision: Int64
    /// 完整配置值（对象）。
    public let values: JSONValue

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let revision = try ProtocolJSON.nonNegativeInteger(
            try ProtocolJSON.require(object, "revision", path: path),
            path: path.appending(key: "revision")
        )
        let values = try ProtocolJSON.require(object, "values", path: path)
        guard case .object = values else {
            throw ProtocolDecodeError(
                path: path.appending(key: "values"), message: "values 必须为对象"
            )
        }
        self.revision = revision
        self.values = values
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "revision": .number(.int(revision)),
            "values": values
        ])
    }
}

// MARK: - settings.update

/// 配置写入请求：整份替换 values；并发覆盖以 expectedRevision 比较。
public struct SettingsUpdateParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["context", "route", "expectedRevision", "values"]

    /// 操作上下文。
    public let context: OperationWireContext
    /// 设置路由。
    public let route: String
    /// 预期版本（非负安全整数）。
    public let expectedRevision: Int64
    /// 完整配置值（整份替换）。
    public let values: JSONValue

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let route = try ProtocolJSON.settingsRoute(
            try ProtocolJSON.require(object, "route", path: path),
            path: path.appending(key: "route")
        )
        let expectedRevision = try ProtocolJSON.nonNegativeInteger(
            try ProtocolJSON.require(object, "expectedRevision", path: path),
            path: path.appending(key: "expectedRevision")
        )
        let values = try ProtocolJSON.require(object, "values", path: path)
        guard case .object = values else {
            throw ProtocolDecodeError(
                path: path.appending(key: "values"), message: "values 必须为对象"
            )
        }
        self.context = context
        self.route = route
        self.expectedRevision = expectedRevision
        self.values = values
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "route": .string(route),
            "expectedRevision": .number(.int(expectedRevision)),
            "values": values
        ])
    }
}

/// 配置写入结果：替换后的新版本。
public struct SettingsUpdateResult: ProtocolDTO {
    /// result 对象允许的字段。
    static let allowedFields: Set<String> = ["revision"]

    /// 新配置版本（非负安全整数）。
    public let revision: Int64

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let revision = try ProtocolJSON.nonNegativeInteger(
            try ProtocolJSON.require(object, "revision", path: path),
            path: path.appending(key: "revision")
        )
        self.revision = revision
    }

    public var jsonRepresentation: JSONValue {
        .object(["revision": .number(.int(revision))])
    }
}
