//  ScreenshotController.swift
//  MacTool
//
//  截图功能：全局快捷键唤起全屏选区 Overlay，支持窗口悬停磁吸与拖拽选区。
//  选区/窗口捕获层改编自 capcap (https://github.com/realskyrin/capcap)，
//  Copyright (c) 2026 realskyrin — MIT License。
//  完成后图片自动复制进系统剪贴板（随之进入剪贴板历史），可另存 PNG 到桌面。

import AppKit
import Carbon

extension GlobalHotkeys.Name {
    /// 截图全局快捷键(⇧⌃⌥⌘S)。可在设置中重新录制。
    static let screenshotCapture = Self(
        "screenshot.capture",
        initial: .init(key: UInt32(kVK_ANSI_S), modifiers: [.shift, .control, .option, .command])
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

@MainActor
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
    private var finderUploadController: FinderUploadWindowController?
    private var hasPrewarmed = false
    private var screenChangeObserver: NSObjectProtocol?

    func boot() {
        ScreenshotController.shared = self
        guard AppRuntime.shouldRunAppStartupSideEffects else { return }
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
        GlobalHotkeys.shared.disable(.screenshotCapture)
        if let observer = screenChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            screenChangeObserver = nil
        }
        activeOverlay?.cancel()
        activeOverlay = nil
        ColorPickerRunner.shared.cancel()
        finderUploadController?.close()
        finderUploadController = nil
    }

    func openSettings() {
        UnifiedSettings.shared.showPane(.screenshotGeneral)
    }

    private func registerCaptureHotkey() {
        GlobalHotkeys.shared.onKeyDown(for: .screenshotCapture) { [weak self] in
            self?.beginCapture()
        }
        GlobalHotkeys.shared.enable(.screenshotCapture)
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
        // 展示用户当前录制的截图快捷键。
        if let shortcut = GlobalHotkeys.shared.shortcut(for: .screenshotCapture) {
            title += " (\(shortcut.label))"
        }
        let item = NSMenuItem(
            title: title,
            action: #selector(beginCapture),
            keyEquivalent: ""
        )
        item.target = self
        return [item,
            menu("编辑剪贴板图片…", #selector(editClipboardImage)),
            menu("钉住 Finder 图片…", #selector(pinFinderImages)),
            menu("上传 Finder 文件…", #selector(uploadFinderFiles)),
            menu("屏幕取色…", #selector(pickColor))
        ]
    }

    // MARK: - Capture session

    @objc func beginCapture() {
        guard isEnabled else { return }
        AppPermissions.shared.refresh()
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

    func applicationWillTerminate() { stop() }

    private func menu(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func editClipboardImage() {
        guard let image = ClipboardImageSource.currentImage(),
              let bitmap = image.cgImagePreservingBacking() else {
            ScreenshotToast.show(message: "剪贴板中没有可编辑的图片")
            return
        }
        openEditor(bitmap)
    }

    @objc private func pinFinderImages() { PinLauncher.pinSelectedImagesIfAvailable() }
    @objc private func uploadFinderFiles() {
        let files = FinderSelection.currentFileURLs()
        guard !files.isEmpty else {
            ScreenshotToast.show(message: "请先在 Finder 中选择要上传的文件")
            return
        }
        let controller = FinderUploadWindowController(fileURLs: files) { [weak self] in
            self?.finderUploadController = nil
        }
        finderUploadController = controller
        controller.show()
    }
    @objc private func pickColor() { ColorPickerRunner.shared.run() }

    func openEditor(_ image: CGImage) {
        activeOverlay?.cancel()
        let controller = OverlayWindowController(
            presetImage: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        ) { [weak self] finalImage in
            self?.activeOverlay = nil
            if let finalImage { self?.deliver(finalImage) }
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
