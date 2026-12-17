import AppKit
import PluginUI

// 应用入口（经典 AppKit 主循环，不使用 SwiftUI App 场景）：
// 本应用是菜单栏常驻进程，真实状态栏图标由 MacToolAppDelegate 创建，
// 窗口（插件管理/设置）均为 AppKit NSWindow + NSHostingView。
// 不用 SwiftUI @main App 的原因：其场景生命周期在最后一个窗口关闭时
// 会绕过 @NSApplicationDelegateAdaptor 委托直接终止应用（关窗即退出
// 全部插件），委托的 applicationShouldTerminateAfterLastWindowClosed
// 不被咨询；经典主循环下 NSApp.delegate 即 MacToolAppDelegate 本身，
// 该回调生效（见 MacToolAppDelegate 对应注释）。
@main
@MainActor
enum MacToolMain {
  /// 委托常驻持有（NSApp.delegate 为弱引用，必须强持有至进程结束）。
  private static let appDelegate = MacToolAppDelegate()

  static func main() {
    let application = NSApplication.shared
    application.delegate = appDelegate
    StandardEditMenu.install(appName: "MacTool")
    application.run()
  }
}
