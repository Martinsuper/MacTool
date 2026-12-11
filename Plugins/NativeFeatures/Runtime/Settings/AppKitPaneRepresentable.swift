import AppKit
import SwiftUI

/// 把现有 AppKit `NSViewController` 页面桥接进 SwiftUI 设置外壳。
///
/// Stage 0 的关键:无需重写任何内部页面,即可让整个设置窗口成为一个 SwiftUI 外壳
/// (固定尺寸、切换零跳动)。滚动/启动器/菜单栏的旧 VC 先经此包装塞入,
/// 后续阶段再逐个替换为原生 SwiftUI 视图。
///
/// 每个页面各持有自己的 VC 实例(在闭包里构造),VC 的生命周期跟随 SwiftUI 视图。
struct AppKitPaneRepresentable: NSViewControllerRepresentable {
  /// 惰性构造被包装的 VC。用闭包而非直接持有实例,避免在 SwiftUI 重建视图时重复构造。
  let make: () -> NSViewController

  func makeNSViewController(context: Context) -> NSViewController {
    make()
  }

  func updateNSViewController(_ nsViewController: NSViewController, context: Context) {
    // 旧 VC 自行管理状态,无需从 SwiftUI 侧推送更新。
  }
}
