//  LauncherShortcutMigration.swift
//  MacTool
//  一次性数据迁移:把 Thor 时代存于 apps.json 的启动热键(形如 "alt+cmd+1"
//  的字符串)转换为 KeyboardShortcuts 的具名存储。迁移后 apps.json 只保留
//  应用 URL/名称/顺序,快捷键由 KeyboardShortcuts 自行持久化。
//  用 UserDefaults 标志位 "launcher.shortcutMigratedV2" 保证只跑一次。

import AppKit
import KeyboardShortcuts

enum LauncherShortcutMigration {
    private static let migratedFlagKey = "launcher.shortcutMigratedV2"

    /// Carbon 虚拟键码(kVK_*)。Thor 的快捷键字符串用这些 token 表示主键,
    /// 与旧 AppModel 的 keycodeMap 对应。仅列出可被 Thor 记录的键。
    private static let keycodeMap: [String: Int] = [
        // 字母
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05,
        "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C,
        "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11, "o": 0x1F,
        "u": 0x20, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "k": 0x28,
        "n": 0x2D, "m": 0x2E,
        // 主键盘数字
        "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "5": 0x17, "6": 0x16,
        "7": 0x1A, "8": 0x1C, "9": 0x19, "0": 0x1D,
        // 符号
        "=": 0x18, "-": 0x1B, "]": 0x1E, "[": 0x21, "'": 0x27, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, ".": 0x2F, "`": 0x32,
        // 功能与特殊键
        "return": 0x24, "enter": 0x24, "tab": 0x30, "space": 0x31,
        "delete": 0x33, "backspace": 0x33, "esc": 0x35, "escape": 0x35,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60,
        "f6": 0x61, "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6D,
        "f11": 0x67, "f12": 0x6F,
        "home": 0x73, "end": 0x77, "pageup": 0x74, "pagedown": 0x79,
        "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
        // 小键盘
        "num0": 0x52, "num1": 0x53, "num2": 0x54, "num3": 0x55, "num4": 0x56,
        "num5": 0x57, "num6": 0x58, "num7": 0x59, "num8": 0x5B, "num9": 0x5C
    ]

    /// 若尚未迁移,则从 apps.json 读取每个应用的 shortcut 字符串写入 KeyboardShortcuts。
    /// 幂等:标志位置位后直接返回。
    static func migrateIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: migratedFlagKey) else { return }

        let entries = readLegacyEntries()
        var migratedCount = 0

        for entry in entries {
            guard let urlString = entry["appBundleURL"],
                  let bundleURL = URL(string: urlString),
                  let shortcutString = entry["shortcut"],
                  !shortcutString.isEmpty,
                  let shortcut = parse(shortcutString) else {
                continue
            }

            let name = KeyboardShortcuts.Name("launcher.\(bundleURL.absoluteString)")
            // 不覆盖用户在新版里已设置的值。
            if KeyboardShortcuts.getShortcut(for: name) == nil {
                KeyboardShortcuts.setShortcut(shortcut, for: name)
                migratedCount += 1
            }
        }

        UserDefaults.standard.set(true, forKey: migratedFlagKey)
        if #available(macOS 11.0, *) {
            LauncherLog.shortcut.info("Launcher shortcut migration done: \(migratedCount) migrated")
        }
    }

    /// 直接读旧 apps.json(此时 AppModel 已不解析 shortcut 字段,故单独读原始 JSON)。
    private static func readLegacyEntries() -> [[String: String]] {
        let fm = FileManager.default
        guard let appSupport = NSSearchPathForDirectoriesInDomains(
            .applicationSupportDirectory, .userDomainMask, true).first else {
            return []
        }
        let appName = (Bundle.main.infoDictionary?[kCFBundleNameKey as String] as? String) ?? "MacTool"

        // 优先当前 app 名目录(AppsManager 已在启动时把旧 Thor 配置搬来);旧目录作兜底。
        let candidates = [
            appSupport.appendingPathComponent(appName).appendingPathComponent("apps.json"),
            appSupport.appendingPathComponent("Thor").appendingPathComponent("apps.json")
        ]

        for path in candidates where fm.fileExists(atPath: path) {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else {
                continue
            }
            return json
        }
        return []
    }

    /// 解析形如 "alt+cmd+1" / "shift+ctrl+f2" 的字符串。
    /// token 顺序不敏感;必须恰好含一个主键。无法识别则返回 nil(不迁移该项)。
    static func parse(_ string: String) -> KeyboardShortcuts.Shortcut? {
        let tokens = string.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !tokens.isEmpty else { return nil }

        var modifiers: NSEvent.ModifierFlags = []
        var keyCode: Int?

        for token in tokens {
            switch token {
            case "cmd", "command", "⌘": modifiers.insert(.command)
            case "alt", "option", "opt", "⌥": modifiers.insert(.option)
            case "shift", "⇧": modifiers.insert(.shift)
            case "ctrl", "control", "⌃": modifiers.insert(.control)
            default:
                // 非修饰键 token 视为主键;只允许一个。
                guard keyCode == nil, let code = keycodeMap[token] else {
                    return nil
                }
                keyCode = code
            }
        }

        guard let code = keyCode else { return nil }
        return KeyboardShortcuts.Shortcut(KeyboardShortcuts.Key(rawValue: code), modifiers: modifiers)
    }
}
