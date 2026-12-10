//
// PluginMenuKeyEquivalent.swift
// MacTool 插件平台 · PluginUI 模块 · MenuCommands
//
// 菜单快捷键值类型（T40，docs/plugin-implementation-tasks.md T40）：
// - 纯值类型，只依赖 PluginSDK（HotkeyModifiers）与 Foundation，不导入
//   AppKit/SwiftUI；宿主装配侧把该值映射为平台键等价物（NSMenuItem 的
//   keyEquivalent + 掩码由 App 接线层转换，本模块不认识 AppKit 类型）；
// - 键字符归一化为小写，保证 Cmd+K 与 Cmd+k 的冲突裁决确定一致；
// - 约定键字符串为单个字符（与 NSMenuItem keyEquivalent 口径一致）；
//   isWellFormed 供接线层判断该值能否生效，不合法的值在构建器中仍参与
//   冲突分组（确定性优先），接线层不为其设置键等价物。
//

import PluginSDK

/// 菜单条目的快捷键值：单个键字符 + 修饰键集合。
public struct PluginMenuKeyEquivalent: Sendable, Hashable {
    /// 键字符（小写归一化后的字符串；约定单字符）。
    public let key: String
    /// 修饰键集合（复用 PluginSDK 的 HotkeyModifiers，不引入 AppKit 掩码）。
    public let modifiers: HotkeyModifiers

    /// 公开构造：键字符小写归一化后存储。
    public init(key: String, modifiers: HotkeyModifiers) {
        self.key = key.lowercased()
        self.modifiers = modifiers
    }

    /// 是否符合单字符口径（接线层据此决定是否设置键等价物）。
    public var isWellFormed: Bool {
        key.count == 1
    }
}
