import AppKit
import SwiftUI

@MainActor
final class UnifiedSettings {
  static let shared = UnifiedSettings()

  private init() {}

  /// 当前选中的页面。`@Observable` 驱动 `SettingsRootView` 的侧栏选择与详情切换。
  @Observable
  final class Selection {
    var pane: SettingsPaneID = .appGeneral
  }

  private let selection = Selection()

  private lazy var window: NSWindow = makeWindow()

  private func makeWindow() -> NSWindow {
    let root = SettingsRootView(selection: Binding(
      get: { [selection] in selection.pane },
      set: { [selection] in selection.pane = $0 }
    ))

    let window = NSWindow(
      contentRect: .zero,
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.contentViewController = NSHostingController(rootView: root)
    window.title = NSLocalizedString(
      "settings_window_title",
      value: "MacTool 设置",
      comment: "Settings window title"
    )
    window.titlebarAppearsTransparent = false
    window.isReleasedWhenClosed = false
    window.identifier = NSUserInterfaceItemIdentifier("mactool-settings-window")
    // 用确定的尺寸(与 SwiftUI 根视图 .frame 一致),不依赖尚未布局完成的 fittingSize。
    window.setContentSize(NSSize(
      width: MTSettingsMetrics.sidebarWidth + MTSettingsMetrics.contentWidth
        + MTSettingsMetrics.contentPadding * 2,
      height: MTSettingsMetrics.windowContentHeight
    ))
    window.minSize = NSSize(
      width: MTSettingsMetrics.sidebarWidth + MTSettingsMetrics.contentWidth
        + MTSettingsMetrics.contentPadding * 2,
      height: MTSettingsMetrics.windowContentHeight
    )
    window.setFrameAutosaveName("MacTool.SettingsWindow.Compact")
    return window
  }

  func showPermissions(for target: PermissionTarget? = nil) {
    AppPermissions.shared.focus(target)
    selection.pane = .permissions
    show()
  }

  func showPane(_ pane: SettingsPaneID) {
    if pane == .permissions { AppPermissions.shared.focus(nil) }
    selection.pane = pane
    show()
  }

  func show() {
    if selection.pane == .appGeneral, let first = SettingsPaneID.sidebarPanes.first { selection.pane = first }
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    ensureOnScreen()
    NSApp.activate(ignoringOtherApps: true)
  }

  /// 把整个窗口约束在目标屏幕的 visibleFrame 内,避免被 Dock 或菜单栏遮挡。
  private func ensureOnScreen() {
    var frame = window.frame
    guard let screen = window.screen
      ?? NSScreen.screens.max(by: {
        $0.visibleFrame.intersection(frame).width * $0.visibleFrame.intersection(frame).height
          < $1.visibleFrame.intersection(frame).width * $1.visibleFrame.intersection(frame).height
      })
      ?? NSScreen.main else { return }

    let visibleFrame = screen.visibleFrame
    frame.size.width = min(frame.width, visibleFrame.width)
    frame.size.height = min(frame.height, visibleFrame.height)
    frame.origin.x = min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - frame.width)
    frame.origin.y = min(max(frame.minY, visibleFrame.minY), visibleFrame.maxY - frame.height)
    window.setFrame(frame, display: true)
  }
}
