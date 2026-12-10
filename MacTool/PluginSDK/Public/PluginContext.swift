//
// PluginContext.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 插件上下文（docs/plugin-sdk-protocol.md 第 4 节）：
// - 身份和允许依赖由宿主注入，不暴露宿主对象；
// - settings/services/scope 为插件级访问；nativeLifecycle 仅注入
//   原生插件（外部插件为 nil，不获得原生实时监听接口）；
// - 持续监听属于插件生命周期；事件触发的业务工作由内核创建新操作。
//

import CoreTypes
import Foundation

/// 插件上下文：激活时由宿主注入的身份与依赖出口。
public protocol PluginContext: Sendable {
    /// 插件身份（清单 ID 与版本）。
    var identity: PluginIdentity { get }
    /// 运行身份（本次激活的会话与代次）。
    var runtime: RuntimeIdentity { get }

    /// 配置快照与条件写入。
    var settings: any SettingsAccess { get }
    /// 类型化服务依赖解析。
    var services: any ServiceClients { get }
    /// 运行作用域（令牌、任务与回收跟踪）。
    var scope: any PluginScope { get }

    /// 原生监听与动态热键入口；仅原生插件可获取，外部插件为 nil。
    var nativeLifecycle: (any NativeLifecycleAccess)? { get }
}
