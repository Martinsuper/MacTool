import AppKit
import SwiftUI

/// PassVault 主窗口控制器：弱持有插件实例，首次显示时建窗（SwiftUI 根视图），
/// 重复显示时前置已有窗口并刷新数据。“设置”命令时选中设置分段。
@MainActor
final class PassVaultWindowController {
    private weak var instance: PassVaultInstance?
    private var window: NSWindow?
    private var hostingController: NSHostingController<PassVaultRootView>?
    private var viewModel: PassVaultViewModel?

    init(instance: PassVaultInstance) {
        self.instance = instance
    }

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
            createdWindow.level = .floating
            createdWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            createdWindow.contentMinSize = NSSize(width: 820, height: 540)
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
        activeWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        Task { await activeViewModel.refresh() }
    }

    /// 窗口当前是否可见（弹窗审批轮询决定是否需要唤出）。
    var isWindowVisible: Bool { window?.isVisible == true }

    /// 刷新弹窗审批（实例级轮询唤出窗口后立即调用，无需等根视图 5 秒轮询）。
    func refreshPopupApprovals() {
        viewModel?.refreshPopupApprovals()
    }

    /// 快捷键唤出切换：已在前台则隐藏（保留窗口与状态），否则显示并刷新。
    func toggleShow() {
        if let window, window.isVisible, window.isKeyWindow {
            window.orderOut(nil)
        } else {
            show()
        }
    }

    /// 关窗并释放窗口/托管控制器；重开时重建 ViewModel 并刷新（简单起见不保留）。
    /// 先摘掉 contentViewController 再释放引用，避免托管视图在窗口释放后被重复释放。
    func close() {
        if let window {
            window.orderOut(nil)
            window.contentViewController = nil
            self.window = nil
        }
        hostingController = nil
        viewModel = nil
    }
}
