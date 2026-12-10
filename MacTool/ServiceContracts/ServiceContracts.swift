//
// ServiceContracts.swift
// MacTool 插件平台 · ServiceContracts 模块
//
// 模块边界（docs/plugin-architecture.md 第 11 节）：
// - 定义服务 Provider 契约；具体契约（OCR/翻译/上传等）按 T29 起的任务冻结。
// - 允许依赖：CoreTypes。
// - 不得导入 AppKit、SwiftUI，不得依赖内核、UI、平台服务或传输模块。
//
// T01 状态：仅建立构建边界；占位标记不表示任何服务契约已交付。
//

import CoreTypes

/// ServiceContracts 模块边界标记。
public enum ServiceContractsModule {
    /// 模块标识，供链接验证使用。
    public static let moduleName = "ServiceContracts"
}
