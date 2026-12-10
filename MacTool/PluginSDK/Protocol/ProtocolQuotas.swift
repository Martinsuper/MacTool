//
// ProtocolQuotas.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 协议额度常量与协商额度（docs/plugin-sdk-protocol.md 第 6、10、11、13 节）：
// - 固化帧、块、流、并发与进度速率的全部 1.0 额度；
// - 固化握手与各阶段的默认毫秒期限；
// - NegotiationLimits 为 plugin.initialize 协商额度的线上结构，
//   negotiated(with:) 按字段取双方支持的较小值，后续请求不得扩大。
//

import CoreTypes
import Foundation

/// 1.0 协议额度常量（第 6、10、11、13 节冻结值）。
public enum ProtocolQuotas {
    /// 帧头最大 8 KiB（ASCII）。
    public static let maxHeaderBytes = 8 * 1024
    /// 帧正文最大 1 MiB（1 048 576 字节）。
    public static let maxFrameBytes = 1_048_576
    /// 资源分块最大 256 KiB（262 144 字节）。
    public static let maxChunkBytes = 262_144
    /// 流式正文单块最大 32 KiB UTF-8（32 768 字节）。
    public static let maxStreamChunkBytes = 32_768
    /// 资源读取每资源最多 4 块在途。
    public static let maxResourceReadsInFlight = 4
    /// 资源写入每资源最多 1 块在途。
    public static let maxResourceWritesInFlight = 1
    /// 每方向最多 32 个在途请求。
    public static let maxRequestsInFlightPerDirection = 32
    /// 在途请求中至少 4 个槽位保留给控制请求。
    public static let reservedControlSlots = 4
    /// task.progress 每操作最多 20 次每秒。
    public static let maxProgressPerSecond = 20
    /// 进度 message 最长 256 个 Unicode 码点。
    public static let progressMessageMaxCodePoints = 256
    /// 同一流最多一个未确认正文块（去重仅允许最近确认片段）。
    public static let maxUnackedStreamChunksPerStream = 1
}

/// 1.0 默认期限（毫秒，第 13 节）。
public enum ProtocolDeadlines {
    /// 初始化 5 秒，失败关闭连接。
    public static let initializeMs: Int64 = 5_000
    /// 激活 10 秒；失败清理，清理失败关闭进程。
    public static let activateMs: Int64 = 10_000
    /// 停用 5 秒；超时撤销令牌并终止外部进程。
    public static let deactivateMs: Int64 = 5_000
    /// 健康探测 2 秒。
    public static let healthMs: Int64 = 2_000
    /// 命令默认 30 秒。
    public static let commandMs: Int64 = 30_000
    /// 服务默认 60 秒。
    public static let serviceMs: Int64 = 60_000
    /// 宿主总预算上限 1 小时。
    public static let maxTotalBudgetMs: Int64 = 3_600_000
}

/// 协商额度错误。
public enum NegotiationLimitsError: Error, Equatable, Sendable {
    /// 额度必须为正数。
    case nonPositive(field: String)
}

/// plugin.initialize 协商额度（第 7 节）：双方支持的较小值生效，
/// 后续请求不得扩大。
public struct NegotiationLimits: ProtocolDTO {
    /// 帧正文最大字节数。
    public let maxFrameBytes: Int64
    /// 资源分块最大字节数。
    public let maxChunkBytes: Int64
    /// 资源读取在途块数上限。
    public let maxResourceReadsInFlight: Int64
    /// 每方向在途请求数上限。
    public let maxRequestsInFlight: Int64

    /// 1.0 默认额度（与 ProtocolQuotas 一致）。
    public static let defaults = NegotiationLimits(
        unchecked:
            Int64(ProtocolQuotas.maxFrameBytes),
        Int64(ProtocolQuotas.maxChunkBytes),
        Int64(ProtocolQuotas.maxResourceReadsInFlight),
        Int64(ProtocolQuotas.maxRequestsInFlightPerDirection)
    )

    /// 公开构造：各额度必须为正数。
    public init(
        maxFrameBytes: Int64, maxChunkBytes: Int64,
        maxResourceReadsInFlight: Int64, maxRequestsInFlight: Int64
    ) throws {
        try Self.validate(
            maxFrameBytes: maxFrameBytes, maxChunkBytes: maxChunkBytes,
            maxResourceReadsInFlight: maxResourceReadsInFlight,
            maxRequestsInFlight: maxRequestsInFlight
        )
        self.init(unchecked: maxFrameBytes, maxChunkBytes, maxResourceReadsInFlight, maxRequestsInFlight)
    }

    private init(unchecked maxFrameBytes: Int64, _ maxChunkBytes: Int64, _ reads: Int64, _ requests: Int64) {
        self.maxFrameBytes = maxFrameBytes
        self.maxChunkBytes = maxChunkBytes
        self.maxResourceReadsInFlight = reads
        self.maxRequestsInFlight = requests
    }

    private static func validate(
        maxFrameBytes: Int64, maxChunkBytes: Int64,
        maxResourceReadsInFlight: Int64, maxRequestsInFlight: Int64
    ) throws {
        if maxFrameBytes < 1 { throw NegotiationLimitsError.nonPositive(field: "maxFrameBytes") }
        if maxChunkBytes < 1 { throw NegotiationLimitsError.nonPositive(field: "maxChunkBytes") }
        if maxResourceReadsInFlight < 1 {
            throw NegotiationLimitsError.nonPositive(field: "maxResourceReadsInFlight")
        }
        if maxRequestsInFlight < 1 {
            throw NegotiationLimitsError.nonPositive(field: "maxRequestsInFlight")
        }
    }

    /// 协商：逐字段取双方支持的较小值（第 7 节）。
    public func negotiated(with other: NegotiationLimits) -> NegotiationLimits {
        NegotiationLimits(
            unchecked: Swift.min(maxFrameBytes, other.maxFrameBytes),
            Swift.min(maxChunkBytes, other.maxChunkBytes),
            Swift.min(maxResourceReadsInFlight, other.maxResourceReadsInFlight),
            Swift.min(maxRequestsInFlight, other.maxRequestsInFlight)
        )
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let maxFrameBytes = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "maxFrameBytes", path: path),
            path: path.appending(key: "maxFrameBytes"), minimum: 1
        )
        let maxChunkBytes = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "maxChunkBytes", path: path),
            path: path.appending(key: "maxChunkBytes"), minimum: 1
        )
        let reads = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "maxResourceReadsInFlight", path: path),
            path: path.appending(key: "maxResourceReadsInFlight"), minimum: 1
        )
        let requests = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "maxRequestsInFlight", path: path),
            path: path.appending(key: "maxRequestsInFlight"), minimum: 1
        )
        self.init(unchecked: maxFrameBytes, maxChunkBytes, reads, requests)
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "maxFrameBytes": .number(.int(maxFrameBytes)),
            "maxChunkBytes": .number(.int(maxChunkBytes)),
            "maxResourceReadsInFlight": .number(.int(maxResourceReadsInFlight)),
            "maxRequestsInFlight": .number(.int(maxRequestsInFlight))
        ])
    }
}
