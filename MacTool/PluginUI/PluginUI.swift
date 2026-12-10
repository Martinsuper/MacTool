//
// PluginUI.swift
// MacTool 插件平台 · PluginUI 模块
//
// 模块边界（docs/plugin-architecture.md 第 11 节）：
// - 承载原生 UI 工厂与公共视觉组件；宿主与原生插件共享。
// - 允许依赖：PluginSDK（传递依赖 CoreTypes、ServiceContracts）。
// - 原生 UI 框架边界：PluginUI 允许 AppKit 与 SwiftUI；PlatformServices
//   允许 AppKit 用于系统适配（不承载业务界面）；其余模块禁止二者。
//
// T01 状态：仅建立构建边界；占位标记不表示任何 UI 组件已交付。
//

import AppKit
import PluginSDK

/// PluginUI 模块边界标记。
public enum PluginUIModule {
    /// 模块标识，供链接验证使用。
    public static let moduleName = "PluginUI"

    /// 本模块允许使用原生 UI 框架；运行时可验证 AppKit 可用。
    public static var isNativeUIFrameworkAvailable: Bool {
        NSClassFromString("NSApplication") != nil
    }
}
