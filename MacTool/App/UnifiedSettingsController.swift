import AppKit
import SwiftUI
import Settings

/// MacTool 的统一设置窗口:一个**固定尺寸**的 SwiftUI 窗口,侧栏聚合四个功能的设置页。
///
/// 取代原先 sindresorhus `Settings` 包的工具栏标签页窗口——那种窗口在每次切换标签时
/// 会把尺寸重设为当前页的 `fittingSize`,导致忽大忽小、风格割裂。这里改为自持有一个
/// 尺寸恒定的 `NSWindow`,内容是 `NSHostingController(SettingsRootView)`,切换页面时
/// **窗口零跳动**。
///
/// 公共入口 `show(_:)` 的签名保持不变(仍接受 `Settings.PaneIdentifier?`),
/// 因此现有 8 处调用点无需改动;内部按 `rawValue` 映射到 `SettingsPaneID`。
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
      value: "MacTool Settings",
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

  /// 打开统一设置窗口;传入 paneIdentifier 可直接跳到对应标签。
  /// 参数类型用 `AppSettings.PaneIdentifier`(Settings 包的 typealias)以避开与
  /// `SwiftUI.Settings` 的命名冲突;调用点仍可传 `.launcherApps` 等既有值。
    func showPermissions() {
        selection.pane = .permissions
        show()
    }

    func showScreenshot() {
        selection.pane = .screenshotGeneral
        show()
    }

    func showAbout() {
        selection.pane = .about
        show()
    }

  func show(_ pane: AppSettings.PaneIdentifier? = nil) {
    if let pane {
      selection.pane = SettingsPaneID.pane(forLegacy: pane.rawValue)
    }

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
