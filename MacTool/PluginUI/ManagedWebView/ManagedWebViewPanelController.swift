//
// ManagedWebViewPanelController.swift
// MacTool 插件平台 · PluginUI 模块 · ManagedWebView
//
// 宿主托管 WebView 窗口控制器（第 5.2 节）：
// - standard 建标准窗，floatingPanel 建非激活置顶 NSPanel（可成 key）；
// - 加载 `mactool-plugin://<pluginID>/<entry>`，Configuration 装配
//   PluginSchemeHandler、window.mactool 注入脚本与桥接处理器；
// - 桥消息裁决：invoke/dialog 经注入异步闭包执行并回送结果脚本，
//   pin/unpin/expand/close 直接作用于本窗口（8 槽位几何）；
// - 标准窗与浮窗均提供编辑键转发（Cmd+C/V/X/A/Z 回页面）；
//   窗口关闭经 willClose 通知一次 onClose。
//

import AppKit
import Foundation
import PluginSDK
import WebKit

/// 桥回调弱引用盒：控制器初始化期先以盒承接桥闭包，初始化尾部回填 self。
private final class ManagedWebViewBridgeBox {
    weak var controller: ManagedWebViewPanelController?
}

/// 关窗延后释放盒：保证经 willCloseNotification 触发 onClose 移除控制器后，
/// 窗口与 WebView 至少存活到当前 AppKit 关窗事件循环排空结束。
private final class RetainedCloseObjectsBox: @unchecked Sendable {
    let window: NSWindow
    let webView: WKWebView

    init(window: NSWindow, webView: WKWebView) {
        self.window = window
        self.webView = webView
    }
}

/// JS 对话框委托：alert/confirm/prompt 经 NSAlert 呈现（弱持有窗口）。
@MainActor
private final class ManagedWebViewUIDelegate: NSObject, WKUIDelegate {
    weak var window: NSWindow?

    init(window: NSWindow?) {
        self.window = window
        super.init()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "确定")
        if let window, window.isVisible {
            alert.beginSheetModal(for: window) { _ in
                completionHandler()
            }
        } else {
            _ = alert.runModal()
            completionHandler()
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        if let window, window.isVisible {
            // sheet 呈现（与 alert 同口径）：runModal 在 WKUIDelegate 回调内
            // 可能不实际呈现而让 JS confirm 静默返回 false、按钮形同无反应。
            alert.beginSheetModal(for: window) { response in
                completionHandler(response == .alertFirstButtonReturn)
            }
        } else {
            let response = alert.runModal()
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = prompt
        let textField = NSTextField(string: defaultText ?? "")
        alert.accessoryView = textField
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        if let window, window.isVisible {
            alert.beginSheetModal(for: window) { response in
                completionHandler(response == .alertFirstButtonReturn ? textField.stringValue : nil)
            }
        } else {
            let response = alert.runModal()
            completionHandler(response == .alertFirstButtonReturn ? textField.stringValue : nil)
        }
    }
}

/// 托管 WebView 窗口控制器（每窗口一实例，主线程序列化）。
@MainActor
public final class ManagedWebViewPanelController {
    /// 打开规格（viewID/标题/入口/尺寸/样式/可钉位）。
    public let spec: ManagedWebViewOpenSpec
    /// 归属插件 ID（scheme host 与桥命令命名空间）。
    public let pluginID: String

    /// 命令执行缝隙：(commandID, argsJSON) → 结果 JSON 串（nil 表示 null）。
    public var onInvoke: (@MainActor (
        _ commandID: String, _ argsJSON: String?
    ) async -> String?)?
    /// 对话框缝隙：(种类, optionsJSON) → 结果 JSON 串（nil 表示取消对象由宿主决定）。
    public var onDialog: (@MainActor (
        _ kind: ManagedWebViewDialogKind, _ optionsJSON: String
    ) async -> String?)?
    /// 窗口关闭回调（仅通知一次）。
    public var onClose: (@MainActor () -> Void)?

    /// 托管 WebView（控制器创建后持有）。
    public let webView: WKWebView

    private var window: NSWindow
    private let uiDelegate: ManagedWebViewUIDelegate
    private var closeNotified = false
    private var keyMonitor: Any?
    private var closeObserver: NSObjectProtocol?

    /// 当前钉位槽位（未钉为 nil）。
    public private(set) var pinnedSlot: WindowPinSlot?
    /// 钉位是否展开（紧凑高度见 compactHeight）。
    public private(set) var isExpanded: Bool = true

    /// 紧凑态高度（pt）。
    public static let compactHeight: CGFloat = 160

    /// 展开尺寸（spec 宽高）。
    public var expandedSize: CGSize {
        CGSize(width: CGFloat(spec.width), height: CGFloat(spec.height))
    }

    /// 紧凑尺寸（宽同展开、高为 compactHeight）。
    public var compactSize: CGSize {
        CGSize(width: CGFloat(spec.width), height: Self.compactHeight)
    }

    /// 当前窗口尺寸口径（钉位重算用）。
    public var currentSize: CGSize {
        isExpanded ? expandedSize : compactSize
    }

    /// 是否为浮动面板形态。
    public var isFloatingPanel: Bool { spec.style == .floatingPanel }

    /// 窗口本体（测试与宿主接线取用）。
    public var managedWindow: NSWindow { window }

    /// 以规格与 scheme 根表构造并建窗（不自动展示，调用 show()）。
    public init(
        spec: ManagedWebViewOpenSpec,
        pluginID: String,
        schemeRoots: [String: URL]
    ) {
        self.spec = spec
        self.pluginID = pluginID

        let configuration = WKWebViewConfiguration()
        let contentController = WKUserContentController()
        // self 尚未初始化完成：先以弱引用盒子承接，初始化尾部回填。
        let bridgeBox = ManagedWebViewBridgeBox()
        let bridge = ManagedWebViewBridge { message in
            bridgeBox.controller?.handleBridgeMessage(message)
        }
        contentController.add(bridge, name: ManagedWebViewBridge.handlerName)
        contentController.addUserScript(ManagedWebViewBridge.userScript())
        configuration.userContentController = contentController
        configuration.setURLSchemeHandler(
            PluginSchemeHandler(roots: schemeRoots),
            forURLScheme: PluginSchemePathResolver.scheme
        )

        let initialFrame = NSRect(origin: .zero, size: Self.expandedSizeOf(spec))
        let createdWebView = WKWebView(frame: initialFrame, configuration: configuration)
        webView = createdWebView

        window = Self.makeWindow(spec: spec, contentSize: Self.expandedSizeOf(spec))
        uiDelegate = ManagedWebViewUIDelegate(window: window)
        createdWebView.uiDelegate = uiDelegate
        window.contentView = createdWebView
        if let title = spec.title {
            window.title = title
        }
        window.center()
        installCloseObserver()
        bridgeBox.controller = self
    }

    private static func expandedSizeOf(_ spec: ManagedWebViewOpenSpec) -> CGSize {
        CGSize(width: CGFloat(spec.width), height: CGFloat(spec.height))
    }

    private static func makeWindow(spec: ManagedWebViewOpenSpec, contentSize: CGSize) -> NSWindow {
        let rect = NSRect(origin: .zero, size: contentSize)
        if spec.style == .floatingPanel {
            let panel = NSPanel(
                contentRect: rect,
                styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .floating
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            return panel
        }
        let window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    // MARK: 展示/加载/关闭

    /// 展示窗口：标准窗成为主窗前置，浮窗非激活前置成 key。
    public func show() {
        installKeyMonitor()
        if isFloatingPanel {
            window.orderFrontRegardless()
            window.makeKey()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// 加载入口页（缺省为根 index.html）。
    public func load(entry: String? = nil) {
        let relative = (entry ?? spec.entry ?? "index.html")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let urlString = "\(PluginSchemePathResolver.scheme)://\(pluginID)/\(relative)"
        guard let url = URL(string: urlString) else { return }
        webView.load(URLRequest(url: url))
    }

    /// 以入口 URL 直接加载（宿主接线已拼好 scheme URL 时使用）。
    public func load(url: URL) {
        webView.load(URLRequest(url: url))
    }

    /// 关闭窗口并通知 onClose 一次。
    public func close() {
        removeKeyMonitor()
        window.close()
        notifyCloseOnce()
    }

    private func notifyCloseOnce() {
        guard !closeNotified else { return }
        closeNotified = true
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: ManagedWebViewBridge.handlerName
        )
        let retainedBox = RetainedCloseObjectsBox(window: window, webView: webView)
        DispatchQueue.main.async {
            _ = retainedBox
        }
        onClose?()
    }

    private func installCloseObserver() {
        let managedWindow = window
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: managedWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.removeKeyMonitor()
                self?.notifyCloseOnce()
            }
        }
    }

    // MARK: 编辑键转发

    /// 编辑键转发：窗口为 key 且按 Cmd+C/V/X/A/Z（含 Shift+Cmd+Z 重做）时
    /// 把编辑动作投递给 WebView 第一响应链并吞掉事件。
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        let managedWindow = window
        let targetWebView = webView
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, managedWindow.isKeyWindow,
                event.modifierFlags.contains(.command),
                let action = Self.editSelector(for: event) else {
                return event
            }
            MainActor.assumeIsolated {
                NSApp.sendAction(action, to: targetWebView, from: self)
            }
            return nil
        }
    }

    private func removeKeyMonitor() {
        guard let keyMonitor else { return }
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
    }

    /// 编辑键 → 编辑动作选择器（nil 表示非编辑键，事件放行）。
    public static func editSelector(for event: NSEvent) -> Selector? {
        guard let characters = event.charactersIgnoringModifiers else { return nil }
        let lowered = characters.lowercased()
        if lowered == "z", event.modifierFlags.contains(.shift) {
            return Selector(("redo:"))
        }
        switch lowered {
        case "c":
            return Selector(("copy:"))
        case "v":
            return Selector(("paste:"))
        case "x":
            return Selector(("cut:"))
        case "a":
            return Selector(("selectAll:"))
        case "z":
            return Selector(("undo:"))
        default:
            return nil
        }
    }

    // MARK: 钉位与展开

    /// 钉位到指定槽位（缺省 top-right），按当前展开尺寸重算帧。
    public func pin(to slot: WindowPinSlot? = nil) {
        let resolved = slot ?? .topRight
        pinnedSlot = resolved
        applyPinnedFrame()
    }

    /// 取消钉位（保持当前帧）。
    public func unpin() {
        pinnedSlot = nil
    }

    /// 切换展开/收起（已钉位时按槽位重算帧，未钉时仅调整高度锚定下沿）。
    public func toggleExpanded() {
        setExpanded(!isExpanded)
    }

    /// 设置展开状态并刷新帧。
    public func setExpanded(_ expanded: Bool) {
        guard expanded != isExpanded else { return }
        isExpanded = expanded
        if pinnedSlot != nil {
            applyPinnedFrame()
        } else {
            resizeKeepingBottomLeft(to: currentSize)
        }
    }

    /// 宿主拖拽松手后的吸附：命中槽位则钉位，否则仅钳制屏内。
    public func snapAfterDrag(screenFrame: CGRect) {
        let proposed = window.frame
        if let slot = WindowPinningGeometry.nearestSlot(
            proposedFrame: proposed, in: screenFrame
        ) {
            pinnedSlot = slot
            window.setFrame(
                WindowPinningGeometry.frame(
                    for: slot, size: proposed.size, in: screenFrame
                ),
                display: true
            )
        } else {
            window.setFrame(
                WindowPinningGeometry.clamped(proposed, to: screenFrame),
                display: true
            )
        }
    }

    private func applyPinnedFrame() {
        guard let slot = pinnedSlot,
            let screenFrame = screenFrame(for: window) else { return }
        let target = WindowPinningGeometry.frame(
            for: slot,
            expandedSize: expandedSize,
            compactSize: compactSize,
            isExpanded: isExpanded,
            in: screenFrame
        )
        window.setFrame(target, display: true)
    }

    private func resizeKeepingBottomLeft(to size: CGSize) {
        var frame = window.frame
        frame.size = size
        window.setFrame(frame, display: true)
    }

    private func screenFrame(for window: NSWindow) -> CGRect? {
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
        return screen?.visibleFrame
    }

    // MARK: 页面推送

    /// 向页面推送具名事件（window.mactool.on 接收）。
    public func pushEvent(_ event: String, payloadJSON: String = "") {
        let script = ManagedWebViewBridge.pushEventScript(
            event: event, payloadJSON: payloadJSON
        )
        webView.evaluateJavaScript(script)
    }

    // MARK: 桥消息裁决

    private func handleBridgeMessage(_ message: ManagedWebViewBridgeMessage) {
        switch message {
        case .invoke(let id, let commandID, let argsJSON):
            Task { @MainActor [weak self] in
                guard let self else { return }
                let result = await self.onInvoke?(commandID, argsJSON)
                self.deliverInvokeResult(id: id, resultJSON: result ?? "")
            }
        case .pin(let slot):
            pin(to: slot)
        case .unpin:
            unpin()
        case .expand(let expanded):
            if let expanded {
                setExpanded(expanded)
            } else {
                toggleExpanded()
            }
        case .close:
            close()
        case .dialogOpen(let id, let optionsJSON):
            handleDialog(id: id, kind: .open, optionsJSON: optionsJSON ?? "{}")
        case .dialogSave(let id, let optionsJSON):
            handleDialog(id: id, kind: .save, optionsJSON: optionsJSON ?? "{}")
        }
    }

    private func handleDialog(
        id: String?,
        kind: ManagedWebViewDialogKind,
        optionsJSON: String
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.onDialog?(kind, optionsJSON)
            self.deliverInvokeResult(id: id, resultJSON: result ?? "")
        }
    }

    private func deliverInvokeResult(id: String?, resultJSON: String) {
        let script: String
        if let id, let errorMessage = ManagedWebViewBridge.extractBridgeError(
            from: resultJSON
        ) {
            script = ManagedWebViewBridge.invokeErrorScript(
                id: id, errorMessage: errorMessage
            )
        } else if let id {
            script = ManagedWebViewBridge.invokeResultScript(
                id: id, resultJSON: resultJSON
            )
        } else {
            return
        }
        webView.evaluateJavaScript(script)
    }
}
