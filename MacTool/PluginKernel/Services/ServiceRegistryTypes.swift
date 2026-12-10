//
// ServiceRegistryTypes.swift
// MacTool 插件平台 · PluginKernel 模块 · Services
//
// 服务注册表装配类型（T14，docs/plugin-sdk-protocol.md 第 4、5、8 节）：
// - ServiceCallerContext：调用方绑定（插件、清单、作用域与可选父操作）；
//   清单用于核验"调用方确实声明了对该契约的授权依赖"；
// - ServiceAccountPolicy：账户归属策略——configurationID 必须位于该
//   Provider 的授权配置范围内（防止越权调用非所属账户的服务）；
// - ServiceRegistryConfiguration：宿主注入的解析与执行依赖（目录、
//   协调器、Provider 可用性裁决与按需激活入口、子操作上下文工厂）；
//   全部以闭包/协议注入，内核不认识具体生命周期管理器或账户系统；
// - ServiceProviderRuntime：Provider 按需激活后的运行事实（代次与
//   已提交绑定），服务调用据此路由到类型擦除绑定。
//

import Foundation
import PluginSDK

// MARK: - 调用方上下文

/// 服务调用方绑定上下文：谁在调用、依据哪份清单声明、登记到哪个
/// 作用域、是否从某个父操作发起。
public struct ServiceCallerContext: Sendable {
    /// 调用方插件。
    public let pluginID: PluginID
    /// 调用方清单（授权依赖声明核验依据；应与目录登记一致）。
    public let manifest: PluginManifest
    /// 调用方受管作用域（租约令牌登记；nil 表示由宿主显式回收）。
    public let scope: ManagedPluginScope?
    /// 可选父操作：服务调用将创建其子操作（继承并裁剪父预算、
    /// 传递取消语义）；nil 时创建根操作。
    public let parentOperationID: OperationID?

    /// 公开构造。
    public init(
        pluginID: PluginID,
        manifest: PluginManifest,
        scope: ManagedPluginScope? = nil,
        parentOperationID: OperationID? = nil
    ) {
        self.pluginID = pluginID
        self.manifest = manifest
        self.scope = scope
        self.parentOperationID = parentOperationID
    }
}

// MARK: - 账户策略

/// 账户归属策略：裁决调用方与账户配置能否使用选定 Provider。
/// 生产实现由宿主注入（对接账户系统）；内核不做任何静默放宽。
public protocol ServiceAccountPolicy: Sendable {
    /// 该 Provider 的授权账户配置 ID 集合；selection.configurationID
    /// 必须位于其中，否则拒绝（越权账户调用）。
    func authorizedConfigurationIDs(for providerID: ProviderID) async -> Set<String>

    /// 裁决某账户配置是否被授权使用该 Provider；
    /// 默认按 authorizedConfigurationIDs 集合包含关系裁决。
    func isConfigurationAuthorized(
        providerID: ProviderID, configurationID: String
    ) async -> Bool

    /// 调用方是否被允许使用该 Provider（可按调用方收紧）。
    func isCallerAuthorized(callerPluginID: PluginID, providerID: ProviderID) async -> Bool
}

extension ServiceAccountPolicy {
    /// 默认按授权配置集合包含关系裁决。
    public func isConfigurationAuthorized(
        providerID: ProviderID, configurationID: String
    ) async -> Bool {
        await authorizedConfigurationIDs(for: providerID).contains(configurationID)
    }

    /// 默认不按调用方收紧（由账户配置校验承担越权裁决）。
    public func isCallerAuthorized(
        callerPluginID: PluginID, providerID: ProviderID
    ) async -> Bool { true }
}

/// 允许清单策略：按 Provider → configurationID 白名单裁决；
/// 空白名单即全部拒绝。`.allowAll()` 仅供测试与演示（生产必须
/// 注入受限策略）。
public struct AllowListServiceAccountPolicy: ServiceAccountPolicy {
    private let allowLists: [ProviderID: Set<String>]
    private let allowEverything: Bool

    /// 按白名单构造；未列入的 configurationID 一律拒绝。
    public init(allowLists: [ProviderID: Set<String>]) {
        self.allowLists = allowLists
        self.allowEverything = false
    }

    /// 全放行策略（仅测试/演示使用；生产必须使用受限策略）。
    public static func allowAll() -> AllowListServiceAccountPolicy {
        AllowListServiceAccountPolicy(unchecked: [:], allowEverything: true)
    }

    private init(unchecked allowLists: [ProviderID: Set<String>], allowEverything: Bool) {
        self.allowLists = allowLists
        self.allowEverything = allowEverything
    }

    public func authorizedConfigurationIDs(for providerID: ProviderID) async -> Set<String> {
        if allowEverything { return [] }
        return allowLists[providerID] ?? []
    }

    public func isConfigurationAuthorized(
        providerID: ProviderID, configurationID: String
    ) async -> Bool {
        if allowEverything { return true }
        return (allowLists[providerID] ?? []).contains(configurationID)
    }

    public func isConfigurationIDAccepted(
        _ configurationID: String, for providerID: ProviderID
    ) -> Bool {
        if allowEverything { return true }
        return (allowLists[providerID] ?? []).contains(configurationID)
    }
}

// MARK: - Provider 运行事实

/// Provider 按需激活后的运行事实：服务调用据此定位执行绑定与代次。
/// 由内核从激活结果构造；调用方不得伪造。
public struct ServiceProviderRuntime: Sendable {
    /// Provider 归属插件。
    public let pluginID: PluginID
    /// 本次激活的运行代次（操作归属与旧代次失效裁决依据）。
    public let generation: InstanceGeneration
    /// 已提交的服务绑定快照（含类型擦除调用器）。
    public let bindings: CommittedPluginBindings
    /// 选定 Provider 声明的精确契约版本。
    public let contractVersion: SemanticVersion

    /// 查找契约+方法+版本匹配的服务绑定。
    func binding(
        contractID: ServiceContractID, contractVersion: SemanticVersion, methodID: MethodID
    ) -> RegisteredServiceBinding? {
        bindings.services.first {
            $0.contractID == contractID
                && $0.key.contractVersion == contractVersion
                && $0.methodID == methodID
        }
    }
}

// MARK: - 注册表配置

/// 服务注册表配置：宿主注入的解析与执行依赖。
/// 全部成员可跨并发域传递；闭包不得重入注册表公开方法。
public struct ServiceRegistryConfiguration: Sendable {
    /// 宿主会话标识（进入子操作运行身份）。
    public let sessionID: SessionID
    /// 描述目录（Provider 与依赖声明的解析来源）。
    public let catalog: PluginCatalog
    /// 服务租约注册表。
    public let leases: ServiceLeaseRegistry
    /// 操作与终态协调器（服务调用创建受管子操作）。
    public let operations: OperationCoordinator
    /// 操作 ID 工厂：宿主生成全局唯一操作 ID（不接受插件伪造）。
    public let operationIDFactory: @Sendable () throws -> OperationID
    /// Provider 可用性裁决（禁用/卸载/隔离/未启用 → false）。
    /// 可用性 false 一律抛 dependencyUnavailable，绝不静默改用其他
    /// Provider（禁止自动切云端）。
    public let isProviderAvailable: @Sendable (ProviderID) async -> Bool
    /// Provider 归属插件按需激活入口（宿主接入生命周期管理器；
    /// activateIfNeeded 幂等语义）。
    public let activateProviderPlugin:
        @Sendable (PluginID) async throws -> PluginActivationResult
    /// 子操作上下文工厂：为服务调用构造受管操作上下文
    /// （identity/runtime/剩余预算毫秒）。
    public let makeOperationContext: @Sendable (
        _ identity: OperationIdentity,
        _ runtime: RuntimeIdentity,
        _ remainingBudgetMs: Int64
    ) throws -> any OperationContext
    /// 账户归属策略。
    public let accountPolicy: any ServiceAccountPolicy

    /// 公开构造。
    public init(
        sessionID: SessionID,
        catalog: PluginCatalog,
        leases: ServiceLeaseRegistry,
        operations: OperationCoordinator,
        operationIDFactory: @escaping @Sendable () throws -> OperationID,
        isProviderAvailable: @escaping @Sendable (ProviderID) async -> Bool,
        activateProviderPlugin: @escaping @Sendable (PluginID) async throws ->
            PluginActivationResult,
        makeOperationContext: @escaping @Sendable (
            OperationIdentity, RuntimeIdentity, Int64
        ) throws -> any OperationContext,
        accountPolicy: any ServiceAccountPolicy
    ) {
        self.sessionID = sessionID
        self.catalog = catalog
        self.leases = leases
        self.operations = operations
        self.operationIDFactory = operationIDFactory
        self.isProviderAvailable = isProviderAvailable
        self.activateProviderPlugin = activateProviderPlugin
        self.makeOperationContext = makeOperationContext
        self.accountPolicy = accountPolicy
    }
}
