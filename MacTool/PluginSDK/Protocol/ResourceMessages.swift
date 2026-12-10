//
// ResourceMessages.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 资源方法 DTO（docs/plugin-sdk-protocol.md 第 11 节，上半部分）：
// - resource.create / resource.read；
// - 业务消息：未知字段拒绝；resourceID 与 leaseID 不互换；
// - byteLength、offset、length 等一律非负安全整数，大于策略上限
//   直接拒绝；每块原始数据最多 256 KiB（ProtocolQuotas.maxChunkBytes）；
// - Base64 数据与 SHA-256（64 位小写十六进制）按字段格式校验；
//   摘要与数据的实际校验属于 T24，本层只固化传输格式。
//

import CoreTypes
import Foundation

// MARK: - 访问模式与媒体元数据

/// 资源访问模式：只读或创建中的可写；输入数据不可原地修改。
public enum ResourceAccessMode: String, CaseIterable, Sendable, Hashable, Codable {
    /// 只读（不可变数据）。
    case readOnly
    /// 创建中的可写。
    case writable
}

/// 图像元信息：原始尺寸、方向、色彩与位深（第 11 节）。
public struct ResourceImageMetadata: ProtocolDTO {
    /// 宽度（≥ 1）。
    public let width: Int64
    /// 高度（≥ 1）。
    public let height: Int64
    /// 图像方向（EXIF 语义）。
    public let orientation: ResourceOrientation
    /// 色彩空间名（如 "sRGB"，可缺省）。
    public let colorSpace: String?
    /// 位深（1–64，可缺省）。
    public let bitDepth: Int64?

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(
            object,
            allowed: ["width", "height", "orientation", "colorSpace", "bitDepth"],
            path: path
        )
        let width = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "width", path: path),
            path: path.appending(key: "width"), minimum: 1
        )
        let height = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "height", path: path),
            path: path.appending(key: "height"), minimum: 1
        )
        let orientation = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "orientation", path: path),
            path: path.appending(key: "orientation"), allowed: ResourceOrientation.allCases
        )
        var colorSpace: String?
        if let raw = ProtocolJSON.optional(object, "colorSpace") {
            colorSpace = try ProtocolJSON.string(
                raw, path: path.appending(key: "colorSpace"), maxCodePoints: 32
            )
        }
        var bitDepth: Int64?
        if let raw = ProtocolJSON.optional(object, "bitDepth") {
            bitDepth = try ProtocolJSON.integer(
                raw, path: path.appending(key: "bitDepth"), minimum: 1, maximum: 64
            )
        }
        self.width = width
        self.height = height
        self.orientation = orientation
        self.colorSpace = colorSpace
        self.bitDepth = bitDepth
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "width": .number(.int(width)),
            "height": .number(.int(height)),
            "orientation": .string(orientation.rawValue)
        ]
        if let colorSpace { object["colorSpace"] = .string(colorSpace) }
        if let bitDepth { object["bitDepth"] = .number(.int(bitDepth)) }
        return .object(object)
    }
}

/// 图像方向：8 个 EXIF 方向值。
public enum ResourceOrientation: String, CaseIterable, Sendable, Hashable, Codable {
    case up
    case upMirrored
    case down
    case downMirrored
    case left
    case leftMirrored
    case right
    case rightMirrored
}

/// 资源媒体元数据：媒体类型必填，图像附原始尺寸、方向、色彩与位深。
public struct ResourceMediaMetadata: ProtocolDTO {
    /// 对象允许的字段。
    static let allowedFields: Set<String> = ["mediaType", "image"]

    /// 媒体类型（如 "image/png"）。
    public let mediaType: String
    /// 图像元信息（媒体类型为图像时可附）。
    public let image: ResourceImageMetadata?

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let mediaType = try ProtocolJSON.mediaType(
            try ProtocolJSON.require(object, "mediaType", path: path),
            path: path.appending(key: "mediaType")
        )
        var image: ResourceImageMetadata?
        if let raw = ProtocolJSON.optional(object, "image") {
            image = try ResourceImageMetadata(
                json: raw, path: path.appending(key: "image")
            )
        }
        self.mediaType = mediaType
        self.image = image
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = ["mediaType": .string(mediaType)]
        if let image { object["image"] = image.jsonRepresentation }
        return .object(object)
    }
}

// MARK: - resource.create

/// 创建资源请求：用途、媒体类型与预计长度 → 可写租约；需额度与
/// 能力批准（额度执行属于宿主）。
public struct ResourceCreateParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["context", "purpose", "media", "expectedByteLength"]
    /// 用途文本上限。
    static let purposeMaxCodePoints = 128

    /// 操作上下文。
    public let context: OperationWireContext
    /// 用途（消费者作用域与用途说明）。
    public let purpose: String
    /// 媒体元数据（含媒体类型）。
    public let media: ResourceMediaMetadata
    /// 预计长度（非负安全整数）。
    public let expectedByteLength: Int64

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let purpose = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "purpose", path: path),
            path: path.appending(key: "purpose"), maxCodePoints: Self.purposeMaxCodePoints
        )
        let media = try ResourceMediaMetadata(
            json: try ProtocolJSON.require(object, "media", path: path),
            path: path.appending(key: "media")
        )
        let expectedByteLength = try ProtocolJSON.nonNegativeInteger(
            try ProtocolJSON.require(object, "expectedByteLength", path: path),
            path: path.appending(key: "expectedByteLength")
        )
        self.context = context
        self.purpose = purpose
        self.media = media
        self.expectedByteLength = expectedByteLength
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "purpose": .string(purpose),
            "media": media.jsonRepresentation,
            "expectedByteLength": .number(.int(expectedByteLength))
        ])
    }
}

/// 创建结果：数据对象、可写租约、访问模式、当前长度与租约剩余。
public struct ResourceCreateResult: ProtocolDTO {
    /// result 对象允许的字段。
    static let allowedFields: Set<String> = [
        "resourceID", "leaseID", "access", "byteLength", "expiresInMs"
    ]

    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 本次持有者的租约标识。
    public let leaseID: LeaseID
    /// 访问模式（创建返回可写）。
    public let access: ResourceAccessMode
    /// 当前总长度（非负，可缺省）。
    public let byteLength: Int64?
    /// 该次传输时剩余租约毫秒（可缺省）。
    public let expiresInMs: Int64?

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let resourceID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "resourceID", path: path),
            path: path.appending(key: "resourceID"), role: ResourceIDRole.self
        )
        let leaseID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "leaseID", path: path),
            path: path.appending(key: "leaseID"), role: LeaseIDRole.self
        )
        let access = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "access", path: path),
            path: path.appending(key: "access"), allowed: ResourceAccessMode.allCases
        )
        guard access == .writable else {
            throw ProtocolDecodeError(
                path: path.appending(key: "access"), message: "resource.create 必须返回可写租约"
            )
        }
        var byteLength: Int64?
        if let raw = ProtocolJSON.optional(object, "byteLength") {
            byteLength = try ProtocolJSON.nonNegativeInteger(
                raw, path: path.appending(key: "byteLength")
            )
        }
        var expiresInMs: Int64?
        if let raw = ProtocolJSON.optional(object, "expiresInMs") {
            expiresInMs = try ProtocolJSON.nonNegativeInteger(
                raw, path: path.appending(key: "expiresInMs")
            )
        }
        self.resourceID = resourceID
        self.leaseID = leaseID
        self.access = access
        self.byteLength = byteLength
        self.expiresInMs = expiresInMs
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue),
            "access": .string(access.rawValue)
        ]
        if let byteLength { object["byteLength"] = .number(.int(byteLength)) }
        if let expiresInMs { object["expiresInMs"] = .number(.int(expiresInMs)) }
        return .object(object)
    }
}

// MARK: - resource.read

/// 读取请求：租约、偏移与长度；读取每资源最多四块在途（宿主执行）。
public struct ResourceReadParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["context", "resourceID", "leaseID", "offset", "length"]

    /// 操作上下文。
    public let context: OperationWireContext
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 持有者租约标识。
    public let leaseID: LeaseID
    /// 起始偏移（非负）。
    public let offset: Int64
    /// 请求长度（1...256 KiB）。
    public let length: Int64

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
        let length = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "length", path: path),
            path: path.appending(key: "length"),
            minimum: 1, maximum: Int64(ProtocolQuotas.maxChunkBytes)
        )
        self.context = context
        self.resourceID = resourceID
        self.leaseID = leaseID
        self.offset = offset
        self.length = length
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "resourceID": .string(resourceID.rawValue),
            "leaseID": .string(leaseID.rawValue),
            "offset": .number(.int(offset)),
            "length": .number(.int(length))
        ])
    }
}

/// 读取结果：Base64 数据、实际长度、SHA-256 与是否结束。
public struct ResourceReadResult: ProtocolDTO {
    /// result 对象允许的字段。
    static let allowedFields: Set<String> = ["dataBase64", "actualLength", "sha256", "isFinal"]

    /// Base64 数据（解码后 ≤ 256 KiB）。
    public let dataBase64: String
    /// 实际长度（与 Base64 解码字节数一致）。
    public let actualLength: Int64
    /// 本块 SHA-256（64 位小写十六进制）。
    public let sha256: String
    /// 是否已到数据末尾。
    public let isFinal: Bool

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let decoded = try ProtocolJSON.base64Bytes(
            try ProtocolJSON.require(object, "dataBase64", path: path),
            path: path.appending(key: "dataBase64"),
            minBytes: 0, maxBytes: ProtocolQuotas.maxChunkBytes
        )
        let actualLength = try ProtocolJSON.nonNegativeInteger(
            try ProtocolJSON.require(object, "actualLength", path: path),
            path: path.appending(key: "actualLength")
        )
        guard Int64(decoded.count) == actualLength else {
            throw ProtocolDecodeError(
                path: path.appending(key: "actualLength"),
                message: "actualLength \(actualLength) 与 Base64 解码字节数 \(decoded.count) 不一致"
            )
        }
        let sha256 = try ProtocolJSON.sha256Hex(
            try ProtocolJSON.require(object, "sha256", path: path),
            path: path.appending(key: "sha256")
        )
        let isFinal = try ProtocolJSON.boolean(
            try ProtocolJSON.require(object, "isFinal", path: path),
            path: path.appending(key: "isFinal")
        )
        self.dataBase64 = ProtocolJSON.canonicalBase64(decoded)
        self.sha256 = sha256
        self.actualLength = actualLength
        self.isFinal = isFinal
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "dataBase64": .string(dataBase64),
            "actualLength": .number(.int(actualLength)),
            "sha256": .string(sha256),
            "isFinal": .bool(isFinal)
        ])
    }
}
