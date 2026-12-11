//
// PluginActivationContext.swift
// MacTool 插件平台 · PluginKernel 模块 · Lifecycle
//
// 激活环境、运行实例与内核上下文（T10，docs/plugin-sdk-protocol.md
// 第 3、4 节）：
// - PluginActivationEnvironment：宿主注入的激活依赖（配置访问、服务
//   解析与原生监听入口提供者），全部以公开协议表达，不暴露宿主对象；
// - NativePluginInstance：一次激活创建的本代次运行实例（模块 + 本体）；
//   目录（PluginCatalog）只存描述，实例由状态机在激活时经注入工厂创建；
// - KernelPluginContext：内核侧 PluginContext 实现——身份来自清单与
//   本次代次，依赖来自注入环境，作用域为本代次受管作用域。
//

import Foundation
import PluginSDK

// MARK: - 激活环境

/// 激活依赖环境：宿主注入的配置访问、服务解析与原生监听入口提供者。
public struct PluginActivationEnvironment: Sendable {
    /// 配置快照与条件写入（按路由命名空间隔离由宿主保证）。
    public let settings: any SettingsAccess
    /// 类型化服务依赖解析。
    public let services: any ServiceClients
    /// 原生监听入口提供者；返回 nil 表示该插件不注入原生实时监听
    /// （外部插件必须为 nil，docs/plugin-sdk-protocol.md 第 4 节）。
    public let nativeLifecycleProvider:
        (@MainActor @Sendable (PluginManifest) -> (any NativeLifecycleAccess)?)?

    public let servicesProvider: (@MainActor @Sendable (PluginManifest, ManagedPluginScope) -> any ServiceClients)?

    /// 公开构造。
    public init(
        settings: any SettingsAccess,
        services: any ServiceClients,
        servicesProvider: (@MainActor @Sendable (PluginManifest, ManagedPluginScope) -> any ServiceClients)? = nil,
        nativeLifecycleProvider: (@MainActor @Sendable (PluginManifest) -> (
            any NativeLifecycleAccess
        )?)? = nil
    ) {
        self.settings = settings
        self.services = services
        self.servicesProvider = servicesProvider
        self.nativeLifecycleProvider = nativeLifecycleProvider
    }
}

// MARK: - 运行实例

/// 一次激活创建的本代次运行实例：模块（绑定贡献）与插件本体（生命周期）。
/// 每次激活尝试至多创建一个实例；并发激活合并后也只调用一次工厂。
public struct NativePluginInstance {
    /// 贡献绑定模块：`register(in:)` 在 MainActor 上同步执行。
    public let module: any PluginModule
    /// 插件本体：`activate(context:)` / `deactivate(reason:)` 在
    /// MainActor 上执行；activate 可异步，挂起点必须响应取消。
    public let plugin: any NativePlugin

    /// 公开构造。
    public init(module: any PluginModule, plugin: any NativePlugin) {
        self.module = module
        self.plugin = plugin
    }
}

// MARK: - 内核上下文

/// 内核侧 `PluginContext` 实现（模块内可见）：每次激活专属；激活事务
/// 把本代次的受管作用域与注入依赖组装后交给
/// `NativePlugin.activate(context:)`。
struct KernelPluginContext: PluginContext {
    /// 插件身份（清单 ID 与版本）。
    let identity: PluginIdentity
    /// 运行身份（宿主会话 + 本次激活代次）。
    let runtime: RuntimeIdentity
    /// 配置访问（注入环境）。
    let settings: any SettingsAccess
    /// 服务依赖解析（注入环境）。
    let services: any ServiceClients
    /// 本代次受管作用域（ManagedPluginScope）。
    let scope: any PluginScope
    /// 原生监听入口（提供者返回 nil 时不注入）。
    let nativeLifecycle: (any NativeLifecycleAccess)?
}
