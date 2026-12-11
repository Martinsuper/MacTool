#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
import AppKit

/// `shared` 为全局单例，活跃采样器引用以公平锁保护（调用方均在主线程，
/// 锁仅用于满足 Swift 6 并发检查并防止多入口竞态）。
final class ColorPickerRunner: @unchecked Sendable {
    static let shared = ColorPickerRunner()

    private let activeSamplerLock = NSLock()
    private var activeColorSampler: NSColorSampler?

    var isActive: Bool { activeSamplerLock.lock(); defer { activeSamplerLock.unlock() }; return activeColorSampler != nil }

    private init() {}

    func cancel() {
        activeSamplerLock.lock()
        let wasActive = activeColorSampler != nil
        activeColorSampler = nil
        activeSamplerLock.unlock()
        guard wasActive else { return }
        Self.postEscapeKeyEvent()
    }

    @discardableResult
    func run(
        on screen: NSScreen? = nil,
        onPicked: ((NSColor, String) -> Void)? = nil,
        onFinished: (() -> Void)? = nil
    ) -> Bool {
        // NSScreen 非 Sendable：以盒子跨入采样回调（回调在主运行循环触发）。
        struct ScreenBox: @unchecked Sendable { let screen: NSScreen? }
        let screenBox = ScreenBox(screen: screen)
        let sampler = NSColorSampler()
        activeSamplerLock.lock()
        let becameActive = activeColorSampler == nil
        if becameActive { activeColorSampler = sampler }
        activeSamplerLock.unlock()
        guard becameActive else { return false }
        sampler.show { [weak self, weak sampler] picked in
            guard let self, let sampler else { return }
            activeSamplerLock.lock()
            let isCurrent = activeColorSampler === sampler
            if isCurrent { activeColorSampler = nil }
            activeSamplerLock.unlock()
            guard isCurrent else { return }
            guard let picked else {
                onFinished?()
                return
            }

            let result = Self.pickResult(from: picked)
            ClipboardManager.copyColorToClipboard(hex: result.hex)

            if SCDefaults.historyCacheEnabled {
                () // capcap 截图历史库未移植
                SCDefaults.lastPickedColorHex = result.hex
            }

            onPicked?(result.color, result.hex)
            ScreenshotToast.show(message: L10n.colorCopied(result.hex), on: screenBox.screen ?? Self.currentScreen())
            onFinished?()
        }
        return true
    }

    private static func pickResult(from color: NSColor) -> (color: NSColor, hex: String) {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let r = Int(round(max(0, min(1, rgb.redComponent)) * 255))
        let g = Int(round(max(0, min(1, rgb.greenComponent)) * 255))
        let b = Int(round(max(0, min(1, rgb.blueComponent)) * 255))
        let swatchColor = NSColor(
            srgbRed: CGFloat(r) / 255.0,
            green: CGFloat(g) / 255.0,
            blue: CGFloat(b) / 255.0,
            alpha: 1.0
        )
        return (swatchColor, String(format: "#%02X%02X%02X", r, g, b))
    }

    private static func currentScreen() -> NSScreen? {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
    }

    private static func postEscapeKeyEvent() {
        let source = CGEventSource(stateID: .hidSystemState)
        let escapeKeyCode = CGKeyCode(53)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: escapeKeyCode, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: escapeKeyCode, keyDown: false)
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
}

#endif
