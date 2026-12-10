//
// PluginKernel.swift
// MacTool 插件平台 · PluginKernel 模块
//
// 模块边界（docs/plugin-architecture.md 第 4、11 节）：
// - 定义插件内核：发现注册、依赖解析、生命周期、命令与服务路由、任务与资源。
//   按 T08–T14 任务填充。
// - 允许依赖：PluginSDK（传递依赖 CoreTypes、ServiceContracts）。
// - 不得导入 AppKit、SwiftUI；不得依赖 UI、平台服务或传输模块；
//   不得认识任何业务 Controller。
//
// T01 状态：仅建立构建边界；占位标记不表示任何内核能力已交付。
//

import PluginSDK

/// PluginKernel 模块边界标记。
public enum PluginKernelModule {
    /// 模块标识，供链接验证使用。
    public static let moduleName = "PluginKernel"
}
