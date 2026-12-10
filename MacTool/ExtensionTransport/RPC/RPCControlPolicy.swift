//
// RPCControlPolicy.swift
// MacTool 插件平台 · ExtensionTransport 模块 · RPC
//
// 控制通道分类策略（docs/plugin-sdk-protocol.md 第 6、8、13 节）：
// - 传输内置控制方法：`rpc.cancel` 与 `health.ping`（"rpc." 为 JSON-RPC
//   传输保留区，仅由通道自身应答，不进入业务处理器注册表）；
//   rpc.cancel 允许业务在等待能力回调等慢操作期间立即取消在途入站调用，
//   health.ping 仅验证消息循环与状态（不发起网络业务）；
// - 显式控制方法集合：协议目录中 category == .control 的方法
//   （plugin.initialize/activate/deactivate/health、task.cancel、
//   task.progress）及调用方追加的协商扩展控制方法；
// - 其余方法（command.* / service.* / capability.* / stream.* /
//   resource.* / settings.* 与未知方法）一律按普通业务分类，默认拒绝
//   （default-deny），宁可错杀为业务也不把未知方法提升为控制。
//

import Foundation
import PluginSDK

/// 方法分类结果：传输内置控制 / 显式控制 / 普通业务。
public enum RPCMethodClass: Sendable, Hashable, CustomStringConvertible {
    /// 传输内置控制方法（rpc.* 保留区，由通道自身应答）。
    case transportControl
    /// 显式控制方法（控制槽位调度，由注册的处理器应答）。
    case control
    /// 普通业务方法（业务并发槽位与有界队列调度）。
    case business

    public var description: String {
        switch self {
        case .transportControl: return "transportControl"
        case .control: return "control"
        case .business: return "business"
        }
    }
}

/// 控制通道分类策略：精确方法名集合 + 默认拒绝。
public struct RPCControlPolicy: Sendable, Hashable {
    /// 通道自身应答的传输内置控制方法（必须是已知内置集合的子集）。
    public let transportControlMethods: Set<String>
    /// 显式控制方法集合（精确匹配，含协议目录控制方法与协商扩展）。
    public let controlMethods: Set<String>

    /// 通道唯一会应答的传输内置控制方法集合。
    public static let transportBuiltIns: Set<String> = ["rpc.cancel", "health.ping"]

    /// 协议目录中的控制方法名（category == .control）。
    public static let protocolControlMethods: Set<String> = Set(
        ProtocolMethod.allCases
            .filter { $0.category == .control }
            .map(\.rawValue)
    )

    /// 公开构造：传输内置方法收敛到已知内置集合；显式控制集合剔除内置
    /// 方法（内置方法不进入业务处理器注册表）。
    public init(
        transportControlMethods: Set<String> = Self.transportBuiltIns,
        controlMethods: Set<String> = Self.protocolControlMethods
    ) {
        self.transportControlMethods = transportControlMethods.intersection(Self.transportBuiltIns)
        self.controlMethods = controlMethods.subtracting(Self.transportBuiltIns)
    }

    /// 1.0 标准策略。
    public static let standard = RPCControlPolicy()

    /// 方法分类：内置集合 → 传输控制；显式集合 → 控制；其余默认业务。
    public func classification(forMethod method: String) -> RPCMethodClass {
        if transportControlMethods.contains(method) { return .transportControl }
        if controlMethods.contains(method) { return .control }
        return .business
    }

    /// 是否走控制车道（传输内置或显式控制）。
    public func isControl(_ method: String) -> Bool {
        classification(forMethod: method) != .business
    }

    /// 是否为通道自身会应答的已知传输内置方法。
    public func isKnownTransportBuiltIn(_ method: String) -> Bool {
        Self.transportBuiltIns.contains(method) && transportControlMethods.contains(method)
    }
}
