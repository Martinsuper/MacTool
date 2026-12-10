//
// PluginSDK.swift
// MacTool 插件平台 · PluginSDK 模块
//
// 模块边界（docs/plugin-architecture.md 第 11 节、docs/plugin-sdk-protocol.md）：
// - 定义插件公开接口：生命周期、能力、贡献与类型化调用；按 T05–T07 任务填充。
// - 允许依赖：CoreTypes、ServiceContracts。
// - 不得导入 AppKit、SwiftUI（原生 UI 只在 PluginUI；PlatformServices 仅允许
//   AppKit 用于系统适配），不得依赖内核、平台服务或传输模块。
//
// T01 状态：仅建立构建边界；占位标记不表示任何 SDK 接口已交付。
//

@_exported import CoreTypes
@_exported import ServiceContracts

/// PluginSDK 模块边界标记。
public enum PluginSDKModule {
    /// 模块标识，供链接验证使用。
    public static let moduleName = "PluginSDK"
}
