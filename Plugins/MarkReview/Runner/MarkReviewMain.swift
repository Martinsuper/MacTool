import AppKit
import Darwin
import ExtensionTransport
import Foundation
import PluginSDK

/// MarkReview 独立进程入口。模式分流（设计 §3.2，与 PassVault 同构）：
/// 1. `--mcp`：MCP 转发器模式，必须在任何 AppKit 初始化之前分流，
///    且不得向 stdout 写杂讯（MCP stdio 通道）；
/// 2. `--print-manifest`：输出清单后退出；
/// 3. 其余：GUI 模式——stdin 为管道时走宿主协议（EOF 即退出），
///    否则为独立 GUI 常驻（终端/Finder/MCP 拉起），主窗口按启动参数呈现。
@main
struct MarkReviewMain {
    @MainActor
    static func main() {
        // SIGPIPE 忽略前置到一切 stdout 输出之前（m5）。
        ExternalPluginMainModes.ignoreSIGPIPE()

        let arguments = CommandLine.arguments

        if arguments.contains("--mcp") {
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                await MarkReviewMCP.run()
                done.signal()
            }
            done.wait()
            return
        }

        switch ExternalPluginMainModes.printManifestIfRequested(
            arguments: arguments,
            makeManifest: { try MarkReviewCatalog.manifest }
        ) {
        case .printed:
            return
        case .failed:
            Darwin.exit(2)
        case .notRequested:
            break
        }

        guard let manifest = try? MarkReviewCatalog.manifest else { Darwin.exit(2) }

        let filePaths = Self.fileArguments(from: arguments)
        let waitForCLI = arguments.contains("--wait") || arguments.contains("-w")

        // CLI 转发（MR-12）：已有健康 GUI 实例时把文件转发给它并退出；
        // --wait 时把响应体打印到 stdout（与旧版一致）。转发失败则继续自身启动。
        if let lastPath = filePaths.last,
            let forwardedBody = Self.tryForwardToRunningGUI(filePath: lastPath, wait: waitForCLI) {
            if waitForCLI {
                print(forwardedBody)
            }
            Darwin.exit(0)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        // 窗口管理器与 HTTP 桥：进程级单例，经工厂注入宿主协议实例。
        let manager = ReviewWindowManager()
        manager.startBridgeIfNeeded()

        // Dock 图标点击（Reopen）时呈现主窗口。
        let appDelegate = MarkReviewAppDelegate(manager: manager)
        app.delegate = appDelegate
        installMainMenu(app, delegate: appDelegate)

        // 进程退出时统一收尾：兑现 pending、停桥、终止注册的 MCP 转发器。
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                manager.teardown()
            }
        }

        let hostMode = Self.stdinIsPipe()
        if let lastPath = filePaths.last {
            let initialDocument = (try? String(contentsOfFile: lastPath, encoding: .utf8)).map { content in
                MarkReviewDocument(
                    content: content,
                    filePath: lastPath,
                    title: (lastPath as NSString).lastPathComponent,
                    requestId: nil
                )
            }
            // 建窗延后到运行循环启动后（首次 WKWebView 初始化需 runloop 推进）。
            DispatchQueue.main.async {
                manager.ensureMainWindow(initialDocument: initialDocument)
            }
        }
        // 无文件参数的独立启动不自动弹主窗：配件型插件靠 Dock Reopen/菜单/MCP 唤起，
        // 且首次 WKWebView 初始化会长时间占用主线程，自动建窗会连带卡住桥请求。

        let descriptor = ExternalPluginDescriptor(
            identity: PluginIdentity(pluginID: manifest.id, pluginVersion: manifest.version),
            supportedFeatures: ["typedCommands", "nativeWindows"],
            declaredCommandIDs: manifest.contributions.commands.map(\.id)
        )
        if hostMode {
            Task {
                await ExternalPluginProcessEntry.runStandardIO(descriptor: descriptor, makeInstance: {
                    let plugin = MarkReviewInstance(manifest: manifest, manager: manager)
                    return ExternalPluginInstance(module: plugin, plugin: plugin)
                })
                app.terminate(nil)
            }
        }
        app.run()
    }

    /// stdin 是否为管道（宿主协议模式判据）：宿主以 pipe 拉起子进程；
    /// 终端直启为 tty、Finder/MCP 拉起为 /dev/null，均走独立 GUI 模式。
    private static func stdinIsPipe() -> Bool {
        var info = stat()
        guard Darwin.fstat(Darwin.STDIN_FILENO, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFIFO
    }

    /// CLI 转发：已有健康实例时 POST /api/review 并返回响应体（失败返回 nil 走自身启动）。
    private static func tryForwardToRunningGUI(filePath: String, wait: Bool) -> String? {
        guard let info = ReviewServerInfo.read() else { return nil }
        let semaphore = DispatchSemaphore(value: 0)
        let forwardedBody = ForwardedBodyBox()
        Task.detached {
            defer { semaphore.signal() }
            guard await ReviewHTTPClient.health(port: info.port) else { return }
            let request = MarkReviewReviewRequest(
                content: nil,
                filePath: filePath,
                title: (filePath as NSString).lastPathComponent,
                waitForReview: wait
            )
            guard let response = try? await ReviewHTTPClient.postReview(port: info.port, request: request),
                response.status < 400
            else { return }
            forwardedBody.set(response.body)
        }
        semaphore.wait()
        return forwardedBody.get()
    }

    /// 从启动参数中提取文件路径（跳过 flag 与 macOS 的 -psn_* 参数）；
    /// 相对路径按当前目录展开为绝对路径。
    private static func fileArguments(from arguments: [String]) -> [String] {
        arguments.dropFirst().compactMap { argument -> String? in
            if argument.hasPrefix("-") { return nil }
            if argument.hasPrefix("/") { return argument }
            return URL(fileURLWithPath: argument).path
        }
    }

    /// 主菜单（与旧版 build_app_menu 对等）：应用/文件/编辑/显示/窗口。
    /// 无主菜单时 WebView 内文本字段的 Cmd+C/X/V/A 无法路由（PassVault 实测教训）。
    @MainActor
    private static func installMainMenu(_ app: NSApplication, delegate: MarkReviewAppDelegate) {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 Mark Review", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let servicesItem = NSMenuItem(title: "服务", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "服务")
        servicesItem.submenu = servicesMenu
        app.servicesMenu = servicesMenu
        appMenu.addItem(servicesItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 Mark Review", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        appMenu.items.last?.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "显示全部", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 Mark Review", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appMenuItem = NSMenuItem(title: "Mark Review", action: nil, keyEquivalent: "")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let fileMenuItem = NSMenuItem(title: "文件", action: nil, keyEquivalent: "")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editMenuItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let displayMenu = NSMenu(title: "显示")
        let fullscreenItem = displayMenu.addItem(withTitle: "切换全屏", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullscreenItem.keyEquivalentModifierMask = [.control, .command]
        let displayMenuItem = NSMenuItem(title: "显示", action: nil, keyEquivalent: "")
        displayMenuItem.submenu = displayMenu
        mainMenu.addItem(displayMenuItem)

        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        let inboxItem = windowMenu.addItem(withTitle: "评审列表", action: #selector(MarkReviewAppDelegate.openInboxFromMenu), keyEquivalent: "l")
        inboxItem.keyEquivalentModifierMask = [.command, .shift]
        inboxItem.target = delegate
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let windowMenuItem = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        app.mainMenu = mainMenu
    }
}

/// Dock Reopen 委托：点击 Dock 图标时呈现（或重现）主窗口；兼菜单动作目标。
final class MarkReviewAppDelegate: NSObject, NSApplicationDelegate {
    weak var manager: ReviewWindowManager?

    init(manager: ReviewWindowManager) {
        self.manager = manager
        super.init()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let manager = manager
        Task { @MainActor in
            manager?.ensureMainWindow()
            manager?.focusWindow(label: "main")
        }
        return true
    }

    /// 窗口菜单「评审列表」（Cmd+Shift+L）的动作目标。
    @objc func openInboxFromMenu() {
        let manager = manager
        Task { @MainActor in
            manager?.openInbox()
        }
    }
}

/// CLI 转发结果盒（detached 任务与同步等待方之间传递响应体）。
private final class ForwardedBodyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func set(_ newValue: String) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
