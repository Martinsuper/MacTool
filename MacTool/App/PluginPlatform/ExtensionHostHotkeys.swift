//
// ExtensionHostHotkeys.swift
// MacTool App · PluginPlatform（宿主集成装配面）
//
// 插件热键注册（W3 Track 3）：
// - ShortcutDescriptor 纯解析清单 defaultShortcut 字符串为 macOS 虚拟键码
//   + NSEvent 修饰键集合，完全可单测（不触达系统监听）；
// - ExtensionHostHotkeyRegistry 从 PluginCatalog 汇总已启用插件的
//   contributions.hotkeys，重复快捷键先到保留并记录冲突诊断；
// - 仅在真实启动副作用模式挂载全局/局部按键监听，停机时全部移除。
//

import AppKit
import Foundation
import PluginKernel
import PluginSDK

// MARK: - 快捷键描述

/// 已解析的快捷键：虚拟键码 + 修饰键集合（比较前统一归一相关修饰位）。
struct ShortcutDescriptor: Sendable, Hashable {
    /// macOS 虚拟键码（ANSI 键盘布局）。
    let keyCode: UInt16
    /// 修饰键集合（仅 Command/Control/Option/Shift 相关位）。
    let modifiers: NSEvent.ModifierFlags

    /// 参与匹配的相关修饰位（忽略 CapsLock/数字键盘/功能键等环境位）。
    static let relevantModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifiers = Self.normalizedModifiers(modifiers)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(keyCode)
        hasher.combine(modifiers.rawValue)
    }

    static func == (lhs: ShortcutDescriptor, rhs: ShortcutDescriptor) -> Bool {
        lhs.keyCode == rhs.keyCode && lhs.modifiers == rhs.modifiers
    }

    /// 将环境修饰位归一为相关集合（匹配与存储统一口径）。
    static func normalizedModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags.intersection(relevantModifiers)
    }

    /// 是否与给定按键事件一致（修饰位归一后比较）。
    func matches(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        self.keyCode == keyCode && self.modifiers == Self.normalizedModifiers(modifiers)
    }

    /// 纯解析默认快捷键字符串（如 "Option+Command+P"、"Control+Option+Space"）。
    ///
    /// 支持修饰键 Command/Option/Shift/Control（含 Cmd/Opt/Alt/Ctrl 别名），
    /// 支持按键字母、数字、Space、Return、Escape、Tab；恰好一个按键、
    /// 无空片段、无未知片段才成功，其余一律返回 nil。
    static func parse(_ raw: String) -> ShortcutDescriptor? {
        let tokens = raw.split(separator: "+", omittingEmptySubsequences: false).map { segment in
            segment.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard !tokens.isEmpty, tokens.allSatisfy({ !$0.isEmpty }) else { return nil }
        var modifiers: NSEvent.ModifierFlags = []
        var keyCode: UInt16?
        for token in tokens {
            switch token {
            case "command", "cmd", "⌘":
                modifiers.insert(.command)
            case "option", "opt", "alt", "⌥":
                modifiers.insert(.option)
            case "shift", "⇧":
                modifiers.insert(.shift)
            case "control", "ctrl", "⌃":
                modifiers.insert(.control)
            default:
                guard keyCode == nil, let code = Self.keyCode(for: token) else { return nil }
                keyCode = code
            }
        }
        guard let keyCode else { return nil }
        return ShortcutDescriptor(keyCode: keyCode, modifiers: modifiers)
    }

    /// 按键片段 → 虚拟键码（ANSI 布局；单字母/数字直查表，具名键单独映射）。
    private static func keyCode(for token: String) -> UInt16? {
        switch token {
        case "space": return 49
        case "return", "enter": return 36
        case "escape", "esc": return 53
        case "tab": return 48
        default: return letterOrDigitKeyCodes[token]
        }
    }

    /// 字母与数字键码表（macOS ANSI 虚拟键码）。
    private static let letterOrDigitKeyCodes: [String: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "g": 5, "h": 4, "j": 38, "k": 40, "l": 37,
        "q": 12, "w": 13, "e": 14, "r": 15, "t": 17, "y": 16, "u": 32, "i": 34, "o": 31, "p": 35,
        "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "n": 45, "m": 46,
        "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25, "0": 29
    ]
}

// MARK: - 热键注册表

/// 已登记的插件热键绑定。
struct HotkeyBinding: Sendable, Hashable {
    let pluginID: PluginID
    let commandID: CommandID
    let descriptor: ShortcutDescriptor
    /// 清单声明的原始快捷键字符串（诊断与回显用）。
    let rawShortcut: String
}

/// 重复快捷键冲突诊断：先到绑定保留，后到绑定被拒绝。
struct HotkeyConflictDiagnostic: Sendable, Hashable {
    let descriptor: ShortcutDescriptor
    let kept: HotkeyBinding
    let rejected: HotkeyBinding
}

/// 无法解析的快捷键诊断（清单字符串非法，绑定被跳过）。
struct InvalidShortcutDiagnostic: Sendable, Hashable {
    let pluginID: PluginID
    let commandID: CommandID
    let rawShortcut: String
}

/// 插件热键注册表：汇总启用插件贡献、冲突先到保留、系统监听统一管理。
@MainActor
final class ExtensionHostHotkeyRegistry {
    /// 当前生效绑定（清单声明顺序，先到保留）。
    private(set) var bindings: [HotkeyBinding] = []
    /// 重复快捷键冲突诊断表（按检出顺序）。
    private(set) var conflicts: [HotkeyConflictDiagnostic] = []
    /// 无法解析的清单快捷键（按检出顺序）。
    private(set) var invalidShortcuts: [InvalidShortcutDiagnostic] = []
    /// 按键命中回调（宿主注入命令执行；未注入时仅匹配不执行）。
    var onInvoke: (@MainActor (PluginID, CommandID) async -> Void)?

    /// 是否允许挂载系统按键监听（缺省跟随宿主启动副作用模式；测试恒为 false）。
    private let allowsMonitors: Bool
    private var monitors: [Any] = []

    /// 系统监听是否已挂载。
    var isMonitorsInstalled: Bool { !monitors.isEmpty }

    init(
        allowsMonitors: Bool = HostAppRuntime.shouldRunAppStartupSideEffects,
        onInvoke: (@MainActor (PluginID, CommandID) async -> Void)? = nil
    ) {
        self.allowsMonitors = allowsMonitors
        self.onInvoke = onInvoke
    }

    /// 从目录汇总已启用插件的热键贡献并重建绑定表（含冲突/非法诊断）。
    func refresh(catalog: PluginCatalog, enabledPluginIDs: Set<PluginID>) {
        let manifests = catalog.allManifests.filter { enabledPluginIDs.contains($0.id) }
        refresh(manifests: manifests)
    }

    /// 按给定清单顺序汇总（先到保留）：编排顺序即目录排序顺序。
    func refresh(manifests: [PluginManifest]) {
        var seen: [ShortcutDescriptor: HotkeyBinding] = [:]
        var nextBindings: [HotkeyBinding] = []
        var nextConflicts: [HotkeyConflictDiagnostic] = []
        var nextInvalid: [InvalidShortcutDiagnostic] = []
        for manifest in manifests {
            for hotkey in manifest.contributions.hotkeys {
                guard let descriptor = ShortcutDescriptor.parse(hotkey.defaultShortcut) else {
                    nextInvalid.append(InvalidShortcutDiagnostic(
                        pluginID: manifest.id, commandID: hotkey.command,
                        rawShortcut: hotkey.defaultShortcut
                    ))
                    continue
                }
                let binding = HotkeyBinding(
                    pluginID: manifest.id, commandID: hotkey.command,
                    descriptor: descriptor, rawShortcut: hotkey.defaultShortcut
                )
                if let kept = seen[descriptor] {
                    nextConflicts.append(HotkeyConflictDiagnostic(
                        descriptor: descriptor, kept: kept, rejected: binding
                    ))
                } else {
                    seen[descriptor] = binding
                    nextBindings.append(binding)
                }
            }
        }
        bindings = nextBindings
        conflicts = nextConflicts
        invalidShortcuts = nextInvalid
    }

    /// 纯分发：按键是否命中已登记绑定（不依赖系统监听，供单测）。
    func matchingBinding(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> HotkeyBinding? {
        let normalized = ShortcutDescriptor.normalizedModifiers(modifiers)
        return bindings.first {
            $0.descriptor.keyCode == keyCode && $0.descriptor.modifiers == normalized
        }
    }

    // MARK: 系统监听

    /// 挂载全局/局部按键监听（幂等）；非启动副作用模式直接跳过（测试零触达）。
    func installMonitorsIfNeeded() {
        guard allowsMonitors, monitors.isEmpty else { return }
        let handler: (NSEvent) -> Bool = { [weak self] event in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.dispatchIfMatches(event) }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { event in
            _ = handler(event)
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            handler(event) ? nil : event
        }) {
            monitors.append(local)
        }
    }

    /// 移除全部已挂载监听（幂等；停机路径调用）。
    func removeAllMonitors() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
    }

    /// 事件命中登记绑定时回调执行并返回 true（局部监听据此吞事件）。
    private func dispatchIfMatches(_ event: NSEvent) -> Bool {
        guard let binding = matchingBinding(
            keyCode: event.keyCode, modifiers: event.modifierFlags
        ), let onInvoke else { return false }
        Task { @MainActor in
            await onInvoke(binding.pluginID, binding.commandID)
        }
        return true
    }
}
