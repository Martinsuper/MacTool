//
// ResourceTransferMessages.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 资源方法 DTO（docs/plugin-sdk-protocol.md 第 11 节，下半部分）：
// - resource.write / resource.seal / resource.retain / resource.release；
// - 写入每资源最多一块在途且偏移必须连续（宿主执行）；相同偏移与
//   相同摘要的重试只确认已写内容，异内容拒绝；
// - seal 校验总长度与完整摘要，产出不可变只读资源；retain 只延长
//   自身获准持有范围；release 为幂等释放确认。
//

import CoreTypes
import Foundation

// MARK: - resource.write

/// 写入请求：租约、偏移、块数据与摘要；每块原始数据 1–256 KiB。
public struct ResourceWriteParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = [
        "context", "resourceID", "leaseID", "offset", "dataBase64", "sha256"
    ]

    /// 操作上下文。
    public let context: OperationWireContext
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 持有者租约标识。
    public let leaseID: LeaseID
    /// 起始偏移（非负，连续写入）。
    public let offset: Int64
    /// Base64 块数据（解码后 1...256 KiB）。
    public let dataBase64: String
    /// 本块 SHA-256（64 位小写十六进制）。
    public let sha256: String

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let resourceID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "resourceID", path: path),
            path: path.appending(key: "resourceID"), role: ResourceIDRole.self
        )
        let leaseID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "leaseID", path: path),
            path: path.appending(key: "leaseID"), role: LeaseIDRole.self
        )
        let offset = try ProtocolJSON.nonNegativeInteger(
            try ProtocolJSON.require(object, "offset", path: path),
            path: path.appending(key: "offset")
        )
        // 解码配额：每块原始数据最多 256 KiB，且不允许空块；
        // 存储规范化后的 Base64 便于往返一致。
        let decoded = try ProtocolJSON.base64Bytes(
            try ProtocolJSON.require(object, "dataBase64", path: path),
            path: path.appending(key: "dataBase64"),
            minBytes: 1, maxBytes: ProtocolQuotas.maxChunkBytes
        )
        let dataBase64 = ProtocolJSON.canonicalBase64(decoded)
        let sha256 = try ProtocolJSON.sha256Hex(
            try ProtocolJSON.require(object, "sha256", path: path),
            path: path.appending(key: "sha256")
        )
        self.context = context
        self.resourceID = resourceID
        self.leaseID = leaseID
        self.offset = offset
        self.dataBase64 = dataBase64
        self.sha256 = sha256
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue),
            "offset": .number(.int(offset)),
            "dataBase64": .string(dataBase64),
            "sha256": .string(sha256)
        ])
    }
}

/// 写入结果：已提交偏移（该块写入完成后按序确认）。
public struct ResourceWriteResult: ProtocolDTO {
    /// result 对象允许的字段。
    static let allowedFields: Set<String> = ["committedOffset"]

    /// 已提交偏移（非负）。
    public let committedOffset: Int64

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let committedOffset = try ProtocolJSON.nonNegativeInteger(
            try ProtocolJSON.require(object, "committedOffset", path: path),
            path: path.appending(key: "committedOffset")
        )
        self.committedOffset = committedOffset
    }

    public var jsonRepresentation: JSONValue {
        .object(["committedOffset": .number(.int(committedOffset))])
    }
}

// MARK: - resource.seal

/// 封存请求：租约、总长度与完整摘要 → 不可变只读资源。
public struct ResourceSealParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["context", "resourceID", "leaseID", "totalByteLength", "sha256"]

    /// 操作上下文。
    public let context: OperationWireContext
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 持有者租约标识。
    public let leaseID: LeaseID
    /// 总长度（非负）。
    public let totalByteLength: Int64
    /// 完整数据 SHA-256（64 位小写十六进制）。
    public let sha256: String

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let resourceID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "resourceID", path: path),
            path: path.appending(key: "resourceID"), role: ResourceIDRole.self
        )
        let leaseID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "leaseID", path: path),
            path: path.appending(key: "leaseID"), role: LeaseIDRole.self
        )
        let totalByteLength = try ProtocolJSON.nonNegativeInteger(
            try ProtocolJSON.require(object, "totalByteLength", path: path),
            path: path.appending(key: "totalByteLength")
        )
        let sha256 = try ProtocolJSON.sha256Hex(
            try ProtocolJSON.require(object, "sha256", path: path),
            path: path.appending(key: "sha256")
        )
        self.context = context
        self.resourceID = resourceID
        self.leaseID = leaseID
        self.totalByteLength = totalByteLength
        self.sha256 = sha256
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue),
            "totalByteLength": .number(.int(totalByteLength)),
            "sha256": .string(sha256)
        ])
    }
}

/// 封存结果：不可变只读资源的标识、长度与摘要。
public struct ResourceSealResult: ProtocolDTO {
    /// result 对象允许的字段。
    static let allowedFields: Set<String> = ["resourceID", "byteLength", "sha256"]

    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 总长度（非负）。
    public let byteLength: Int64
    /// 完整数据 SHA-256（64 位小写十六进制）。
    public let sha256: String

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let resourceID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "resourceID", path: path),
            path: path.appending(key: "resourceID"), role: ResourceIDRole.self
        )
        let byteLength = try ProtocolJSON.nonNegativeInteger(
            try ProtocolJSON.require(object, "byteLength", path: path),
            path: path.appending(key: "byteLength")
        )
        let sha256 = try ProtocolJSON.sha256Hex(
            try ProtocolJSON.require(object, "sha256", path: path),
            path: path.appending(key: "sha256")
        )
        self.resourceID = resourceID
        self.byteLength = byteLength
        self.sha256 = sha256
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "resourceID": .string(resourceID.rawValue),
            "byteLength": .number(.int(byteLength)),
            "sha256": .string(sha256)
        ])
    }
}

// MARK: - resource.retain

/// 续持请求：有效租约、用途与申请时长 → 经批准的新租约；不能自行
/// 改写 owner。
public struct ResourceRetainParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["context", "resourceID", "leaseID", "purpose", "requestedDurationMs"]
    /// 用途文本上限。
    static let purposeMaxCodePoints = 128

    /// 操作上下文。
    public let context: OperationWireContext
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 当前有效租约标识。
    public let leaseID: LeaseID
    /// 申请持有的用途。
    public let purpose: String
    /// 申请时长毫秒（≥ 1）。
    public let requestedDurationMs: Int64

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let resourceID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "resourceID", path: path),
            path: path.appending(key: "resourceID"), role: ResourceIDRole.self
        )
        let leaseID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "leaseID", path: path),
            path: path.appending(key: "leaseID"), role: LeaseIDRole.self
        )
        let purpose = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "purpose", path: path),
            path: path.appending(key: "purpose"), maxCodePoints: Self.purposeMaxCodePoints
        )
        let requestedDurationMs = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "requestedDurationMs", path: path),
            path: path.appending(key: "requestedDurationMs"), minimum: 1
        )
        self.context = context
        self.resourceID = resourceID
        self.leaseID = leaseID
        self.purpose = purpose
        self.requestedDurationMs = requestedDurationMs
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue),
            "purpose": .string(purpose),
            "requestedDurationMs": .number(.int(requestedDurationMs))
        ])
    }
}

/// 续持结果：经批准的新租约与其剩余毫秒。
public struct ResourceRetainResult: ProtocolDTO {
    /// result 对象允许的字段。
    static let allowedFields: Set<String> = ["newLeaseID", "expiresInMs"]

    /// 新租约标识。
    public let newLeaseID: LeaseID
    /// 新租约剩余毫秒（非负，可缺省）。
    public let expiresInMs: Int64?

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let newLeaseID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "newLeaseID", path: path),
            path: path.appending(key: "newLeaseID"), role: LeaseIDRole.self
        )
        var expiresInMs: Int64?
        if let raw = ProtocolJSON.optional(object, "expiresInMs") {
            expiresInMs = try ProtocolJSON.nonNegativeInteger(
                raw, path: path.appending(key: "expiresInMs")
            )
        }
        self.newLeaseID = newLeaseID
        self.expiresInMs = expiresInMs
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = ["newLeaseID": .string(newLeaseID.rawValue)]
        if let expiresInMs { object["expiresInMs"] = .number(.int(expiresInMs)) }
        return .object(object)
    }
}

// MARK: - resource.release

/// 释放请求：租约；操作幂等。
public struct ResourceReleaseParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["context", "resourceID", "leaseID"]

    /// 操作上下文。
    public let context: OperationWireContext
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 待释放租约标识。
    public let leaseID: LeaseID

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let resourceID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "resourceID", path: path),
            path: path.appending(key: "resourceID"), role: ResourceIDRole.self
        )
        let leaseID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "leaseID", path: path),
            path: path.appending(key: "leaseID"), role: LeaseIDRole.self
        )
        self.context = context
        self.resourceID = resourceID
        self.leaseID = leaseID
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue)
        ])
    }
}

/// 释放结果：幂等释放确认。
public struct ResourceReleaseResult: ProtocolDTO {
    /// result 对象允许的字段。
    static let allowedFields: Set<String> = ["released"]

    /// 释放是否生效（重复释放同样返回确认）。
    public let released: Bool

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let released = try ProtocolJSON.boolean(
            try ProtocolJSON.require(object, "released", path: path),
            path: path.appending(key: "released")
        )
        self.released = released
    }

    public var jsonRepresentation: JSONValue {
        .object(["released": .bool(released)])
    }
}
