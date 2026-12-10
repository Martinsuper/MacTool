//
// PlatformServices.swift
// MacTool 插件平台 · PlatformServices 模块
//
// 模块边界（docs/plugin-architecture.md 第 8、11 节）：
// - 定义受管理的系统能力与基础设施适配：剪贴板、屏幕、输入、窗口、
//   权限、存储、凭据、网络、诊断。按 T26–T28 等任务填充。
// - 允许依赖：PluginSDK（传递依赖 CoreTypes、ServiceContracts）。
// - 系统适配实现允许导入 AppKit（NSPasteboard、NSWorkspace、NSWindow 等）；
//   不得导入 SwiftUI，不承载业务界面；不得依赖内核、UI 或传输模块；
//   不得认识任何业务 Controller。
//
// T01 状态：仅建立构建边界；占位标记不表示任何平台服务已交付。
//

import PluginSDK

/// PlatformServices 模块边界标记。
public enum PlatformServicesModule {
    /// 模块标识，供链接验证使用。
    public static let moduleName = "PlatformServices"
}
