//
// ServiceRegistry.swift
// MacTool 插件平台 · PluginKernel 模块 · Services
//
// 服务注册表（T14，docs/plugin-implementation-tasks.md T14；
// docs/plugin-architecture.md 第 4 节）：
// - 依赖解析入口：转发 DependencyResolver 的拓扑启动序与逆序停止序
//   （被依赖者先启动；消费者先于必需提供者停止）；
// - 每调用方 ServiceClients 装配：为调用方（插件 + 清单 + 作用域 +
//   可选父操作）构造绑定的 NativeServiceClients，供激活环境注入；
// - 服务租约管理：查询与按调用方统一回收（宿主按停止顺序编排）；
// - 本体不持有业务逻辑：解析、授权、账户与执行裁决全部依赖目录
//   描述与注入配置，禁止静默切换 Provider 或放宽授权。
//

import Foundation
import PluginSDK

/// 服务注册表：依赖解析、按调用方装配服务出口与租约生命周期管理。
/// 线程安全（全部状态封装在注入的配置组件内）。
public final class ServiceRegistry: @unchecked Sendable {
    /// 注册表配置（宿主注入的解析与执行依赖）。
    public let configuration: ServiceRegistryConfiguration
    /// 依赖解析器（基于同一目录）。
    private let resolver: DependencyResolver

    /// 公开构造：绑定注入配置。
    public init(configuration: ServiceRegistryConfiguration) {
        self.configuration = configuration
        self.resolver = DependencyResolver(catalog: configuration.catalog)
    }

    // MARK: 依赖解析

    /// 解析启用插件集合的依赖 DAG（拓扑启动序、逆序停止序、环检测
    /// 与必需依赖可用性裁决）。
    public func plan(enabledPluginIDs: [PluginID]) throws -> DependencyResolutionPlan {
        try resolver.plan(enabledPluginIDs: enabledPluginIDs)
    }

    /// 拓扑启动顺序：被依赖者（Provider）先启动。
    public func startupOrder(enabledPluginIDs: [PluginID]) throws -> [PluginID] {
        try resolver.plan(enabledPluginIDs: enabledPluginIDs).startupOrder
    }

    /// 逆序停止顺序：消费者先于必需提供者停止。
    public func shutdownOrder(enabledPluginIDs: [PluginID]) throws -> [PluginID] {
        try resolver.shutdownOrder(enabledPluginIDs: enabledPluginIDs)
    }

    // MARK: 按调用方装配

    /// 为调用方构造绑定的服务出口（注入激活环境的 `services`）。
    /// 解析时完成授权核验、Provider 选择、按需激活与租约登记。
    public func clients(for caller: ServiceCallerContext) -> any ServiceClients {
        NativeServiceClients(configuration: configuration, caller: caller)
    }

    // MARK: 租约管理

    /// 当前活跃租约数量。
    public var leaseCount: Int {
        configuration.leases.activeLeaseCount
    }

    /// 指定调用方的全部活跃租约。
    public func leases(forConsumer pluginID: PluginID) -> [ServiceLeaseRecord] {
        configuration.leases.leases(forConsumer: pluginID)
    }

    /// 核销指定调用方的全部租约（宿主按停止顺序回收；作用域绑定的
    /// 租约已随作用域关闭核销，此处对无作用域租约兜底）。
    @discardableResult
    public func releaseLeases(forConsumer pluginID: PluginID) -> [ServiceLeaseRecord] {
        configuration.leases.releaseAll(forConsumer: pluginID)
    }
}
