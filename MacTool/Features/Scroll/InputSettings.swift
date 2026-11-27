import AppKit
import Observation

struct WheelTuning: Codable, Equatable {
    var smooth = true
    var reverse = false
    var reverseVertical = true
    var reverseHorizontal = false
    var smoothVertical = true
    var smoothHorizontal = true
    var smoothContinuous = false
    var minimumStep = 34.0
    var gain = 2.7
    var duration = 0.25
    var accelerate: InputKey? = .keyboard(58)
    var horizontal: InputKey? = .keyboard(56)
    var bypass: InputKey? = .keyboard(55)

    init() {}

    init(previous: [String: Any]) {
        smooth = previous["smooth"] as? Bool ?? smooth
        reverse = previous["reverse"] as? Bool ?? reverse
        reverseVertical = previous["reverseVertical"] as? Bool ?? reverseVertical
        reverseHorizontal = previous["reverseHorizontal"] as? Bool ?? reverseHorizontal
        smoothVertical = previous["smoothVertical"] as? Bool ?? smoothVertical
        smoothHorizontal = previous["smoothHorizontal"] as? Bool ?? smoothHorizontal
        smoothContinuous = previous["smoothSimTrackpad"] as? Bool ?? smoothContinuous
        minimumStep = min(100, max(0, previous["step"] as? Double ?? minimumStep))
        gain = min(10, max(1, previous["speed"] as? Double ?? gain))
        duration = min(0.8, max(0.05, (previous["duration"] as? Double ?? 4.35) / 17.4))
        if previous["optionsExist"] as? Bool == true {
            accelerate = InputKey.previous(previous["dash"])
            horizontal = InputKey.previous(previous["toggle"])
            bypass = InputKey.previous(previous["block"])
        } else {
            if previous["dash"] != nil { accelerate = InputKey.previous(previous["dash"]) }
            if previous["toggle"] != nil { horizontal = InputKey.previous(previous["toggle"]) }
            if previous["block"] != nil { bypass = InputKey.previous(previous["block"]) }
        }
    }
}

struct InputKey: Codable, Hashable {
    enum Kind: String, Codable { case keyboard, mouse }
    var kind: Kind
    var code: UInt16

    static func keyboard(_ code: UInt16) -> Self { Self(kind: .keyboard, code: code) }

    static func previous(_ value: Any?) -> Self? {
        if let data = value as? Data { return try? JSONDecoder().decode(Self.self, from: data) }
        if let raw = value as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: raw) {
            return try? JSONDecoder().decode(Self.self, from: data)
        }
        return nil
    }

    private enum CodingKeys: String, CodingKey { case kind = "type", code }

    static let modifiers: [UInt16: CGEventFlags] = [
        54: .maskCommand, 55: .maskCommand, 56: .maskShift, 60: .maskShift,
        58: .maskAlternate, 61: .maskAlternate, 59: .maskControl, 62: .maskControl,
        63: .maskSecondaryFn
    ]

    var label: String {
        if kind == .mouse { return "鼠标键 \(Int(code) + 1)" }
        let names: [UInt16: String] = [
            54: "右 Command", 55: "左 Command", 56: "左 Shift", 60: "右 Shift",
            58: "左 Option", 61: "右 Option", 59: "左 Control", 62: "右 Control",
            63: "Fn", 36: "Return", 48: "Tab", 49: "Space", 53: "Esc",
            123: "←", 124: "→", 125: "↓", 126: "↑"
        ]
        return names[code] ?? "键码 \(code)"
    }
}

struct InputChord: Codable, Hashable {
    var key: InputKey
    var modifiers: UInt64 = 0

    static let usedModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]

    var label: String {
        let flags = CGEventFlags(rawValue: modifiers)
        let labels: [(CGEventFlags, String)] = [
            (.maskControl, "⌃"), (.maskAlternate, "⌥"), (.maskShift, "⇧"),
            (.maskCommand, "⌘"), (.maskSecondaryFn, "Fn ")
        ]
        return labels.compactMap { flags.contains($0.0) ? $0.1 : nil }.joined() + key.label
    }
}

enum InputAction: String, Codable, CaseIterable, Identifiable {
    case copy, paste, cut, undo, redo, selectAll, close, newTab, nextTab, previousTab
    case appSwitcher, spotlight, lockScreen, screenshot, screenshotSelection
    case back, forward, leftClick, rightClick, middleClick, shortcut, open, script
    case speed, horizontal, disableSmoothing

    var id: Self { self }

    var label: String {
        switch self {
        case .copy: "复制"
        case .paste: "粘贴"
        case .cut: "剪切"
        case .undo: "撤销"
        case .redo: "重做"
        case .selectAll: "全选"
        case .close: "关闭窗口或标签"
        case .newTab: "新建标签"
        case .nextTab: "下一个标签"
        case .previousTab: "上一个标签"
        case .appSwitcher: "切换应用"
        case .spotlight: "聚焦搜索"
        case .lockScreen: "锁定屏幕"
        case .screenshot: "系统截屏"
        case .screenshotSelection: "系统选区截屏"
        case .back: "后退"
        case .forward: "前进"
        case .leftClick: "左键单击"
        case .rightClick: "右键单击"
        case .middleClick: "中键单击"
        case .shortcut: "自定义快捷键"
        case .open: "打开应用或文件"
        case .script: "运行可执行脚本"
        case .speed: "按住时加速滚动"
        case .horizontal: "按住时横向滚动"
        case .disableSmoothing: "按住时暂停平滑"
        }
    }

    var keyboardShortcut: InputChord? {
        let pair: (UInt16, CGEventFlags)
        switch self {
        case .copy: pair = (8, .maskCommand)
        case .paste: pair = (9, .maskCommand)
        case .cut: pair = (7, .maskCommand)
        case .undo: pair = (6, .maskCommand)
        case .redo: pair = (6, [.maskCommand, .maskShift])
        case .selectAll: pair = (0, .maskCommand)
        case .close: pair = (13, .maskCommand)
        case .newTab: pair = (17, .maskCommand)
        case .nextTab: pair = (124, [.maskCommand, .maskShift])
        case .previousTab: pair = (123, [.maskCommand, .maskShift])
        case .appSwitcher: pair = (48, .maskCommand)
        case .spotlight: pair = (49, .maskCommand)
        case .lockScreen: pair = (12, [.maskCommand, .maskControl])
        case .screenshot: pair = (20, [.maskCommand, .maskShift])
        case .screenshotSelection: pair = (21, [.maskCommand, .maskShift])
        case .back: pair = (33, .maskCommand)
        case .forward: pair = (30, .maskCommand)
        default: return nil
        }
        return InputChord(key: .keyboard(pair.0), modifiers: pair.1.rawValue)
    }

    var heldScrollControl: Bool { self == .speed || self == .horizontal || self == .disableSmoothing }
}

struct InputRule: Identifiable, Codable, Equatable {
    var id = UUID()
    var trigger: InputChord?
    var action = InputAction.back
    var output: InputChord?
    var path = ""
    var arguments: [String] = []
    var enabled = true
}

struct InputProfile: Identifiable, Codable, Equatable {
    var id: String { path }
    var path: String
    var name: String
    var inherits = true
    var wheel = WheelTuning()
    var rules: [InputRule]? = nil

    func matches(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        return app.bundleURL?.path == path || app.executableURL?.path == path
    }
}

@MainActor
@Observable
final class InputSettings {
    private static let storageKey = "mactool.input.configuration"
    private let defaults: UserDefaults

    struct Configuration: Codable, Equatable {
        var wheel = WheelTuning()
        var allowlist = false
        var profiles: [InputProfile] = []
        var rules: [InputRule] = []
        var unsupportedRules = 0
    }

    var configuration: Configuration {
        didSet {
            guard persistent, configuration != oldValue,
                  let data = try? JSONEncoder().encode(configuration) else { return }
            defaults.set(data, forKey: Self.storageKey)
        }
    }
    private let persistent: Bool

    init(defaults: UserDefaults = .standard, persistent: Bool = true) {
        self.defaults = defaults
        self.persistent = persistent
        if !persistent {
            configuration = Configuration()
        } else if let data = defaults.data(forKey: Self.storageKey),
                  let existing = try? JSONDecoder().decode(Configuration.self, from: data) {
            configuration = existing
        } else {
            configuration = Self.importSavedSettings(defaults)
            if let data = try? JSONEncoder().encode(configuration) {
                defaults.set(data, forKey: Self.storageKey)
            }
        }
    }

    func addProfile(_ url: URL) {
        let path = url.standardizedFileURL.path
        guard !configuration.profiles.contains(where: { $0.path == path }) else { return }
        configuration.profiles.append(InputProfile(path: path, name: url.deletingPathExtension().lastPathComponent, wheel: configuration.wheel))
    }

    private static func importSavedSettings(_ defaults: UserDefaults) -> Configuration {
        let raw = defaults.dictionaryRepresentation()
        var result = Configuration(wheel: WheelTuning(previous: raw), allowlist: raw["allowlist"] as? Bool ?? false)
        result.rules = decodeRules(json(from: raw["buttonBindings"]), unsupported: &result.unsupportedRules)
        let appEntries = json(from: raw["applications"]) as? [[String: Any]] ?? []
        for app in appEntries {
            guard let path = app["path"] as? String, !path.isEmpty else { continue }
            let fallback = URL(filePath: path).deletingPathExtension().lastPathComponent
            let importedName = app["displayName"] as? String ?? ""
            var profile = InputProfile(path: path, name: importedName.isEmpty ? fallback : importedName)
            profile.inherits = app["inherit"] as? Bool ?? true
            profile.wheel = WheelTuning(previous: app["scroll"] as? [String: Any] ?? [:])
            if let buttons = app["buttons"] as? [String: Any] {
                profile.rules = decodeRules(json(from: buttons["bindings"]), unsupported: &result.unsupportedRules)
            }
            result.profiles.append(profile)
        }
        return result
    }

    private static func json(from value: Any?) -> Any? {
        if let bytes = value as? Data { return try? JSONSerialization.jsonObject(with: bytes) }
        return value
    }

    private static func decodeRules(_ value: Any?, unsupported: inout Int) -> [InputRule] {
        guard let entries = value as? [[String: Any]] else { return [] }
        var output: [InputRule] = []
        for entry in entries {
            guard let rule = importRule(entry) else { unsupported += 1; continue }
            output.append(rule)
        }
        return output
    }

    private static func importRule(_ entry: [String: Any]) -> InputRule? {
        guard let trigger = entry["triggerEvent"] as? [String: Any], trigger["deviceFilter"] == nil || trigger["deviceFilter"] is NSNull,
              let key = InputKey.previous(trigger), let action = entry["systemShortcutName"] as? String else { return nil }
        let modifiers = (trigger["modifiers"] as? NSNumber)?.uint64Value ?? 0
        var rule = InputRule(trigger: InputChord(key: key, modifiers: modifiers & InputChord.usedModifiers.rawValue))
        rule.enabled = entry["isEnabled"] as? Bool ?? true

        if action.hasPrefix("custom::") {
            let fields = action.dropFirst("custom::".count).split(separator: ":")
            guard let codeString = fields.dropLast().last, let code = UInt16(codeString),
                  let flagsString = fields.last, let flags = UInt64(flagsString) else { return nil }
            rule.action = .shortcut
            rule.output = InputChord(key: .init(kind: fields.first == "mouse" ? .mouse : .keyboard, code: code), modifiers: flags)
        } else if action == "openTarget", let target = entry["openTarget"] as? [String: Any], let path = target["path"] as? String {
            rule.action = target["kind"] as? String == "script" ? .script : .open
            rule.path = path
            if let arguments = target["arguments"] as? [String] { rule.arguments = arguments }
            // String-form arguments are retained in the original preferences for manual review.
            if let arguments = target["arguments"] as? String, !arguments.isEmpty { return nil }
        } else {
            let aliases: [String: InputAction] = [
                "mouseBackClick": .back, "mouseForwardClick": .forward, "mouseLeftClick": .leftClick,
                "mouseRightClick": .rightClick, "mouseMiddleClick": .middleClick, "scrollDash": .speed,
                "scrollToggle": .horizontal, "scrollBlock": .disableSmoothing
            ]
            guard let mapped = InputAction(rawValue: action) ?? aliases[action] else { return nil }
            rule.action = mapped
        }
        return rule
    }
}
