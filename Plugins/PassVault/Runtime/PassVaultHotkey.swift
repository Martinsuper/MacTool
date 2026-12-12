import AppKit
import Carbon
import Foundation
import SwiftUI

/// 全局唤出热键值（Carbon 键码 + 修饰标志），与宿主管理协议的 {key, modifiers} JSON 对应。
struct PassVaultHotkey: Codable, Equatable {
    let key: UInt32
    let modifiers: UInt32

    init(key: UInt32, modifiers: UInt32) {
        self.key = key
        self.modifiers = modifiers
    }

    init(key: UInt32, flags: NSEvent.ModifierFlags) {
        var carbonFlags: UInt32 = 0
        if flags.contains(.command) { carbonFlags |= UInt32(cmdKey) }
        if flags.contains(.option) { carbonFlags |= UInt32(optionKey) }
        if flags.contains(.shift) { carbonFlags |= UInt32(shiftKey) }
        if flags.contains(.control) { carbonFlags |= UInt32(controlKey) }
        self.init(key: key, modifiers: carbonFlags)
    }

    /// 默认唤出键 ⌥⌘P（P 键码 35）。
    static let defaultOpen = PassVaultHotkey(key: 35, modifiers: UInt32(optionKey | cmdKey))

    var isSuitable: Bool {
        key <= 127 && (modifiers != 0
            || [96, 97, 98, 99, 100, 101, 103, 109, 111, 118, 120, 122].contains(key))
    }

    var label: String {
        let flags: [(Int, String)] = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        let symbols = flags.compactMap { modifiers & UInt32($0.0) != 0 ? $0.1 : nil }.joined()
        return symbols + keyLabel
    }

    private var keyLabel: String {
        let labels: [UInt32: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B",
            12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4",
            22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O",
            32: "U", 33: "[", 34: "I", 35: "P", 36: "↩", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";",
            42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 48: "⇥", 49: "空格", 50: "`", 51: "⌫",
            53: "Esc", 96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9", 103: "F11", 109: "F10",
            111: "F12", 115: "↖", 116: "⇞", 117: "⌦", 118: "F4", 119: "↘", 120: "F2", 121: "⇟",
            122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑"
        ]
        return labels[key] ?? "键码 \(key)"
    }
}

/// 插件进程内的全局热键注册器（Carbon RegisterEventHotKey，单条唤出热键）。
/// 注册失败（被其他应用占用）时静默失效，用户可在宿主插件管理页改录其他组合。
@MainActor
final class PassVaultWindowHotkey {
    private static let signature: OSType = 0x5056484B // PVHK
    private static let preferenceKey = "passvault.hotkey.openWindow"

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var handler: (() -> Void)?

    var shortcut: PassVaultHotkey? {
        let defaults = UserDefaults.standard
        if let value = defaults.object(forKey: Self.preferenceKey) {
            if let data = value as? Data {
                return try? JSONDecoder().decode(PassVaultHotkey.self, from: data)
            }
            return nil // 显式清除过（存 false）
        }
        return .defaultOpen
    }

    func start(handler: @escaping () -> Void) {
        self.handler = handler
        _ = installHandler()
        _ = registerCurrent()
    }

    func stop() {
        unregister()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        handler = nil
    }

    /// 持久化新值并立即生效；注册失败则回滚并返回 false。nil 表示清除。
    @discardableResult
    func setShortcut(_ newValue: PassVaultHotkey?) -> Bool {
        if let newValue, !newValue.isSuitable { return false }
        let defaults = UserDefaults.standard
        let oldValue = defaults.object(forKey: Self.preferenceKey)
        unregister()
        if let newValue, let data = try? JSONEncoder().encode(newValue) {
            defaults.set(data, forKey: Self.preferenceKey)
        } else {
            defaults.set(false, forKey: Self.preferenceKey)
        }
        if newValue != nil, !registerCurrent() {
            if let oldValue {
                defaults.set(oldValue, forKey: Self.preferenceKey)
            } else {
                defaults.removeObject(forKey: Self.preferenceKey)
            }
            _ = registerCurrent()
            return false
        }
        return true
    }

    private func registerCurrent() -> Bool {
        if hotKeyRef != nil { return true }
        guard let value = shortcut else { return true }
        guard installHandler() else { return false }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            value.key, value.modifiers,
            EventHotKeyID(signature: Self.signature, id: 1),
            GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        hotKeyRef = ref
        return true
    }

    private func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
    }

    private func installHandler() -> Bool {
        if eventHandlerRef != nil { return true }
        var kind = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed))
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, pointer in
            guard let event, let pointer else { return OSStatus(eventNotHandledErr) }
            var hotkey = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil,
                MemoryLayout<EventHotKeyID>.size, nil, &hotkey)
            guard status == noErr else { return status }
            return MainActor.assumeIsolated {
                let owner = Unmanaged<PassVaultWindowHotkey>.fromOpaque(pointer).takeUnretainedValue()
                guard hotkey.signature == PassVaultWindowHotkey.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                owner.handler?()
                return noErr
            }
        }
        return InstallEventHandler(
            GetApplicationEventTarget(), callback, 1, &kind, userData, &eventHandlerRef) == noErr
    }
}
