import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension GlobalHotkeys.Name {
    static let screenshotCapture = Self("screenshot.capture", initial: .init(key: 1, modifiers: [.shift, .control, .option, .command]))
}

@MainActor
final class ScreenshotController: NSObject, Feature {
    static private(set) var shared: ScreenshotController?
    private var classicOverlay: OverlayWindowController?
    private let snapshotProvider = ScreenSnapshotProvider()
    let id: FeatureID = .screenshot
    let title = String(localized: "截图")

    var isEnabled: Bool {
        get { FeatureFlags.isEnabled(id) }
        set { FeatureFlags.setEnabled(id, newValue) }
    }

    private var overlay: ScreenSelectionOverlay?
    private var captureTask: Task<Void, Never>?
    private var editor: NSWindow?
    private var editorSession: ScreenshotSession?
    private var pinnedWindows: [NSPanel] = []

    func boot() {
        Self.shared = self
        if !AppRuntime.shouldRunAppStartupSideEffects { return }
        GlobalHotkeys.shared.onKeyDown(for: .screenshotCapture) { [weak self] in self?.beginClassicCapture() }
        if isEnabled { start() }
    }

    func start() { GlobalHotkeys.shared.enable(.screenshotCapture) }

    func stop() {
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

    func openSettings() { UnifiedSettings.shared.showPane(.screenshotGeneral) }

    func menuActions() -> [NSMenuItem] {
        [
            menu("开始截图…", #selector(beginClassicCapture)),
            menu("M1 截图编辑器…", #selector(beginCapture)),
            menu("编辑剪贴板图片…", #selector(editClipboardImage)),
            menu("钉住 Finder 图片…", #selector(pinFinderImages)),
            menu("上传 Finder 文件…", #selector(uploadFinderFiles)),
            menu("上传历史…", #selector(showUploadHistory)),
            menu("屏幕取色…", #selector(pickColor))
        ]
    }

    private func menu(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func beginClassicCapture() {
        guard isEnabled else { return }
        AppPermissions.shared.refresh()
        guard AppPermissions.shared.screenRecording else {
            UnifiedSettings.shared.showPermissions()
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
            UnifiedSettings.shared.showPermissions()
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
        do {
            let files = try Self.finderFiles()
            guard !files.isEmpty else { throw CaptureError.selection }
            showPanel("上传 Finder 文件", content: FinderUploadPanel(files: files))
        } catch {
            present(error)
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

    private static func finderFiles() throws -> [URL] {
        let code = """
        tell application id "com.apple.finder"
            set selectedFiles to selection as alias list
        end tell
        set filePaths to {}
        repeat with aFile in selectedFiles
            set end of filePaths to POSIX path of aFile
        end repeat
        return filePaths
        """
        var error: NSDictionary?
        let response = NSAppleScript(source: code)?.executeAndReturnError(&error)
        guard error == nil, let response, response.numberOfItems > 0 else { throw CaptureError.selection }
        return (1...response.numberOfItems).compactMap { response.atIndex($0)?.stringValue }
            .map { URL(filePath: $0) }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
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
