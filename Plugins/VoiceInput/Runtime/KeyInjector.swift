import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Apple 虚拟键码表（与 Python mac_keys.py 逐项一致）
enum KeyCodes {
    static let table: [String: UInt32] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26,
        "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35, "enter": 36,
        "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, "tab": 48, "space": 49,
        "backspace": 51, "escape": 53, "left-command": 55, "left-shift": 56,
        "left-option": 58, "left-ctrl": 59, "right-shift": 60, "right-option": 61,
        "right-ctrl": 62, "right-command": 54, "fn": 63,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111
    ]
    static let aliases: [String: String] = [
        "ctrl": "left-ctrl", "control": "left-ctrl", "shift": "left-shift",
        "alt": "left-option", "option": "left-option", "left-alt": "left-option",
        "right-alt": "right-option", "cmd": "left-command", "command": "left-command",
        "win": "left-command", "left-win": "left-command", "right-win": "right-command",
        "return": "enter", "esc": "escape", "globe": "fn"
    ]
    static let modifierFlags: [UInt32: UInt64] = [
        55: 1 << 20, 54: 1 << 20, // command
        56: 1 << 17, 60: 1 << 17, // shift
        58: 1 << 19, 61: 1 << 19, // option
        59: 1 << 18, 62: 1 << 18, // ctrl
        63: 1 << 23 // fn
    ]

    /// 解析 "f9" / "cmd+shift+space" 等 → [修饰键..., 普通键]
    static func resolve(_ spec: String) throws -> [UInt32] {
        let parts = spec.lowercased().split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty else { throw InjectorError.unsupportedKey(spec) }
        var keys: [UInt32] = []
        for (i, part) in parts.enumerated() {
            let name = aliases[part] ?? part
            guard let code = table[name] else {
                throw InjectorError.unsupportedKey(part)
            }
            if i < parts.count - 1 && modifierFlags[code] == nil {
                throw InjectorError.modifierOrder
            }
            if keys.contains(code) {
                throw InjectorError.duplicateKey
            }
            keys.append(code)
        }
        return keys
    }
}

enum InjectorError: Error, CustomStringConvertible {
    case unsupportedKey(String)
    case modifierOrder
    case duplicateKey
    case notReady(String)

    var description: String {
        switch self {
        case .unsupportedKey(let k): return "不支持的 Mac 键名：\(k)"
        case .modifierOrder: return "组合键的修饰键必须放在普通键之前"
        case .duplicateKey: return "快捷键不能包含重复按键"
        case .notReady(let m): return m
        }
    }
}

/// 辅助功能权限引导：未授权时调起系统弹窗并自动打开设置面板，
/// 用户只需点一次开关（macOS 不允许应用自授此权限，这是自动化上限）。
/// 弹窗节流 90 秒；首次引导才开面板，避免反复打扰。
@MainActor
enum AccessibilityPermission {
    private static var lastPromptAt: TimeInterval = -.infinity
    private static let repromptInterval: TimeInterval = 90
    private static var paneOpened = false

    @discardableResult
    static func ensure(prompt: Bool = true) -> Bool {
        if AXIsProcessTrusted() { return true }
        guard prompt else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPromptAt >= repromptInterval else { return false }
        lastPromptAt = now
        // 字面量与 kAXTrustedCheckOptionPrompt 等值；后者为全局可变符号，Swift 6 下不可并发引用。
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
        Log.line("[perm] 辅助功能未授权：已弹系统引导")
        if !paneOpened {
            paneOpened = true
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
                Log.line("[perm] 已自动打开辅助功能设置面板")
            }
        }
        return false
    }
}

/// CGEvent 底层键盘：维护修饰键按住状态，投递到 HID tap。
protocol KeyboardOutput: AnyObject {
    var permitted: Bool { get }
    func post(code: UInt32, up: Bool) throws
    func holdModifier(_ code: UInt32)
    func releaseModifier(_ code: UInt32)
}

final class QuartzKeyboard: KeyboardOutput {
    private var modifiers = Set<UInt32>()
    var permitted: Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }

    func post(code: UInt32, up: Bool) throws {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: !up) else {
            throw InjectorError.notReady("Quartz 未创建键盘事件")
        }
        let flags = modifiers.reduce(UInt64(0)) { $0 | (KeyCodes.modifierFlags[$1] ?? 0) }
        event.flags = CGEventFlags(rawValue: flags)
        if KeyCodes.modifierFlags[code] != nil { event.type = .flagsChanged }
        event.post(tap: .cghidEventTap)
    }

    func holdModifier(_ code: UInt32) { modifiers.insert(code) }
    func releaseModifier(_ code: UInt32) { modifiers.remove(code) }
}

enum HotkeyMode {
    case hold, tap, start
    init(_ string: String) throws {
        switch string {
        case "hold": self = .hold
        case "tap": self = .tap
        case "start": self = .start
        default: throw InjectorError.unsupportedKey("模式仅支持 hold/tap/start")
        }
    }
}

/// Owned by Forwarder's session lock. Track only keys this injector pressed.
final class KeyInjector {
    let keyboard: KeyboardOutput
    let mode: HotkeyMode
    private let keys: [UInt32]
    private let stopKeys: [UInt32]?
    private var pressed: [UInt32] = []
    private(set) var held = false
    private(set) var active = false

    init(spec: String, mode: String, keyboard: KeyboardOutput, stopSpec: String? = nil) throws {
        self.keyboard = keyboard
        self.mode = try HotkeyMode(mode)
        self.keys = try KeyCodes.resolve(spec)
        self.stopKeys = try stopSpec.map { try KeyCodes.resolve($0) }
    }

    var ready: Bool { keyboard.permitted }

    private func pressAll(_ codes: [UInt32]? = nil) throws {
        for code in codes ?? keys {
            pressed.append(code) // Include a partially failed post in cleanup.
            if KeyCodes.modifierFlags[code] != nil { keyboard.holdModifier(code) }
            try keyboard.post(code: code, up: false)
        }
    }

    private func releaseAll() {
        let releasing = Array(pressed.reversed())
        pressed.removeAll()
        for code in releasing {
            if KeyCodes.modifierFlags[code] != nil { keyboard.releaseModifier(code) }
            try? keyboard.post(code: code, up: true)
        }
        held = false
    }

    func click(keys: [UInt32]? = nil) throws {
        guard ready else { throw InjectorError.notReady("辅助功能权限未就绪") }
        defer { releaseAll() }
        try pressAll(keys)
        usleep(60_000)
    }

    func start() throws {
        guard !active else { return }
        guard ready else { throw InjectorError.notReady("辅助功能权限未就绪") }
        do {
            if mode == .hold { try pressAll(); held = true }
            else { try click() }
            active = true
        } catch { releaseAll(); throw error }
    }

    func stop(sendTap: Bool = true) {
        guard active else { releaseAll(); return }
        active = false
        if mode == .hold { releaseAll() }
        else if mode == .tap && sendTap && ready { try? click(keys: stopKeys) }
    }
}
