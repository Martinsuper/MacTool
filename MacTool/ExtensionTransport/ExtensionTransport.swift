//
// ExtensionTransport.swift
// MacTool 插件平台 · ExtensionTransport 模块
//
// 模块边界（docs/plugin-architecture.md 第 9、11 节、docs/plugin-sdk-protocol.md）：
// - 定义外部插件进程通信：帧解析、双向 RPC、握手与进程管理。
//   按 T16–T19 任务填充。
// - 允许依赖：PluginSDK（传递依赖 CoreTypes、ServiceContracts）。
// - 不得导入 AppKit、SwiftUI；不得依赖内核、UI 或平台服务模块。
//
// T01 状态：仅建立构建边界；占位标记不表示任何传输能力已交付。
//

import PluginSDK

/// ExtensionTransport 模块边界标记。
public enum ExtensionTransportModule {
    /// 模块标识，供链接验证使用。
    public static let moduleName = "ExtensionTransport"
}
