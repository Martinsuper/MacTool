//
// ResourceAccess.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 资源句柄与数据租约接口（docs/plugin-sdk-protocol.md 第 11 节）：
// - 强类型接口：create/read/write/seal/retain/release；全部请求与
//   结果值为不可变 Sendable 值类型，复用 ResourceID/LeaseID/
//   ResourceAccessMode/ResourceMediaMetadata；
// - resourceID 与 leaseID 不互换；只使用已授权句柄，逐次检查代次
//   与额度（宿主执行）；输入数据不可原地修改；
// - 读取每资源最多四块在途、写入每资源最多一块且偏移连续；每块
//   原始数据 1–256 KiB（请求值构造层即校验）；
// - seal 校验总长度与完整摘要；retain 只延长自身获准持有范围；
//   release 幂等。
//

import CoreTypes
import Foundation

// MARK: - create

/// 创建资源请求：用途、媒体元数据与预计长度。
public struct ResourceCreateRequest: Sendable, Hashable {
    /// 用途（消费者作用域与用途说明；非空，≤ 128 码点）。
    public let purpose: String
    /// 媒体元数据（含媒体类型）。
    public let media: ResourceMediaMetadata
    /// 预计长度（非负安全整数；整体额度在创建前预留）。
    public let expectedByteLength: Int64

    /// 公开构造：purpose 非空且 ≤ 128 码点、预计长度非负，否则抛
    /// `PluginError`（kind: invalidState）。
    public init(purpose: String, media: ResourceMediaMetadata, expectedByteLength: Int64) throws {
        self.purpose = try SDKValueValidation.purpose(purpose)
        guard expectedByteLength >= 0 else {
            throw PluginError.invalidState("预计长度不能为负数")
        }
        self.media = media
        self.expectedByteLength = expectedByteLength
    }
}

/// 数据租约：数据对象标识、本次持有者的租约与访问模式。
/// resourceID 与 leaseID 不互换；租约绑定会话、代次与操作。
public struct ResourceLease: Sendable, Hashable, Codable {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 本次持有者的租约标识。
    public let leaseID: LeaseID
    /// 访问模式：readOnly（不可变数据）或 writable（创建中）。
    public let access: ResourceAccessMode
    /// 当前总长度（可缺省）。
    public let byteLength: Int64?
    /// 该次传输时剩余租约毫秒（可缺省；不改变宿主单调时钟上限）。
    public let expiresInMs: Int64?

    /// 公开构造：byteLength/expiresInMs 出现时必须非负。
    public init(
        resourceID: ResourceID,
        leaseID: LeaseID,
        access: ResourceAccessMode,
        byteLength: Int64? = nil,
        expiresInMs: Int64? = nil
    ) throws {
        if let byteLength, byteLength < 0 {
            throw PluginError.invalidState("租约 byteLength 不能为负数")
        }
        if let expiresInMs, expiresInMs < 0 {
            throw PluginError.invalidState("租约 expiresInMs 不能为负数")
        }
        self.resourceID = resourceID
        self.leaseID = leaseID
        self.access = access
        self.byteLength = byteLength
        self.expiresInMs = expiresInMs
    }
}

// MARK: - read

/// 读取请求：租约、偏移与长度；每资源最多四块在途（宿主执行）。
public struct ResourceReadRequest: Sendable, Hashable {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 持有者租约标识。
    public let leaseID: LeaseID
    /// 起始偏移（非负）。
    public let offset: Int64
    /// 请求长度（1...256 KiB）。
    public let length: Int64

    /// 公开构造：偏移非负、长度在 1...ProtocolQuotas.maxChunkBytes，
    /// 否则抛 `PluginError`（kind: quotaExceeded/invalidState）。
    public init(resourceID: ResourceID, leaseID: LeaseID, offset: Int64, length: Int64) throws {
        self.resourceID = resourceID
        self.leaseID = leaseID
        guard offset >= 0 else {
            throw PluginError.invalidState("读取偏移不能为负数")
        }
        self.offset = offset
        guard length >= 1 else {
            throw PluginError.invalidState("读取长度必须 ≥ 1 字节")
        }
        guard length <= Int64(ProtocolQuotas.maxChunkBytes) else {
            throw PluginError.quotaExceeded(
                "读取长度 \(length) 超过单块上限 \(ProtocolQuotas.maxChunkBytes) 字节"
            )
        }
        self.length = length
    }
}

/// 读取结果：单块数据、实际长度、SHA-256 与是否结束。
public struct ResourceReadChunk: Sendable, Hashable {
    /// 本块数据（≤ 256 KiB）。
    public let data: Data
    /// 本块 SHA-256（64 位小写十六进制）。
    public let sha256: String
    /// 是否已到数据末尾。
    public let isFinal: Bool

    /// 实际长度（与 data 字节数一致）。
    public var actualLength: Int64 { Int64(data.count) }

    /// 公开构造：数据 ≤ 256 KiB、摘要格式合法，否则抛 `PluginError`。
    public init(data: Data, sha256: String, isFinal: Bool) throws {
        guard data.count <= ProtocolQuotas.maxChunkBytes else {
            throw PluginError.quotaExceeded(
                "读取块 \(data.count) 字节超过单块上限 \(ProtocolQuotas.maxChunkBytes)"
            )
        }
        self.data = data
        self.sha256 = try SDKValueValidation.sha256Hex(sha256)
        self.isFinal = isFinal
    }
}

// MARK: - write

/// 写入请求：租约、偏移、块数据与摘要；每资源最多一块在途且偏移
/// 必须连续；相同偏移与相同摘要的重试只确认已写内容，异内容拒绝。
public struct ResourceWriteRequest: Sendable, Hashable {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 持有者租约标识。
    public let leaseID: LeaseID
    /// 起始偏移（非负；与上一块连续）。
    public let offset: Int64
    /// 块数据（1...256 KiB）。
    public let data: Data
    /// 本块 SHA-256（64 位小写十六进制）。
    public let sha256: String

    /// 公开构造：偏移非负、数据 1...256 KiB、摘要格式合法，
    /// 否则抛 `PluginError`。
    public init(
        resourceID: ResourceID, leaseID: LeaseID, offset: Int64,
        data: Data, sha256: String
    ) throws {
        self.resourceID = resourceID
        self.leaseID = leaseID
        guard offset >= 0 else {
            throw PluginError.invalidState("写入偏移不能为负数")
        }
        self.offset = offset
        guard !data.isEmpty else {
            throw PluginError.invalidState("写入块不能为空")
        }
        guard data.count <= ProtocolQuotas.maxChunkBytes else {
            throw PluginError.quotaExceeded(
                "写入块 \(data.count) 字节超过单块上限 \(ProtocolQuotas.maxChunkBytes)"
            )
        }
        self.data = data
        self.sha256 = try SDKValueValidation.sha256Hex(sha256)
    }
}

/// 写入结果：已提交偏移（该块写入完成后按序确认）。
public struct ResourceWriteConfirmation: Sendable, Hashable, Codable {
    /// 已提交偏移（非负）。
    public let committedOffset: Int64

    /// 公开构造：偏移非负。
    public init(committedOffset: Int64) throws {
        guard committedOffset >= 0 else {
            throw PluginError.invalidState("已提交偏移不能为负数")
        }
        self.committedOffset = committedOffset
    }
}

// MARK: - seal

/// 封存请求：租约、总长度与完整摘要 → 不可变只读资源。
public struct ResourceSealRequest: Sendable, Hashable {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 持有者租约标识。
    public let leaseID: LeaseID
    /// 总长度（非负）。
    public let totalByteLength: Int64
    /// 完整数据 SHA-256（64 位小写十六进制）。
    public let sha256: String

    /// 公开构造：总长度非负、摘要格式合法，否则抛 `PluginError`。
    public init(
        resourceID: ResourceID, leaseID: LeaseID,
        totalByteLength: Int64, sha256: String
    ) throws {
        self.resourceID = resourceID
        self.leaseID = leaseID
        guard totalByteLength >= 0 else {
            throw PluginError.invalidState("封存总长度不能为负数")
        }
        self.totalByteLength = totalByteLength
        self.sha256 = try SDKValueValidation.sha256Hex(sha256)
    }
}

/// 封存结果：不可变只读资源的标识、长度与摘要。
public struct SealedResource: Sendable, Hashable, Codable {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 总长度（非负）。
    public let byteLength: Int64
    /// 完整数据 SHA-256（64 位小写十六进制）。
    public let sha256: String

    /// 公开构造：长度非负、摘要格式合法。
    public init(resourceID: ResourceID, byteLength: Int64, sha256: String) throws {
        self.resourceID = resourceID
        guard byteLength >= 0 else {
            throw PluginError.invalidState("封存长度不能为负数")
        }
        self.byteLength = byteLength
        self.sha256 = try SDKValueValidation.sha256Hex(sha256)
    }
}

// MARK: - retain / release

/// 续持请求：有效租约、用途与申请时长；retain 只延长自身获准
/// 持有范围，不能自行改写 owner。
public struct ResourceRetainRequest: Sendable, Hashable {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 当前有效租约标识。
    public let leaseID: LeaseID
    /// 申请持有的用途（非空，≤ 128 码点）。
    public let purpose: String
    /// 申请时长毫秒（≥ 1）。
    public let requestedDurationMs: Int64

    /// 公开构造：purpose 非空且 ≤ 128 码点、时长 ≥ 1。
    public init(
        resourceID: ResourceID, leaseID: LeaseID,
        purpose: String, requestedDurationMs: Int64
    ) throws {
        self.resourceID = resourceID
        self.leaseID = leaseID
        self.purpose = try SDKValueValidation.purpose(purpose)
        guard requestedDurationMs >= 1 else {
            throw PluginError.invalidState("申请持有时长必须 ≥ 1 毫秒")
        }
        self.requestedDurationMs = requestedDurationMs
    }
}

/// 续持结果：经批准的新租约与剩余毫秒。
public struct ResourceRetainedLease: Sendable, Hashable, Codable {
    /// 新租约标识。
    public let newLeaseID: LeaseID
    /// 新租约剩余毫秒（可缺省）。
    public let expiresInMs: Int64?

    /// 公开构造：expiresInMs 出现时必须非负。
    public init(newLeaseID: LeaseID, expiresInMs: Int64? = nil) throws {
        if let expiresInMs, expiresInMs < 0 {
            throw PluginError.invalidState("新租约 expiresInMs 不能为负数")
        }
        self.newLeaseID = newLeaseID
        self.expiresInMs = expiresInMs
    }
}

/// 释放请求：租约；操作幂等。
public struct ResourceReleaseRequest: Sendable, Hashable {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 待释放租约标识。
    public let leaseID: LeaseID

    /// 公开构造。
    public init(resourceID: ResourceID, leaseID: LeaseID) {
        self.resourceID = resourceID
        self.leaseID = leaseID
    }
}

// MARK: - 接口

/// 资源访问接口：句柄与数据租约的强类型操作。
/// 只使用已授权句柄；跨操作越权、过期句柄与超限额度抛 `PluginError`。
public protocol ResourceAccess: Sendable {
    /// 创建可写资源；需额度与能力批准（宿主执行）。
    func create(
        _ request: ResourceCreateRequest, operation: any OperationContext
    ) async throws -> ResourceLease

    /// 按偏移有界读取；返回带摘要的块与结束标志。
    func read(
        _ request: ResourceReadRequest, operation: any OperationContext
    ) async throws -> ResourceReadChunk

    /// 按偏移顺序写入并逐块确认。
    func write(
        _ request: ResourceWriteRequest, operation: any OperationContext
    ) async throws -> ResourceWriteConfirmation

    /// 校验总长度与摘要，产出不可变只读资源。
    func seal(
        _ request: ResourceSealRequest, operation: any OperationContext
    ) async throws -> SealedResource

    /// 申请延长自身持有范围；经宿主批准返回新租约。
    func retain(
        _ request: ResourceRetainRequest, operation: any OperationContext
    ) async throws -> ResourceRetainedLease

    /// 释放租约；幂等，返回释放是否生效。
    func release(
        _ request: ResourceReleaseRequest, operation: any OperationContext
    ) async throws -> Bool
}
