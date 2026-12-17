import AppKit

/// 标准主菜单（应用菜单 + Edit 菜单）安装。
///
/// 纯 AppKit 主循环（无 SwiftUI App 场景、未设 mainMenu）下，主菜单缺失
/// 会导致 Cmd+A/C/V/X 等标准编辑快捷键无人派发：托管的 SwiftUI 文本框
/// 只能键入字符、无法粘贴。本助手补齐与标准应用一致的菜单结构，菜单项
/// action 为 nil，走第一响应者链，故无需各目标自行实现。
@MainActor
public enum StandardEditMenu {
    /// 安装标准主菜单；已有主菜单时不重复安装。
    public static func install(appName: String? = nil) {
        guard NSApplication.shared.mainMenu == nil else { return }
        let name = appName
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "MacTool"
        let mainMenu = NSMenu()

        let appMenu = NSMenu(title: name)
        appMenu.addItem(withTitle: String(localized: "About"),
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Quit"),
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        let appMenuItem = NSMenuItem(title: name, action: nil, keyEquivalent: "")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenu = NSMenu(title: String(localized: "Edit"))
        editMenu.addItem(item(title: "Undo", action: "undo:", keyEquivalent: "z"))
        editMenu.addItem(item(title: "Redo", action: "redo:", keyEquivalent: "Z"))
        editMenu.addItem(.separator())
        editMenu.addItem(item(title: "Cut", action: "cut:", keyEquivalent: "x"))
        editMenu.addItem(item(title: "Copy", action: "copy:", keyEquivalent: "c"))
        editMenu.addItem(item(title: "Paste", action: "paste:", keyEquivalent: "v"))
        let pasteMatchStyle = item(title: "Paste and Match Style",
                                   action: "pasteAndMatchStyle:", keyEquivalent: "v")
        pasteMatchStyle.keyEquivalentModifierMask = [.command, .option, .shift]
        editMenu.addItem(pasteMatchStyle)
        editMenu.addItem(item(title: "Delete", action: "delete:", keyEquivalent: "\u{7f}"))
        editMenu.addItem(.separator())
        editMenu.addItem(item(title: "Select All", action: "selectAll:", keyEquivalent: "a"))
        let editMenuItem = NSMenuItem(title: String(localized: "Edit"), action: nil, keyEquivalent: "")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApplication.shared.mainMenu = mainMenu
    }

    private static func item(title: String, action: String, keyEquivalent: String) -> NSMenuItem {
        NSMenuItem(title: String(localized: String.LocalizationValue(title)),
                   action: NSSelectorFromString(action),
                   keyEquivalent: keyEquivalent)
    }
}
