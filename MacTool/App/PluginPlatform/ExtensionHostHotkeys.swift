//
// ExtensionHostHotkeys.swift
// MacTool App · PluginPlatform（宿主集成装配面）
//
// 插件热键注册（W3 Track 3 / 增强）：
// - ShortcutDescriptor 纯解析清单 defaultShortcut 字符串，支持 Carbon
//   键值/修饰位互转与展示标签，完全可单测（不触达系统监听）；
// - ExtensionHostHotkeyOverridesStore 持久化用户自定义录制/清除状态；
// - ExtensionHostHotkeyRegistry 从 PluginCatalog 汇总已启用插件的
//   contributions.hotkeys 并合并覆盖表，重复快捷键先到保留并记录冲突诊断；
// - 仅在真实启动副作用模式经 Carbon RegisterEventHotKey 注册全局热键
//   （不依赖辅助功能权限），并在停机或暂停录制期安全释放。
//

import AppKit
import Carbon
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

    /// 由 Carbon 键值与修饰位构造（与 HostKeyRecorderView `hotkey` 编码一致）。
    init(keyCode: UInt16, carbonModifiers: UInt32) {
        var flags: NSEvent.ModifierFlags = []
        if carbonModifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if carbonModifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if carbonModifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if carbonModifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        self.init(keyCode: keyCode, modifiers: flags)
    }

    /// Carbon 修饰位（cmdKey / shiftKey / optionKey / controlKey）。
    var carbonModifiers: UInt32 {
        var value: UInt32 = 0
        if modifiers.contains(.command) { value |= UInt32(cmdKey) }
        if modifiers.contains(.shift) { value |= UInt32(shiftKey) }
        if modifiers.contains(.option) { value |= UInt32(optionKey) }
        if modifiers.contains(.control) { value |= UInt32(controlKey) }
        return value
    }

    /// 可读展示标签（⌃⌥⇧⌘ + 键名）。
    var displayLabel: String {
        var symbols = ""
        if modifiers.contains(.control) { symbols += "⌃" }
        if modifiers.contains(.option) { symbols += "⌥" }
        if modifiers.contains(.shift) { symbols += "⇧" }
        if modifiers.contains(.command) { symbols += "⌘" }
        return symbols + (Self.displayKeyLabels[keyCode] ?? "键码 \(keyCode)")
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
        "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25, "0": 29,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111
    ]

    /// 虚拟键码 → 可读键名表（与 HostKeyRecorderView 口径一致）。
    private static let displayKeyLabels: [UInt16: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B",
        12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4",
        22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O",
        32: "U", 33: "[", 34: "I", 35: "P", 36: "↩", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";",
        42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 48: "⇥", 49: "空格", 50: "`", 51: "⌫",
        53: "Esc", 96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9", 103: "F11", 109: "F10",
        111: "F12", 115: "↖", 116: "⇞", 117: "⌦", 118: "F4", 119: "↘", 120: "F2", 121: "⇟",
        122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑"
    ]
}

// MARK: - 持久化覆盖存储

/// 单条命令热键覆盖项（自定义键值或显式清除）。
struct ExtensionHostHotkeyOverride: Codable, Equatable, Sendable {
    let cleared: Bool
    let keyCode: UInt16?
    let carbonModifiers: UInt32?

    static let cleared = ExtensionHostHotkeyOverride(
        cleared: true, keyCode: nil, carbonModifiers: nil
    )

    static func custom(keyCode: UInt16, carbonModifiers: UInt32) -> ExtensionHostHotkeyOverride {
        ExtensionHostHotkeyOverride(
            cleared: false, keyCode: keyCode, carbonModifiers: carbonModifiers
        )
    }
}

/// Extension Host 插件快捷键用户自定义持久化存储（原子写 JSON）。
struct ExtensionHostHotkeyOverridesStore: Sendable {
    let fileURL: URL

    /// 读取全部命令热键覆盖；文件缺失或不可解码时安全返回空表。
    func load() -> [String: ExtensionHostHotkeyOverride] {
        guard let data = try? Data(contentsOf: fileURL),
            let decoded = try? JSONDecoder().decode(
                [String: ExtensionHostHotkeyOverride].self, from: data
            ) else {
            return [:]
        }
        return decoded
    }

    /// 查询单条命令的当前覆盖状态（nil 表示沿用清单默认）。
    func override(for commandID: CommandID) -> ExtensionHostHotkeyOverride? {
        load()[commandID.rawValue]
    }

    /// 持久化自定义热键。
    func setCustom(commandID: CommandID, keyCode: UInt16, carbonModifiers: UInt32) throws {
        var current = load()
        current[commandID.rawValue] = .custom(keyCode: keyCode, carbonModifiers: carbonModifiers)
        try save(current)
    }

    /// 显式清除命令热键（禁用该条默认绑定）。
    func clear(commandID: CommandID) throws {
        var current = load()
        current[commandID.rawValue] = .cleared
        try save(current)
    }

    /// 移除覆盖，恢复沿用清单默认快捷键。
    func resetToDefault(commandID: CommandID) throws {
        var current = load()
        current.removeValue(forKey: commandID.rawValue)
        try save(current)
    }

    private func save(_ overrides: [String: ExtensionHostHotkeyOverride]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(overrides)
        try data.write(to: fileURL, options: .atomic)
    }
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

/// 插件热键注册表：汇总启用插件贡献、合并用户覆盖、冲突先到保留、Carbon 全局热键统一管理。
@MainActor
final class ExtensionHostHotkeyRegistry {
    private static let carbonSignature: OSType = 0x4D544548 // 'MTEH'

    /// 当前生效绑定（清单声明顺序，先到保留）。
    private(set) var bindings: [HotkeyBinding] = []
    /// 重复快捷键冲突诊断表（按检出顺序）。
    private(set) var conflicts: [HotkeyConflictDiagnostic] = []
    /// 无法解析的清单快捷键（按检出顺序）。
    private(set) var invalidShortcuts: [InvalidShortcutDiagnostic] = []
    /// 系统 Carbon 注册失败的绑定（多为已被其他应用或旧版插件占用）。
    private(set) var registrationFailedBindings: [HotkeyBinding] = []
    /// 是否正处于临时暂停状态（快捷键录制中避免触发自身热键）。
    private(set) var isSuspended = false
    /// 按键命中回调（宿主注入命令执行；未注入时仅匹配不执行）。
    var onInvoke: (@MainActor (PluginID, CommandID) async -> Void)?

    /// 用户自定义热键覆盖存储（nil 表示不读取覆盖）。
    private let overridesStore: ExtensionHostHotkeyOverridesStore?
    /// 是否允许挂载系统按键监听（缺省跟随宿主启动副作用模式；测试恒为 false）。
    private let allowsMonitors: Bool
    private var eventHandlerRef: EventHandlerRef?
    private var registeredHotKeys: [(id: UInt32, ref: EventHotKeyRef, binding: HotkeyBinding)] = []

    /// 系统监听是否已挂载（Carbon 事件处理器已安装）。
    var isMonitorsInstalled: Bool { eventHandlerRef != nil }

    init(
        allowsMonitors: Bool = HostAppRuntime.shouldRunAppStartupSideEffects,
        overridesStore: ExtensionHostHotkeyOverridesStore? = nil,
        onInvoke: (@MainActor (PluginID, CommandID) async -> Void)? = nil
    ) {
        self.allowsMonitors = allowsMonitors
        self.overridesStore = overridesStore
        self.onInvoke = onInvoke
    }

    /// 暂停/恢复热键监听（录制新快捷键期间暂停，防止旧组合被立刻触发）。
    func setSuspended(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        guard allowsMonitors, isMonitorsInstalled else { return }
        if suspended {
            unregisterCarbonHotKeys()
        } else {
            reregisterCarbonHotKeys()
        }
    }

    /// 从目录汇总已启用插件的热键贡献并重建绑定表（含冲突/非法诊断）。
    func refresh(catalog: PluginCatalog, enabledPluginIDs: Set<PluginID>) {
        let manifests = catalog.allManifests.filter { enabledPluginIDs.contains($0.id) }
        refresh(manifests: manifests)
    }

    /// 按给定清单顺序汇总并合并覆盖表（先到保留）：编排顺序即目录排序顺序。
    func refresh(manifests: [PluginManifest]) {
        let overrides = overridesStore?.load() ?? [:]
        var seen: [ShortcutDescriptor: HotkeyBinding] = [:]
        var nextBindings: [HotkeyBinding] = []
        var nextConflicts: [HotkeyConflictDiagnostic] = []
        var nextInvalid: [InvalidShortcutDiagnostic] = []
        for manifest in manifests {
            for hotkey in manifest.contributions.hotkeys {
                let resolved: (descriptor: ShortcutDescriptor, rawShortcut: String)
                if let custom = overrides[hotkey.command.rawValue] {
                    if custom.cleared { continue }
                    if let keyCode = custom.keyCode, let carbonMods = custom.carbonModifiers {
                        let descriptor = ShortcutDescriptor(keyCode: keyCode, carbonModifiers: carbonMods)
                        resolved = (descriptor, descriptor.displayLabel)
                    } else if let parsed = ShortcutDescriptor.parse(hotkey.defaultShortcut) {
                        resolved = (parsed, hotkey.defaultShortcut)
                    } else {
                        nextInvalid.append(InvalidShortcutDiagnostic(
                            pluginID: manifest.id, commandID: hotkey.command,
                            rawShortcut: hotkey.defaultShortcut
                        ))
                        continue
                    }
                } else {
                    guard let descriptor = ShortcutDescriptor.parse(hotkey.defaultShortcut) else {
                        nextInvalid.append(InvalidShortcutDiagnostic(
                            pluginID: manifest.id, commandID: hotkey.command,
                            rawShortcut: hotkey.defaultShortcut
                        ))
                        continue
                    }
                    resolved = (descriptor, hotkey.defaultShortcut)
                }
                let binding = HotkeyBinding(
                    pluginID: manifest.id, commandID: hotkey.command,
                    descriptor: resolved.descriptor, rawShortcut: resolved.rawShortcut
                )
                if let kept = seen[resolved.descriptor] {
                    nextConflicts.append(HotkeyConflictDiagnostic(
                        descriptor: resolved.descriptor, kept: kept, rejected: binding
                    ))
                } else {
                    seen[resolved.descriptor] = binding
                    nextBindings.append(binding)
                }
            }
        }
        bindings = nextBindings
        conflicts = nextConflicts
        invalidShortcuts = nextInvalid
        if allowsMonitors && isMonitorsInstalled && !isSuspended {
            reregisterCarbonHotKeys()
        }
    }

    /// 纯分发：按键是否命中已登记绑定（不依赖系统监听，供单测）。
    func matchingBinding(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> HotkeyBinding? {
        let normalized = ShortcutDescriptor.normalizedModifiers(modifiers)
        return bindings.first {
            $0.descriptor.keyCode == keyCode && $0.descriptor.modifiers == normalized
        }
    }

    // MARK: 系统 Carbon 全局热键

    /// 挂载 Carbon 事件处理器并注册全部当前绑定（幂等）；非启动副作用模式跳过。
    func installMonitorsIfNeeded() {
        guard allowsMonitors else { return }
        _ = installCarbonEventHandlerIfNeeded()
        if !isSuspended {
            reregisterCarbonHotKeys()
        }
    }

    /// 注销全部热键句柄并移除 Carbon 事件处理器（幂等；停机路径调用）。
    func removeAllMonitors() {
        unregisterCarbonHotKeys()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func installCarbonEventHandlerIfNeeded() -> Bool {
        if eventHandlerRef != nil { return true }
        var kind = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, pointer in
            guard let event, let pointer else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr,
                hotKeyID.signature == ExtensionHostHotkeyRegistry.carbonSignature else {
                return OSStatus(eventNotHandledErr)
            }
            return MainActor.assumeIsolated {
                let owner = Unmanaged<ExtensionHostHotkeyRegistry>.fromOpaque(pointer).takeUnretainedValue()
                guard owner.handleCarbonHotKey(id: hotKeyID.id) else {
                    return OSStatus(eventNotHandledErr)
                }
                return noErr
            }
        }
        return InstallEventHandler(
            GetApplicationEventTarget(), callback, 1, &kind, userData, &eventHandlerRef
        ) == noErr
    }

    private func handleCarbonHotKey(id: UInt32) -> Bool {
        guard !isSuspended,
            let entry = registeredHotKeys.first(where: { $0.id == id }),
            let onInvoke else {
            return false
        }
        Task { @MainActor in
            await onInvoke(entry.binding.pluginID, entry.binding.commandID)
        }
        return true
    }

    private func reregisterCarbonHotKeys() {
        unregisterCarbonHotKeys()
        guard installCarbonEventHandlerIfNeeded() else {
            registrationFailedBindings = bindings
            return
        }
        var nextRegistered: [(id: UInt32, ref: EventHotKeyRef, binding: HotkeyBinding)] = []
        var nextFailed: [HotkeyBinding] = []
        for (index, binding) in bindings.enumerated() {
            let hotKeyID = UInt32(index + 1)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(binding.descriptor.keyCode),
                binding.descriptor.carbonModifiers,
                EventHotKeyID(signature: Self.carbonSignature, id: hotKeyID),
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                nextRegistered.append((id: hotKeyID, ref: ref, binding: binding))
            } else {
                nextFailed.append(binding)
            }
        }
        registeredHotKeys = nextRegistered
        registrationFailedBindings = nextFailed
    }

    private func unregisterCarbonHotKeys() {
        for entry in registeredHotKeys {
            UnregisterEventHotKey(entry.ref)
        }
        registeredHotKeys.removeAll()
        registrationFailedBindings.removeAll()
    }
}
