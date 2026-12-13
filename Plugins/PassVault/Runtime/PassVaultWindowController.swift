import AppKit
import SwiftUI

/// PassVault 主窗口控制器：弱持有插件实例，首次显示时建窗（SwiftUI 根视图），
/// 重复显示时前置已有窗口并刷新数据。“设置”命令时选中设置分段。
/// 窗口为 floating 层级便于任意 Space 唤出，但失焦（点击其他窗口/切走应用）
/// 即收起隐藏而非一直悬浮在最上方（与剪贴板面板、VoiceInput 面板同口径）；
/// 被点走的弹窗审批记入共享的已点走抑制集（PassVaultApprovalDismissalTracker，
/// 实例持有、与独立审批面板共用同一份），实例轮询不再为已点走的同一请求
/// 自动重弹，直到出现新的审批请求或手动唤窗（show 清空时）。
@MainActor
final class PassVaultWindowController: NSObject, NSWindowDelegate {
    private weak var instance: PassVaultInstance?
    private let dismissalTracker: PassVaultApprovalDismissalTracker
    private var window: NSWindow?
    private var hostingController: NSHostingController<PassVaultRootView>?
    private var viewModel: PassVaultViewModel?

    init(instance: PassVaultInstance, dismissalTracker: PassVaultApprovalDismissalTracker) {
        self.instance = instance
        self.dismissalTracker = dismissalTracker
        super.init()
    }

    /// 手动唤出（快捷键/打开·settings 命令；审批唤出只走独立面板，不再经本窗）：
    /// 清空已点走抑制集，用户在主窗横幅里处理同一批请求。
    func show(selectSettingsTab: Bool = false) {
        guard let instance else { return }
        let activeWindow: NSWindow
        let activeViewModel: PassVaultViewModel
        if let existingWindow = self.window, let existingViewModel = self.viewModel {
            activeWindow = existingWindow
            activeViewModel = existingViewModel
        } else {
            let createdViewModel = PassVaultViewModel(instance: instance)
            self.viewModel = createdViewModel
            let hosting = NSHostingController(rootView: PassVaultRootView(viewModel: createdViewModel))
            self.hostingController = hosting
            let createdWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false)
            createdWindow.title = "密码库"
            // 编程式窗口默认 isReleasedWhenClosed=true：用户点红色关闭后窗口被释放，
            // 再次打开时复用已释放对象在 objc_retain 处崩溃（实测信号 11，
            // 宿主菜单表现为第一次点击无反应、插件进程重启后第二次才打开）。
            createdWindow.isReleasedWhenClosed = false
            // 与剪贴板面板同款：floating 层级 + 加入所有 Space，使其他应用全屏时
            // 本窗口仍可浮在上方显示（快捷键唤出不切走全屏 Space）。
            // 失焦即由 windowDidResignKey 收起隐藏，故 floating 不常驻压顶。
            createdWindow.level = .floating
            createdWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            createdWindow.contentMinSize = NSSize(width: 820, height: 540)
            createdWindow.delegate = self
            // 必须以子控制器方式嵌入：直接把 hosting.view 设为 contentView
            // 会使 SwiftUI 在释放顺序上过度释放（停用关窗时崩溃，实测信号 11）。
            createdWindow.contentViewController = hosting
            createdWindow.center()
            self.window = createdWindow
            activeWindow = createdWindow
            activeViewModel = createdViewModel
        }
        if selectSettingsTab {
            activeViewModel.selectedTab = .settings
        }
        dismissalTracker.clear()
        activeWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // 已有数据的复用窗口走静默刷新（不整窗 busy 变灰），首次打开才全量加载。
        Task { await activeViewModel.refreshForShow() }
    }

    /// 窗口当前是否可见（弹窗审批轮询决定是否需要唤出）。
    var isWindowVisible: Bool { window?.isVisible == true }

    /// 刷新弹窗审批（实例级轮询唤出窗口后立即调用，无需等根视图 5 秒轮询）。
    func refreshPopupApprovals() {
        viewModel?.refreshPopupApprovals()
    }

    /// 记录此刻全部待批审批为「已点走」（转发共享 tracker，取新鲜注册表快照）。
    private func noteUserDismissedApprovals() {
        dismissalTracker.noteCurrentPendingDismissed()
    }

    /// 快捷键唤出切换：已在前台则隐藏（保留窗口与状态），否则显示并刷新。
    func toggleShow() {
        if let window, window.isVisible, window.isKeyWindow {
            noteUserDismissedApprovals()
            window.orderOut(nil)
        } else {
            show()
        }
    }

    /// 关窗并释放窗口/托管控制器；重开时重建 ViewModel 并刷新（简单起见不保留）。
    /// 先摘掉 contentViewController 再释放引用，避免托管视图在窗口释放后被重复释放。
    func close() {
        if let window {
            // 先摘代理再收窗：停用路径的收窗不应走「用户点走」记账与收起逻辑。
            window.delegate = nil
            window.orderOut(nil)
            window.contentViewController = nil
            self.window = nil
        }
        hostingController = nil
        viewModel = nil
    }

    // MARK: - NSWindowDelegate：失焦收起

    /// 失焦收起：面板外点击/切走应用会使本窗被取消 key 状态，借此隐藏窗口，
    /// 避免 980×640 主窗在用户切走后仍以 floating 层压在其他应用上方。
    /// 隐藏仅 orderOut——窗口、ViewModel 与编辑中状态都保留，快捷键再唤回时恢复。
    /// Sheet 窗（新增/编辑/备注/设字段）成为 key 窗时父窗同样 resignKey，
    /// 那是内部切换而非点走：sheet 期间不收起，关 sheet 后父窗重新成为 key 窗。
    /// Popover/Menu 下拉追踪期 key 也会短暂易主，故延一拍到主队列末确认最终
    /// 归属：新 key 窗仍属本窗子树（自身/sheet/子窗）则不收起。
    func windowDidResignKey(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        guard window.attachedSheet == nil, !window.isMiniaturized else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, window.isVisible,
                  !window.isMiniaturized, window.attachedSheet == nil else { return }
            if let keyWindow = NSApp.keyWindow,
               Self.isSelfOrDescendant(keyWindow, of: window) { return }
            self.noteUserDismissedApprovals()
            window.orderOut(nil)
        }
    }

    /// 用户点红色关闭同样视为点走待批审批：记账后轮询不再为同一请求重弹；
    /// 已应答/过期请求由轮询对共享 tracker 的 prune 剪除。
    func windowWillClose(_ notification: Notification) {
        noteUserDismissedApprovals()
    }

    /// candidate 是否为 window 本身或其子窗（sheet/popover 的 parent 链）。
    private static func isSelfOrDescendant(_ candidate: NSWindow, of window: NSWindow) -> Bool {
        if candidate === window { return true }
        if window.childWindows?.contains(candidate) == true { return true }
        var ancestor = candidate.parent
        while let parent = ancestor {
            if parent === window { return true }
            ancestor = parent.parent
        }
        return false
    }
}
