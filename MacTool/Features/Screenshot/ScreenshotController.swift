//  ScreenshotController.swift
//  MacTool
//
//  截图功能：全局快捷键唤起全屏选区 Overlay，支持窗口悬停磁吸与拖拽选区。
//  选区/窗口捕获层改编自 capcap (https://github.com/realskyrin/capcap)，
//  Copyright (c) 2026 realskyrin — MIT License。
//  完成后图片自动复制进系统剪贴板（随之进入剪贴板历史），可另存 PNG 到桌面。

import AppKit
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// 截图全局快捷键(⇧⌃⌥⌘S)。可在设置中重新录制。
    static let screenshotCapture = Self(
        "screenshot.capture",
        default: .init(.s, modifiers: [.shift, .control, .option, .command])
    )
}

/// 截图功能的用户级设置项，存于 UserDefaults。
enum ScreenshotSettings {
    static var savePNGToDesktop: Bool {
        get {
            if UserDefaults.standard.object(forKey: "screenshot.savePNGToDesktop") == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: "screenshot.savePNGToDesktop")
        }
        set { UserDefaults.standard.set(newValue, forKey: "screenshot.savePNGToDesktop") }
    }
}

final class ScreenshotController: NSObject, Feature {
    static private(set) var shared: ScreenshotController?

    let id: FeatureID = .screenshot
    let title = NSLocalizedString("feature_screenshot", value: "Screenshot", comment: "")
    var hasSettings: Bool { true }

    var isEnabled: Bool {
        get { FeatureFlags.isEnabled(.screenshot) }
        set { FeatureFlags.setEnabled(.screenshot, newValue) }
    }

    private let snapshotProvider = ScreenSnapshotProvider()
    private var activeOverlay: OverlayWindowController?
    private var hasPrewarmed = false
    private var screenChangeObserver: NSObjectProtocol?

    func boot() {
        ScreenshotController.shared = self
        if isEnabled {
            start()
        }
    }

    func start() {
        registerCaptureHotkey()
        observeScreenParameterChanges()
        prewarmIfNeeded()
    }

    func stop() {
        KeyboardShortcuts.disable(.screenshotCapture)
        if let observer = screenChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            screenChangeObserver = nil
        }
        activeOverlay?.cancel()
        activeOverlay = nil
    }

    func openSettings() {
        UnifiedSettings.shared.showScreenshot()
    }

    private func registerCaptureHotkey() {
        KeyboardShortcuts.onKeyDown(for: .screenshotCapture) { [weak self] in
            self?.beginCapture()
        }
    }

    /// 冻结桌面快照与 Overlay 面板池都支持预热；权限未授予时不预热。
    func prewarmIfNeeded() {
        guard isEnabled, AppPermissions.shared.screenRecording, !hasPrewarmed else { return }
        hasPrewarmed = true
        snapshotProvider.prewarm()
        OverlayWindowController.prewarmPresentationSurfaces()
    }

    /// 屏幕 hot-plug 后：Overlay 面板池可能产生新的窗口号，SCShareableContent
    /// 缓存也随之过期，需要失效并重建（对齐 capcap 的 didChangeScreenParameters
    /// 处理）。进行中的选区会话直接取消。
    private func observeScreenParameterChanges() {
        guard screenChangeObserver == nil else { return }
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isEnabled else { return }
            self.activeOverlay?.cancel()
            self.activeOverlay = nil
            self.hasPrewarmed = false
            let displayIDs = Set(NSScreen.screens.compactMap {
                $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            })
            self.snapshotProvider.invalidateAndPrewarm(displayIDs: displayIDs)
            OverlayPanelPool.shared.invalidateAndPrewarm(screens: NSScreen.screens)
            self.hasPrewarmed = true
        }
    }

    func menuActions() -> [NSMenuItem] {
        var title = NSLocalizedString("menu_take_screenshot", value: "Take Screenshot", comment: "")
        // 顺带展示当前录制的截图快捷键。KeyboardShortcuts 的 keyEquivalent 是
        // internal,改用公开的 description(如 "⇧⌃⌥⌘S")拼进标题。
        if let shortcut = KeyboardShortcuts.getShortcut(for: .screenshotCapture), shortcut.key != nil {
            title += " (\(shortcut.description))"
        }
        let item = NSMenuItem(
            title: title,
            action: #selector(beginCapture),
            keyEquivalent: ""
        )
        item.target = self
        return [item]
    }

    // MARK: - Capture session

    @objc func beginCapture() {
        guard isEnabled else { return }
        guard AppPermissions.shared.screenRecording else {
            // 未授权：引导到权限中心，而不是静默失败。
            AppPermissions.shared.requestScreenRecording()
            return
        }
        prewarmIfNeeded()

        if let existing = activeOverlay {
            existing.cancel()
            activeOverlay = nil
        }

        let controller = OverlayWindowController(snapshotProvider: snapshotProvider) { [weak self] image in
            self?.activeOverlay = nil
            guard let image else { return }
            self?.deliver(image)
        }
        activeOverlay = controller
        controller.activate()
    }

    /// 复制进剪贴板（剪贴板历史自动捕获），按设置另存 PNG。
    private func deliver(_ image: NSImage) {
        copyToClipboard(image)

        if ScreenshotSettings.savePNGToDesktop {
            savePNGToDesktop(image)
        }
    }

    private func copyToClipboard(_ image: NSImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let pngData = image.pngDataPreservingBacking() {
            pasteboard.setData(pngData, forType: .png)
        }
        if let tiffData = image.bitmapImageRepPreservingBacking()?.tiffRepresentation {
            pasteboard.setData(tiffData, forType: .tiff)
        }
    }

    private func savePNGToDesktop(_ image: NSImage) {
        guard let pngData = image.pngDataPreservingBacking() else { return }
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        guard let desktop else { return }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let fileName = "MacTool Screenshot \(formatter.string(from: Date())).png"
        let fileURL = desktop.appendingPathComponent(fileName)

        do {
            try pngData.write(to: fileURL)
        } catch {
            NSLog("MacTool screenshot save failed: \(error.localizedDescription)")
        }
    }
}
