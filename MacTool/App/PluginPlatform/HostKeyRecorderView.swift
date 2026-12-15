//
// HostKeyRecorderView.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 宿主侧快捷键录制（自 HostPluginManagementView.swift 拆分）。

import AppKit
import CoreTypes
import Foundation
import PluginSDK
import PluginUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 热键录制器

/// 宿主侧快捷键录制：按键（与鼠标侧键）捕获后按 kind 编码回传。
/// - hotkey：{key, modifiers 碳键码}
/// - inputChord：{key:{type,code}, modifiers CGEventFlags 原值}
/// - keySpec：字符串（ctrl+alt+shift+cmd 序在前，键名在后）
struct HostKeyRecorderView: View {
    let kind: String
    var label: String?
    var isEnabled = true
    var onListeningChanged: ((Bool) -> Void)?
    let onCapture: (JSONValue) -> Void

    @State private var listening = false
    @State private var monitor: Any?

    var body: some View {
        Button(listening ? "按下快捷键…" : (label?.isEmpty == false ? label! : "录制快捷键")) {
            if listening {
                stop()
            } else {
                start()
            }
        }
        .disabled(!isEnabled)
        .onDisappear { stop() }
    }

    private func start() {
        stop()
        listening = true
        onListeningChanged?(true)
        var mask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        if kind == "inputChord" {
            mask.formUnion([.rightMouseDown, .otherMouseDown])
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            handle(event)
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        let wasListening = listening
        listening = false
        if wasListening {
            onListeningChanged?(false)
        }
    }

    private func finish(_ value: JSONValue?) {
        stop()
        if let value { onCapture(value) }
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .rightMouseDown:
            finish(.object([
                "key": .object(["type": .string("mouse"), "code": .number(.int(1))]),
                "modifiers": .number(.int(Int64(cgModifiers(event.modifierFlags))))
            ]))
        case .otherMouseDown:
            finish(.object([
                "key": .object(["type": .string("mouse"), "code": .number(.int(Int64(event.buttonNumber)))]),
                "modifiers": .number(.int(Int64(cgModifiers(event.modifierFlags))))
            ]))
        case .keyDown:
            let plain = event.modifierFlags.isDisjoint(with: [.command, .option, .shift, .control, .function])
            if event.keyCode == 53 && plain {
                finish(nil)
                return
            }
            guard let value = encode(keyCode: UInt32(event.keyCode), flags: event.modifierFlags) else {
                NSSound.beep()
                return
            }
            finish(value)
        default:
            break
        }
    }

    private func encode(keyCode: UInt32, flags: NSEvent.ModifierFlags) -> JSONValue? {
        switch kind {
        case "keySpec":
            guard let spec = Self.keySpec(keyCode: keyCode, flags: flags) else { return nil }
            return .string(spec)
        case "inputChord":
            return .object([
                "key": .object(["type": .string("keyboard"), "code": .number(.int(Int64(keyCode)))]),
                "modifiers": .number(.int(Int64(cgModifiers(flags))))
            ])
        default: // hotkey
            let modifiers = carbonModifiers(flags)
            let functionKeys: Set<UInt32> = [96, 97, 98, 99, 100, 101, 103, 109, 111, 118, 120, 122]
            guard keyCode <= 127, modifiers != 0 || functionKeys.contains(keyCode) else { return nil }
            return .object([
                "key": .number(.int(Int64(keyCode))),
                "modifiers": .number(.int(Int64(modifiers)))
            ])
        }
    }

    /// 碳键码修饰位（cmdKey 256 / shiftKey 512 / optionKey 2048 / controlKey 4096）。
    private func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var value: UInt32 = 0
        if flags.contains(.command) { value |= 256 }
        if flags.contains(.shift) { value |= 512 }
        if flags.contains(.option) { value |= 2048 }
        if flags.contains(.control) { value |= 4096 }
        return value
    }

    /// CGEventFlags 原值（maskCommand 1<<20 等，与插件 InputChord 口径一致）。
    private func cgModifiers(_ flags: NSEvent.ModifierFlags) -> UInt64 {
        var value: UInt64 = 0
        if flags.contains(.command) { value |= 1 << 20 }
        if flags.contains(.shift) { value |= 1 << 17 }
        if flags.contains(.control) { value |= 1 << 18 }
        if flags.contains(.option) { value |= 1 << 19 }
        if flags.contains(.function) { value |= 1 << 23 }
        return value
    }

    // MARK: 展示标签（编辑器内已保存值）

    static func label(for kind: String, value: JSONValue) -> String {
        switch kind {
        case "keySpec":
            if case .string(let spec) = value { return spec.uppercased() }
            return ""
        case "inputChord":
            guard case .object(let object) = value,
                  case .object(let keyObject)? = object["key"],
                  case .number(let code)? = keyObject["code"],
                  let codeValue = code.intValue else { return "" }
            let type = if case .string(let t)? = keyObject["type"] { t } else { "keyboard" }
            let mods: UInt64 = if case .number(let m)? = object["modifiers"] { UInt64(clamping: m.intValue ?? 0) } else { 0 }
            var symbols = ""
            if mods & (1 << 18) != 0 { symbols += "⌃" }
            if mods & (1 << 19) != 0 { symbols += "⌥" }
            if mods & (1 << 17) != 0 { symbols += "⇧" }
            if mods & (1 << 20) != 0 { symbols += "⌘" }
            if mods & (1 << 23) != 0 { symbols += "Fn " }
            if type == "mouse" { return symbols + "鼠标键 \(Int(codeValue) + 1)" }
            return symbols + keyName(UInt32(codeValue))
        default:
            guard case .object(let object) = value,
                  case .number(let keyNumber)? = object["key"],
                  let keyCode = keyNumber.intValue else { return "" }
            let mods: UInt32 = if case .number(let m)? = object["modifiers"] { UInt32(clamping: m.intValue ?? 0) } else { 0 }
            var symbols = ""
            if mods & 4096 != 0 { symbols += "⌃" }
            if mods & 2048 != 0 { symbols += "⌥" }
            if mods & 512 != 0 { symbols += "⇧" }
            if mods & 256 != 0 { symbols += "⌘" }
            return symbols + keyName(UInt32(keyCode))
        }
    }

    private static func keyName(_ keyCode: UInt32) -> String {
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
        return labels[keyCode] ?? "键码 \(keyCode)"
    }

    /// keySpec 键名表（与语音插件 KeyCodes 表逆向一致；不支持的键返回 nil）。
    private static func keySpec(keyCode: UInt32, flags: NSEvent.ModifierFlags) -> String? {
        let names: [UInt32: String] = [
            0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v",
            11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t",
            18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 25: "9", 26: "7",
            28: "8", 29: "0", 31: "o", 32: "u", 34: "i", 35: "p", 36: "enter",
            37: "l", 38: "j", 40: "k", 45: "n", 46: "m", 48: "tab", 49: "space",
            51: "backspace", 53: "escape",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6",
            98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12"
        ]
        guard let name = names[keyCode] else { return nil }
        var parts: [String] = []
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.option) { parts.append("alt") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.command) { parts.append("cmd") }
        if flags.contains(.function) { parts.append("fn") }
        parts.append(name)
        return parts.joined(separator: "+")
    }
}
