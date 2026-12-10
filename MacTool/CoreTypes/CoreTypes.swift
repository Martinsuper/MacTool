//
// CoreTypes.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 模块边界（docs/plugin-architecture.md 第 11 节）：
// - 定义插件平台的基础值类型层；后续任务（T02 起）在此填充身份 ID、
//   运行代次、JSONValue、版本范围、错误与副作用类型。
// - 依赖图唯一根：不得导入 AppKit、SwiftUI，不得依赖任何其他平台模块。
//
// T01 状态：仅建立构建边界；占位标记不表示任何 SDK 功能已交付。
//

/// CoreTypes 模块边界标记。
public enum CoreTypesModule {
    /// 模块标识，供链接验证使用。
    public static let moduleName = "CoreTypes"
}
