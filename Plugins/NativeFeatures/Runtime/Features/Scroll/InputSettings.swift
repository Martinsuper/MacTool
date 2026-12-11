#if MACTOOL_FEATURE_SCROLL || MACTOOL_UI_TEST_HOST
import AppKit
import Observation

struct WheelTuning: Codable, Equatable {
    var smooth = true
    var reverse = false
    var gain = 2.7

    // 两个方向共用固定平滑参数；旧配置里的独立调节项解码时自动忽略。
    static let minimumStep = 34.0
    static let duration = 0.25
}

struct InputKey: Codable, Hashable {
    enum Kind: String, Codable { case keyboard, mouse }
    var kind: Kind
    var code: UInt16

    static func keyboard(_ code: UInt16) -> Self { Self(kind: .keyboard, code: code) }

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

@MainActor
@Observable
final class InputSettings {
    private static let storageKey = "mactool.input.configuration"
    private let defaults: UserDefaults

    struct Configuration: Codable, Equatable {
        var wheel = WheelTuning()
        var rules: [InputRule] = []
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
        if persistent,
           let data = defaults.data(forKey: Self.storageKey),
           let existing = try? JSONDecoder().decode(Configuration.self, from: data) {
            configuration = existing
        } else {
            configuration = Configuration()
        }
    }
}

#endif
