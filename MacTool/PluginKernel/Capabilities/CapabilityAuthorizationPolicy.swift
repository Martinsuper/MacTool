//
// CapabilityAuthorizationPolicy.swift
// MacTool 插件平台 · PluginKernel 模块 · Capabilities
//
// 能力授权策略（docs/plugin-implementation-tasks.md T25；
// docs/plugin-sdk-protocol.md 第 4、12 节）：
// - SystemPermissionPolicy：可注入的系统/用户授权策略——能力批准、
//   作用域（目的地）限制与撤回回调；测试使用假策略，绝不触发真实
//   系统授权弹窗；
// - CapabilityPrivilege：纯集合交集 helper——有效允许集 = 调用者
//   清单允许集 ∩（若经服务委托）服务声明所需能力集 ∩ 宿主授予集；
//   调用服务绝不放大授权（Zero Privilege Escalation）；
// - 宿主权威身份由 CapabilityCallerIdentity 承载（见
//   CapabilityAuthorizationRouter.swift），绝不信任插件请求参数中
//   自报的调用者标识。
//

import Foundation
import PluginSDK

// MARK: - 系统授权策略

/// 系统/用户授权策略：宿主注入，内核只读裁决。
/// 生产实现对接系统授权与用户授予；测试注入假策略（内存集合 +
/// 手动撤回，零真实弹窗）。
public protocol SystemPermissionPolicy: Sendable {
    /// 该调用方是否被授予该能力（用户/系统侧批准）。
    func isApproved(_ capability: CapabilityID, for caller: PluginID) async -> Bool

    /// 该调用方使用该能力的允许目的地集合；返回 nil 表示无目的地
    /// 限制（大多数能力）；返回空集合表示全部目的地拒绝。
    func approvedDestinations(
        for capability: CapabilityID, caller: PluginID
    ) async -> Set<String>?

    /// 注册撤回回调：系统权限被撤回时宿主调用全部 handler。
    /// 路由通过本入口订阅并级联取消在途代理子操作。
    func registerRevocationHandler(
        _ handler: @Sendable @escaping (CapabilityID) -> Void
    ) async
}

extension SystemPermissionPolicy {
    /// 默认无目的地限制。
    public func approvedDestinations(
        for capability: CapabilityID, caller: PluginID
    ) async -> Set<String>? { nil }

    /// 默认空实现（无撤回源的策略直接忽略订阅）。
    public func registerRevocationHandler(
        _ handler: @Sendable @escaping (CapabilityID) -> Void
    ) async {}
}

// MARK: - 交集授权

/// 交集授权 helper：纯函数，可单元测试，无副作用。
public enum CapabilityPrivilege {
    /// 计算有效允许集 = 调用者清单允许集 ∩ 服务声明集（委托时）
    /// ∩ 宿主授予集；无委托时退化为调用者 ∩ 宿主。
    /// - Parameters:
    ///   - callerDeclared: 调用方清单 capabilities 声明的 ID 集合。
    ///   - providerDeclared: 经服务委托时服务提供方声明的 ID 集合；
    ///     直接调用时传 nil。
    ///   - systemGranted: 宿主系统/用户授予的 ID 集合（策略快照）。
    public static func effectiveAllowed(
        callerDeclared: Set<CapabilityID>,
        providerDeclared: Set<CapabilityID>?,
        systemGranted: Set<CapabilityID>
    ) -> Set<CapabilityID> {
        var allowed = callerDeclared.intersection(systemGranted)
        if let providerDeclared {
            allowed = allowed.intersection(providerDeclared)
        }
        return allowed
    }

    /// 判定单项能力是否在有效允许集内。
    public static func isAllowed(
        _ capability: CapabilityID,
        callerDeclared: Set<CapabilityID>,
        providerDeclared: Set<CapabilityID>?,
        systemGranted: Set<CapabilityID>
    ) -> Bool {
        effectiveAllowed(
            callerDeclared: callerDeclared,
            providerDeclared: providerDeclared,
            systemGranted: systemGranted
        ).contains(capability)
    }
}

// MARK: - 结构化拒绝

/// 授权拒绝 helper：统一 permissionDenied 结构化错误形状。
enum CapabilityAuthorizationFailure {
    /// 清单未声明（调用方或服务提供方缺失声明）。
    static func notDeclared(
        _ capability: CapabilityID,
        owner: PluginID,
        role: String,
        operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.permissionDenied(
            "能力 \(capability.rawValue) 未由\(role)\(owner.rawValue) 在清单中声明，拒绝越权调用",
            operationID: operationID,
            details: .object([
                "capability": .string(capability.rawValue),
                "ownerPluginID": .string(owner.rawValue)
            ])
        )
    }

    /// 系统/用户未批准。
    static func notApproved(
        _ capability: CapabilityID,
        caller: PluginID,
        operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.permissionDenied(
            "能力 \(capability.rawValue) 未获系统/用户批准（调用方 \(caller.rawValue)）",
            operationID: operationID,
            details: .object([
                "capability": .string(capability.rawValue),
                "callerPluginID": .string(caller.rawValue)
            ])
        )
    }

    /// 作用域（目的地）限制拒绝。
    static func destinationDenied(
        _ capability: CapabilityID,
        caller: PluginID,
        destination: String,
        operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.permissionDenied(
            "能力 \(capability.rawValue) 的目的地 \(destination) 超出授权作用域，拒绝调用",
            operationID: operationID,
            details: .object([
                "capability": .string(capability.rawValue),
                "callerPluginID": .string(caller.rawValue),
                "destination": .string(destination)
            ])
        )
    }

    /// 伪造身份拒绝（线上负载身份与宿主绑定身份不一致）。
    static func forgedIdentity(
        operationID: OperationID? = nil
    ) -> PluginError {
        PluginError.permissionDenied(
            "能力请求身份与宿主绑定调用者身份不一致，拒绝伪造身份调用",
            operationID: operationID
        )
    }
}
