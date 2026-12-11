#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
import AppKit
import os

/// Shared source of truth for the selectable annotation font families.
///
/// Both the editor's text sub-toolbar and the settings window read their list
/// from here so the two surfaces can never drift apart. The family list and the
/// rendered menu titles are built lazily and cached, because
/// `availableFontFamilies` plus one `NSFont` per family is expensive enough to
/// be felt when a HUD menu is opened.
enum FontCatalog {
    /// Point size used to render the font-preview menu titles.
    private static let previewPointSize: CGFloat = 13

    /// 缓存状态以公平锁保护：字体列表可能被编辑器与设置页在不同调用栈读取。
    /// NSAttributedString 非 Sendable；富文本标题不可变，盒子仅为跨隔离传递。
    private struct AttributedBox: @unchecked Sendable {
        let value: NSAttributedString
    }

    private struct CacheState {
        var families: [String]?
        var installed: Set<String>?
        var titles: [String: AttributedBox] = [:]
    }

    private static let cacheLock = OSAllocatedUnfairLock<CacheState>(initialState: CacheState())

    /// Installed font families, hidden (dot-prefixed) system faces removed and
    /// sorted by their localized display name.
    static var families: [String] {
        cacheLock.withLock { state in
            if let cached = state.families { return cached }
            let list = NSFontManager.shared.availableFontFamilies
                .filter { !$0.hasPrefix(".") }
                .sorted { displayName(for: $0).localizedStandardCompare(displayName(for: $1)) == .orderedAscending }
            state.families = list
            state.installed = Set(list)
            return list
        }
    }

    static func isInstalled(_ family: String) -> Bool {
        _ = families
        return cacheLock.withLock { $0.installed?.contains(family) ?? false }
    }

    /// Localized family name, e.g. "PingFang SC" -> "苹方-简" in Chinese.
    static func displayName(for family: String) -> String {
        NSFontManager.shared.localizedName(forFamily: family, face: nil)
    }

    /// Title for the currently selected family. An unknown or uninstalled
    /// family falls back to the system-default label, matching the font
    /// resolution in `TextAnnotation.font(named:size:)`.
    static func title(for family: String?) -> String {
        guard let family, isInstalled(family) else { return L10n.textFontSystemDefault }
        return displayName(for: family)
    }

    /// Menu title rendered in the family's own face so the list previews itself.
    static func previewTitle(for family: String) -> NSAttributedString {
        if let cached = cacheLock.withLock({ $0.titles[family] }) { return cached.value }
        let name = displayName(for: family)
        let font = TextAnnotation.font(named: family, size: previewPointSize)
        let attributed = NSAttributedString(
            string: name,
            attributes: [.font: font]
        )
        let box = AttributedBox(value: attributed)
        cacheLock.withLock { $0.titles[family] = box }
        return attributed
    }

    /// Drops the caches so a newly installed or removed family is picked up.
    static func invalidate() {
        cacheLock.withLock { state in
            state.families = nil
            state.installed = nil
            state.titles.removeAll()
        }
    }
}

#endif
