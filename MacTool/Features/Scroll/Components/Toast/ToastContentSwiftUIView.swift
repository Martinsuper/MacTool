//  ToastContentSwiftUIView.swift
//  MacTool
//  Toast 的 SwiftUI 内容视图,由 ToastContentView(NSView)经 NSHostingView 承载。
//  外观与原自绘版本一致:毛玻璃背景 + 可选强调条 + 可选图标 + 消息文本。
//  NSPanel 外壳/定位/计时/拖拽仍由 AppKit 侧(ToastContentView/ToastWindow/ToastManager)负责。

import SwiftUI

/// Toast 内容的可观察状态。ToastContentView.update() 改这里即触发 SwiftUI 刷新。
@MainActor
final class ToastContentModel: ObservableObject {
  @Published var message: String
  @Published var icon: NSImage?
  @Published var accentColor: Color?
  @Published var showsAccentIndicator: Bool
  let wrapWidth: CGFloat?
  let singleLineMaxWidth: CGFloat

  init(
    message: String,
    icon: NSImage?,
    accentColor: Color?,
    showsAccentIndicator: Bool,
    wrapWidth: CGFloat?,
    singleLineMaxWidth: CGFloat
  ) {
    self.message = message
    self.icon = icon
    self.accentColor = accentColor
    self.showsAccentIndicator = showsAccentIndicator
    self.wrapWidth = wrapWidth
    self.singleLineMaxWidth = singleLineMaxWidth
  }
}

struct ToastContentSwiftUIView: View {
  @ObservedObject var model: ToastContentModel

  private let cornerRadius: CGFloat = 10
  private let horizontalPadding: CGFloat = 12
  private let verticalPadding: CGFloat = 8
  private let iconSize: CGFloat = 20

  var body: some View {
    HStack(spacing: 8) {
      if model.showsAccentIndicator, let accent = model.accentColor {
        RoundedRectangle(cornerRadius: 1.5)
          .fill(accent)
          .frame(width: 3)
          .padding(.vertical, verticalPadding)
          .padding(.leading, 5)
      }

      if let icon = model.icon {
        Image(nsImage: icon)
          .renderingMode(.template)
          .resizable()
          .scaledToFit()
          .frame(width: iconSize, height: iconSize)
          .foregroundStyle(model.accentColor ?? .white)
          .padding(.leading, model.showsAccentIndicator && model.accentColor != nil ? 0 : horizontalPadding)
      }

      Text(model.message)
        .font(.system(size: 13))
        .foregroundStyle(.white)
        .lineLimit(model.wrapWidth == nil ? 1 : nil)
        .fixedSize(horizontal: model.wrapWidth == nil, vertical: model.wrapWidth != nil)
        .frame(
          maxWidth: model.wrapWidth ?? model.singleLineMaxWidth,
          alignment: .leading
        )
        .padding(.leading, leadingPaddingForText)
        .padding(.trailing, horizontalPadding)
        .padding(.vertical, verticalPadding)
    }
    .background(
      VisualEffectBackground()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    )
    .fixedSize()
  }

  /// 无图标、无强调条时文本需自带左内边距。
  private var leadingPaddingForText: CGFloat {
    if model.icon != nil { return 0 }
    if model.showsAccentIndicator && model.accentColor != nil { return horizontalPadding }
    return horizontalPadding
  }
}

/// 复用 MacTool 的深色 HUD 毛玻璃材质。
private struct VisualEffectBackground: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.state = .active
    view.blendingMode = .behindWindow
    view.material = .hudWindow
    view.appearance = NSAppearance(named: .vibrantDark)
    return view
  }
  func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
