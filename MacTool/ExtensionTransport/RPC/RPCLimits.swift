//
// RPCLimits.swift
// MacTool 插件平台 · ExtensionTransport 模块 · RPC
//
// 双向 RPC 通道的并发与队列额度（docs/plugin-sdk-protocol.md 第 6、13 节）：
// - 每方向在途请求默认 32，其中至少 4 个槽位保留给控制请求：业务在途
//   上限为 maxRequestsInFlight - reservedControlSlots，控制请求最多可以
//   把剩余预留槽位全部占用，业务占满普通槽位时控制请求仍可立即受理；
// - 入站请求分发：业务处理器并发与控制处理器并发各自有界，超限立即
//   结构化拒绝（不排队、不无界堆积）；通知处理器有界，超出按可丢弃
//   语义丢弃并记入诊断；
// - 出站帧写入：控制帧队列与业务帧队列各自有界，泵任务控制优先排水，
//   队列满时以结构化配额错误拒绝提交方。
//

import Foundation
import PluginSDK

/// 双向 RPC 通道额度（全部必须为正数；maxRequestsInFlight 必须大于
/// reservedControlSlots，否则业务将没有可用槽位）。
public struct RPCLimits: Sendable, Hashable {
    /// 每方向在途请求总数上限（默认 32）。
    public var maxRequestsInFlight: Int
    /// 在途请求中保留给控制请求的槽位数（默认 4）。
    public var reservedControlSlots: Int
    /// 入站业务处理器并发上限（默认 8）。
    public var maxConcurrentBusinessHandlers: Int
    /// 入站控制处理器并发上限（默认 4）。
    public var maxConcurrentControlHandlers: Int
    /// 入站通知处理器并发上限（默认 4）。
    public var maxConcurrentNotificationHandlers: Int
    /// 出站业务帧队列上限（默认 64）。
    public var maxQueuedOutboundBusinessFrames: Int
    /// 出站控制帧队列上限（默认 16）。
    public var maxQueuedOutboundControlFrames: Int

    /// 公开构造（带默认值）；额度非法时抛 `RPCLimitsError`。
    public init(
        maxRequestsInFlight: Int = ProtocolQuotas.maxRequestsInFlightPerDirection,
        reservedControlSlots: Int = ProtocolQuotas.reservedControlSlots,
        maxConcurrentBusinessHandlers: Int = 8,
        maxConcurrentControlHandlers: Int = ProtocolQuotas.reservedControlSlots,
        maxConcurrentNotificationHandlers: Int = 4,
        maxQueuedOutboundBusinessFrames: Int = 64,
        maxQueuedOutboundControlFrames: Int = 16
    ) throws {
        try Self.validate(
            maxRequestsInFlight: maxRequestsInFlight,
            reservedControlSlots: reservedControlSlots,
            maxConcurrentBusinessHandlers: maxConcurrentBusinessHandlers,
            maxConcurrentControlHandlers: maxConcurrentControlHandlers,
            maxConcurrentNotificationHandlers: maxConcurrentNotificationHandlers,
            maxQueuedOutboundBusinessFrames: maxQueuedOutboundBusinessFrames,
            maxQueuedOutboundControlFrames: maxQueuedOutboundControlFrames
        )
        self.init(
            unchecked:
                maxRequestsInFlight, reservedControlSlots,
                maxConcurrentBusinessHandlers, maxConcurrentControlHandlers,
                maxConcurrentNotificationHandlers,
                maxQueuedOutboundBusinessFrames, maxQueuedOutboundControlFrames
        )
    }

    /// 1.0 默认额度（与 ProtocolQuotas 一致；冻结值为合法配置，直接构造）。
    public static let standard = RPCLimits(
        unchecked:
            ProtocolQuotas.maxRequestsInFlightPerDirection,
            ProtocolQuotas.reservedControlSlots,
            8, ProtocolQuotas.reservedControlSlots,
            4, 64, 16
    )

    private init(
        unchecked maxRequestsInFlight: Int, _ reservedControlSlots: Int,
        _ maxConcurrentBusinessHandlers: Int, _ maxConcurrentControlHandlers: Int,
        _ maxConcurrentNotificationHandlers: Int,
        _ maxQueuedOutboundBusinessFrames: Int, _ maxQueuedOutboundControlFrames: Int
    ) {
        self.maxRequestsInFlight = maxRequestsInFlight
        self.reservedControlSlots = reservedControlSlots
        self.maxConcurrentBusinessHandlers = maxConcurrentBusinessHandlers
        self.maxConcurrentControlHandlers = maxConcurrentControlHandlers
        self.maxConcurrentNotificationHandlers = maxConcurrentNotificationHandlers
        self.maxQueuedOutboundBusinessFrames = maxQueuedOutboundBusinessFrames
        self.maxQueuedOutboundControlFrames = maxQueuedOutboundControlFrames
    }

    private static func validate(
        maxRequestsInFlight: Int,
        reservedControlSlots: Int,
        maxConcurrentBusinessHandlers: Int,
        maxConcurrentControlHandlers: Int,
        maxConcurrentNotificationHandlers: Int,
        maxQueuedOutboundBusinessFrames: Int,
        maxQueuedOutboundControlFrames: Int
    ) throws {
        func requirePositive(_ value: Int, _ field: String) throws {
            guard value >= 1 else {
                throw RPCLimitsError.nonPositive(field: field)
            }
        }
        try requirePositive(maxRequestsInFlight, "maxRequestsInFlight")
        try requirePositive(reservedControlSlots, "reservedControlSlots")
        try requirePositive(maxConcurrentBusinessHandlers, "maxConcurrentBusinessHandlers")
        try requirePositive(maxConcurrentControlHandlers, "maxConcurrentControlHandlers")
        try requirePositive(maxConcurrentNotificationHandlers, "maxConcurrentNotificationHandlers")
        try requirePositive(maxQueuedOutboundBusinessFrames, "maxQueuedOutboundBusinessFrames")
        try requirePositive(maxQueuedOutboundControlFrames, "maxQueuedOutboundControlFrames")
        guard maxRequestsInFlight > reservedControlSlots else {
            throw RPCLimitsError.controlSlotsLeaveNoBusinessSlots(
                maxRequestsInFlight: maxRequestsInFlight,
                reservedControlSlots: reservedControlSlots
            )
        }
    }

    /// 出站业务在途请求数上限（控制预留槽位之外的部分）。
    public var outboundBusinessRequestLimit: Int {
        maxRequestsInFlight - reservedControlSlots
    }
}

/// 额度校验错误。
public enum RPCLimitsError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 额度必须为正数。
    case nonPositive(field: String)
    /// maxRequestsInFlight 必须大于 reservedControlSlots。
    case controlSlotsLeaveNoBusinessSlots(maxRequestsInFlight: Int, reservedControlSlots: Int)

    public var description: String {
        switch self {
        case .nonPositive(let field): return "额度 \(field) 必须为正数"
        case .controlSlotsLeaveNoBusinessSlots(let total, let reserved):
            return "maxRequestsInFlight(\(total)) 必须大于 reservedControlSlots(\(reserved))"
        }
    }
}
