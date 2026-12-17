#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import NativeFeatureContracts
import PluginSDK
import SwiftUI
import UniformTypeIdentifiers

extension GlobalHotkeys.Name {
    static let screenshotCapture = Self("screenshot.capture", initial: .init(key: 1, modifiers: [.shift, .control, .option, .command]))
}

@MainActor
final class ScreenshotController: NSObject, Feature, NSMenuItemValidation {
    static private(set) var shared: ScreenshotController?
    private var classicOverlay: OverlayWindowController?
    private let snapshotProvider = ScreenSnapshotProvider()
    let id: FeatureID = .screenshot
    let title = String(localized: "截图")

    var isEnabled: Bool {
        get { FeatureFlags.isEnabled(id) }
        set { FeatureFlags.setEnabled(id, newValue) }
    }

    /// 标量设置同步层（保存到桌面/复制 Markdown/搜索引擎/词典模式，见 SettingsMirrorSync）。
    var settingsSync: SettingsMirrorSync?
    private var overlay: ScreenSelectionOverlay?
    private var captureTask: Task<Void, Never>?
    private var editor: NSWindow?
    private var editorSession: ScreenshotSession?
    private var pinnedWindows: [NSPanel] = []

    func boot() {
        Self.shared = self
        if !AppRuntime.shouldRunAppStartupSideEffects { return }
        GlobalHotkeys.shared.onKeyDown(for: .screenshotCapture) { [weak self] in self?.beginClassicCapture() }
    }

    func start() { GlobalHotkeys.shared.enable(.screenshotCapture) }

    /// 注入宿主设置存储并启动同步（激活时由 NativeFeatureInstance 调用）：
    /// 服务商选择/凭据仍只在插件窗口，本同步只覆盖声明的标量字段（捕获快捷键经 manage 进宿主）。
    func attachSettings(_ access: any SettingsAccess) async {
        EditorImageImportWarmup.warm()
        typealias Field = SettingsMirrorSync.Field
        guard let sync = try? SettingsMirrorSync(
            access: access,
            routeRaw: NativeFeatureCatalog.screenshotSettingsRouteRaw,
            fields: [
                SettingsMirrorSync.defaultsField(shortKey: "saveToDesktop", defaultsKey: "screenshot.savePNGToDesktop", kind: .bool),
                SettingsMirrorSync.defaultsField(shortKey: "copyAsMarkdown", defaultsKey: "uploader.copyAsMarkdown", kind: .bool),
                SettingsMirrorSync.defaultsField(shortKey: "searchEngine", defaultsKey: SearchEngine.defaultsKey, kind: .string),
                Field(
                    shortKey: "dictionaryMode", kind: .bool,
                    isPresent: { UserDefaults.standard.object(forKey: "translation.dictionaryMode") != nil },
                    read: { .bool(SCDefaults.translationDictionaryMode) },
                    write: { if case .bool(let bool) = $0 { SCDefaults.translationDictionaryMode = bool } }
                )
            ],
            pollInterval: 5
        ) else { return }
        settingsSync?.stop()
        settingsSync = sync
        await sync.start()
    }

    func stop() {
        settingsSync?.stop()
        settingsSync = nil
        GlobalHotkeys.shared.disable(.screenshotCapture)
        FinderPinImportCoordinator.shared.cancel(showSummary: false)
        classicOverlay?.cancel()
        classicOverlay = nil
        overlay?.close()
        overlay = nil
        captureTask?.cancel()
        editorSession?.stop()
        editor?.close()
        for panel in pinnedWindows { panel.close() }
        pinnedWindows.removeAll()
    }

    func applicationWillTerminate() { stop() }

    /// 打开设置改指宿主统一页截图 tab（标量走声明式贡献，快捷键/服务配置
    /// 走 manage，见 NativeFeatureCatalog）：生产进程发宿主激活通知；
    /// 测试 harness 是单体宿主、无宿主进程，仍用插件内窗口。
    func openSettings() {
        if HostSettingsBridge.isTestHarness {
            UnifiedSettings.shared.showPane(.screenshotGeneral)
            return
        }
        HostSettingsBridge.openPluginSettings(pluginID: "com.mactool.feature.screenshot")
    }

    /// 缺屏幕录制权限时跳宿主「权限与系统」页（测试 harness 用插件内权限页）。
    private func showScreenRecordingPermissionGuide() {
        if HostSettingsBridge.isTestHarness {
            UnifiedSettings.shared.showPermissions(for: .screenRecording)
            return
        }
        HostSettingsBridge.openPermissions()
    }

    func menuActions() -> [NSMenuItem] {
        let capture = menu("开始截图…", #selector(beginClassicCapture))
        capture.showShortcut(for: .screenshotCapture)
        return [capture]
    }

    func imageToolsMenuItem() -> NSMenuItem {
        let submenu = NSMenu()
        let editor = menu("截图到独立编辑器…", #selector(beginCapture))
        editor.toolTip = "截取屏幕区域后，在独立窗口中编辑"
        submenu.addItem(editor)
        submenu.addItem(menu("编辑剪贴板图片…", #selector(editClipboardImage)))
        submenu.addItem(menu("屏幕取色…", #selector(pickColor)))
        submenu.addItem(.separator())
        let hint = NSMenuItem(title: "先在 Finder 中选中图片或文件", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        submenu.addItem(hint)
        submenu.addItem(menu("钉住所选图片…", #selector(pinFinderImages)))
        submenu.addItem(menu("上传所选文件…", #selector(uploadFinderFiles)))
        submenu.addItem(.separator())
        submenu.addItem(menu("上传历史…", #selector(showUploadHistory)))
        let root = NSMenuItem(title: "图片与文件工具", action: nil, keyEquivalent: "")
        root.submenu = submenu
        return root
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard isEnabled else { return false }
        if menuItem.action == #selector(editClipboardImage) {
            let available = Self.hasClipboardImage(in: .general)
            menuItem.toolTip = available ? "编辑当前剪贴板中的图片" : "剪贴板中暂无可编辑的图片"
            return available
        }
        return true
    }

    static func hasClipboardImage(in pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    private func menu(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc func beginClassicCapture() {
        guard isEnabled else { return }
        AppPermissions.shared.refresh()
        guard AppPermissions.shared.screenRecording else {
            showScreenRecordingPermissionGuide()
            return
        }
        overlay?.close()
        overlay = nil
        captureTask?.cancel()
        editorSession?.stop()
        editor?.close()
        classicOverlay?.cancel()
        let controller = OverlayWindowController(snapshotProvider: snapshotProvider) { [weak self] image in
            self?.classicOverlay = nil
            guard let image else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([image])
        }
        classicOverlay = controller
        controller.activate()
    }

    @objc private func beginCapture() {
        guard isEnabled else { return }
        classicOverlay?.cancel()
        classicOverlay = nil
        AppPermissions.shared.refresh()
        guard AppPermissions.shared.screenRecording else {
            showScreenRecordingPermissionGuide()
            return
        }
        if let overlay {
            overlay.close()
            return
        }
        captureTask?.cancel()
        let priorApplication = NSWorkspace.shared.frontmostApplication
        let selector = ScreenSelectionOverlay { [weak self] chosen in
            guard let self else { return }
            self.overlay = nil
            guard let chosen else { return }
            self.captureTask = Task {
                do {
                    let image = try await ScreenImageSource.capture(chosen)
                    self.openEditor(image, source: chosen, previousApplication: priorApplication)
                } catch is CancellationError {
                } catch {
                    self.present(error)
                }
            }
        }
        overlay = selector
        selector.show()
    }

    @objc private func editClipboardImage() {
        guard let image = NSImage(pasteboard: .general),
              let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            present(CaptureError.missingSource)
            return
        }
        openEditor(bitmap)
    }

    @objc private func pinFinderImages() {
        FinderPinImportCoordinator.shared.start()
    }

    @objc private func uploadFinderFiles() {
        Task {
            do {
                let files = try await SystemFinderSelectionReader().currentFileURLs()
                guard !files.isEmpty else { throw CaptureError.selection }
                showPanel("上传 Finder 文件", content: FinderUploadPanel(files: files))
            } catch {
                present(error)
            }
        }
    }

    @objc private func showUploadHistory() {
        let panel = makePanel("MacTool · 上传历史")
        panel.contentViewController = NSHostingController(
            rootView: UploadHistoryView(onClose: { [weak panel] in panel?.close() })
        )
        present(panel)
    }

    private func showPanel<Content: View>(_ title: String, content: Content) {
        let panel = makePanel(title)
        panel.contentViewController = NSHostingController(rootView: content)
        present(panel)
    }

    private func makePanel(_ title: String) -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = title
        return panel
    }

    private func present(_ panel: NSPanel) {
        pinnedWindows.removeAll { !$0.isVisible }
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        pinnedWindows.append(panel)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func pickColor() {
        NSColorSampler().show { color in
            guard let rgb = color?.usingColorSpace(.sRGB) else { return }
            let values = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            let hex = "#" + values.map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(hex, forType: .string)
        }
    }

    func presentUITestClassicEditor(_ image: CGImage) {
        guard AppRuntime.isRunningUITest else { return }
        let controller = OverlayWindowController(
            presetImage: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        ) { [weak self] _ in self?.classicOverlay = nil }
        classicOverlay = controller
        controller.activate()
    }

    func openEditor(_ image: CGImage, source: ScreenSelection? = nil, previousApplication: NSRunningApplication? = nil,
                    history: UploadHistory = .shared) {
        editorSession?.stop()
        editor?.close()

        let session = ScreenshotSession(image: image, source: source, previousApplication: previousApplication,
                                        controller: self, history: history)
        editorSession = session
        let host = NSHostingController(rootView: ScreenshotEditor(session: session))
        let window = NSWindow(contentViewController: host)
        window.title = "MacTool · 截图编辑"
        window.identifier = NSUserInterfaceItemIdentifier("screenshot-editor-window")
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.setContentSize(NSSize(width: 900, height: 660))
        window.minSize = NSSize(width: 620, height: 420)
        window.isReleasedWhenClosed = false
        window.delegate = session
        editor = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// UI smoke entry point for the OCR result sheet; inert outside test mode.
    func presentUITestOCRResult(_ text: String) {
        guard AppRuntime.isRunningUITest else { return }
        editorSession?.presentUITestResult(text)
    }

    func closeEditor(for session: ScreenshotSession) {
        guard editorSession === session else { return }
        editor?.close()
    }

    func releaseEditor(for session: ScreenshotSession) {
        guard editorSession === session else { return }
        editorSession = nil
        editor = nil
    }

    func pin(_ image: CGImage) {
        let view = NSHostingController(rootView: PinnedScreenshot(image: image) { [weak self] in self?.openEditor(image) })
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "MacTool · 钉图"
        panel.contentViewController = view
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let scale = min(1, min(800 / Double(image.width), 580 / Double(image.height)))
        panel.setContentSize(NSSize(width: Double(image.width) * scale, height: Double(image.height) * scale))
        panel.center()
        panel.orderFrontRegardless()
        pinnedWindows.removeAll { !$0.isVisible }
        pinnedWindows.append(panel)
    }

    private func present(_ problem: Error) {
        AppNoticeCenter.shared.show(problem.localizedDescription, kind: .error)
    }
}

extension ScreenshotController: SettingsAttachable {}

extension ScreenshotController: FeatureSettingsProviding {
    func makeSettingsView(for pane: SettingsPaneID) -> AnyView? {
        pane == .screenshotGeneral ? AnyView(ScreenshotSettingsView()) : nil
    }
}

extension ScreenshotController {
    func performPrimaryAction() { beginClassicCapture() }

    var toolsMenuItem: NSMenuItem? { imageToolsMenuItem() }

    func invokeToolAction(_ action: String) -> Bool {
        switch action {
        case "open": beginClassicCapture()
        case "editor": beginCapture()
        case "edit-clipboard": editClipboardImage()
        case "pick-color": pickColor()
        case "pin-images": pinFinderImages()
        case "upload-files": uploadFinderFiles()
        case "upload-history": showUploadHistory()
        default: return false
        }
        return true
    }

    func configureUITest(arguments: [String]) {
        // UI smoke intercepts 搜索 so a test click never opens a real browser.
        ScreenshotSearch.testOpenHandler = { query, engine in
            guard let index = arguments.firstIndex(of: "--ui-test-search-log"), index + 1 < arguments.count else { return }
            let line = "\(engine.rawValue)\t\(ScreenshotSearch.query(for: query))\n"
            try? line.write(toFile: arguments[index + 1], atomically: true, encoding: .utf8)
        }

        if arguments.contains("--ui-test-open-screenshot") ||
            arguments.contains("--ui-test-open-ocr") ||
            arguments.contains("--ui-test-open-classic-editor") {
            DispatchQueue.main.async { [weak self] in
                guard let context = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                context.setFillColor(NSColor.systemTeal.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
                guard let image = context.makeImage() else { return }
                // Never read or write the user's upload history from a UI test.
                let store = FileManager.default.temporaryDirectory
                    .appendingPathComponent("mactool-ui-test-upload-history.json")
                try? FileManager.default.removeItem(at: store)
                let history = UploadHistory(store: store)
                guard let self else { return }
                if arguments.contains("--ui-test-open-classic-editor") {
                    presentUITestClassicEditor(image)
                    return
                }
                openEditor(image, history: history)
                if arguments.contains("--ui-test-open-ocr") {
                    presentUITestOCRResult("MacTool OCR 测试文本 Hello")
                }
            }
        }
    }
}

private struct PinnedScreenshot: View {
    let image: CGImage
    let edit: () -> Void

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable().scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contextMenu {
                Button("打开编辑器", action: edit)
                Button("复制图像") { try? CaptureFiles.copy(image) }
            }
    }
}

#endif
