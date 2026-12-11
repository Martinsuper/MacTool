import Foundation
import AppKit

enum VoiceInputSource: String, Codable, CaseIterable, Identifiable {
    case software
    case inputMethod = "input_method"

    var id: String { rawValue }
    var title: String { self == .software ? "软件自带听写" : "外部输入法" }
    var globalTitle: String { self == .software ? "按软件配置" : "全部用外部输入法" }
}

/// Match bundle identifiers exactly: a browser profile applies to the whole browser.
struct AppShortcut: Codable, Equatable {
    var bundleID: String
    var name: String
    var hotkeyKey: String
    var hotkeyMode: String
    var stopHotkeyKey: String?
    var inputSource: VoiceInputSource = .software

    init(bundleID: String, name: String, hotkeyKey: String, hotkeyMode: String,
         stopHotkeyKey: String? = nil, inputSource: VoiceInputSource = .software) {
        self.bundleID = bundleID; self.name = name
        self.hotkeyKey = hotkeyKey; self.hotkeyMode = hotkeyMode
        self.stopHotkeyKey = stopHotkeyKey; self.inputSource = inputSource
    }

    static func chatGPT(bundleID: String = "com.openai.codex") -> AppShortcut {
        AppShortcut(bundleID: bundleID, name: "ChatGPT", hotkeyKey: "cmd+shift+d",
                    hotkeyMode: "tap", stopHotkeyKey: nil)
    }

    enum CodingKeys: String, CodingKey {
        case bundleID = "bundle_id", name
        case hotkeyKey = "hotkey_key", hotkeyMode = "hotkey_mode"
        case stopHotkeyKey = "stop_hotkey_key"
        case inputSource = "input_source"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try c.decode(String.self, forKey: .bundleID)
        name = try c.decode(String.self, forKey: .name)
        hotkeyKey = try c.decode(String.self, forKey: .hotkeyKey)
        hotkeyMode = try c.decode(String.self, forKey: .hotkeyMode)
        stopHotkeyKey = try c.decodeIfPresent(String.self, forKey: .stopHotkeyKey)
        inputSource = (try? c.decode(VoiceInputSource.self, forKey: .inputSource)) ?? .software
    }

    var description: String {
        let behavior: String
        switch hotkeyMode {
        case "hold": behavior = "按住说话"
        case "start": behavior = "仅触发开始，软件内结束"
        default: behavior = "松开时点击 \((stopHotkeyKey ?? hotkeyKey).uppercased()) 结束"
        }
        return "\(name) · \(hotkeyKey.uppercased()) · \(behavior)"
    }
}

struct ShortcutApplication: Equatable {
    let bundleID: String
    let processID: pid_t

    static func current() -> ShortcutApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleID = app.bundleIdentifier else { return nil }
        return ShortcutApplication(bundleID: bundleID, processID: app.processIdentifier)
    }
}

extension AppConfig {
    func shortcut(for application: ShortcutApplication?) -> AppShortcut {
        if inputSource == .software, let application,
           let profile = appShortcuts.first(where: { $0.bundleID == application.bundleID }),
           profile.inputSource == .software {
            return profile
        }
        return AppShortcut(bundleID: "", name: "外部输入法", hotkeyKey: hotkeyKey,
                           hotkeyMode: hotkeyMode, inputSource: .inputMethod)
    }
}
