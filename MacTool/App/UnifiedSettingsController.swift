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
    var pane: SettingsPaneID = .general
  }

  private let selection = Selection()

  private lazy var window: NSWindow = makeWindow()

  private func makeWindow() -> NSWindow {
    let root = SettingsRootView(
      selection: Binding(
        get: { [selection] in selection.pane },
        set: { [selection] in selection.pane = $0 }
      )
    )

    let window = NSWindow(
      contentRect: .zero,
      styleMask: [.titled, .closable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.contentViewController = NSHostingController(rootView: root)
    window.title = "MacTool 设置"
    window.titlebarAppearsTransparent = false
    window.isReleasedWhenClosed = false
    // 用确定的尺寸(与 SwiftUI 根视图 .frame 一致),不依赖尚未布局完成的 fittingSize。
    window.setContentSize(NSSize(
      width: MTSettingsMetrics.sidebarWidth + MTSettingsMetrics.contentWidth
        + MTSettingsMetrics.contentPadding * 2,
      height: MTSettingsMetrics.windowContentHeight
    ))
    return window
  }

  /// 打开统一设置窗口;传入 paneIdentifier 可直接跳到对应标签。
  /// 参数类型用 `AppSettings.PaneIdentifier`(Settings 包的 typealias)以避开与
  /// `SwiftUI.Settings` 的命名冲突;调用点仍可传 `.launcherApps` 等既有值。
  func show(_ pane: AppSettings.PaneIdentifier? = nil) {
    if let pane, let mapped = SettingsPaneID(rawValue: pane.rawValue) {
      selection.pane = mapped
    }

    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    ensureOnScreen()
    NSApp.activate(ignoringOtherApps: true)
  }

  /// 确保窗口落在某块屏幕的可见区域内;若在屏幕外(或与所有屏幕都不相交),则居中。
  /// 修复 SwiftUI 托管窗口在布局时机不定时偶发定位到屏幕外(如 y=-940)的问题。
  private func ensureOnScreen() {
    let frame = window.frame
    let visible = NSScreen.screens.contains { $0.visibleFrame.intersects(frame) }
    if !visible {
      window.center()
    }
  }
}
