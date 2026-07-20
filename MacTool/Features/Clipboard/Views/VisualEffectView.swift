import SwiftUI

struct VisualEffectView: NSViewRepresentable {
  let visualEffectView = NSVisualEffectView()

  var material: NSVisualEffectView.Material = .popover
  var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

  func makeNSView(context: Context) -> NSVisualEffectView {
    return visualEffectView
  }

  func updateNSView(_ view: NSVisualEffectView, context: Context) {
    visualEffectView.material = material
    visualEffectView.blendingMode = blendingMode
  }
}

// NSGlassEffectView 仅存在于 macOS 26 SDK(随 Xcode 26 / Swift 6.2)。
// 用 #if compiler 做编译期门控:老工具链(如 CI 的 Xcode 16 / Swift 6.0)其 SDK
// 里没有该符号,@available 只是运行期判断挡不住编译期缺符号,故必须用 #if。
#if compiler(>=6.2)
@available(macOS 26.0, *)
struct GlassEffectView: NSViewRepresentable {
  let glassEffectView = NSGlassEffectView()

  var style: NSGlassEffectView.Style = .regular

  func makeNSView(context: Context) -> NSGlassEffectView {
    return glassEffectView
  }

  func updateNSView(_ view: NSGlassEffectView, context: Context) {
    glassEffectView.style = style
  }
}
#endif

#Preview {
  VisualEffectView(
    material: .popover,
    blendingMode: .behindWindow
  )
}
