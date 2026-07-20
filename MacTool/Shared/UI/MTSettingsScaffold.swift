import SwiftUI

/// 统一设置窗口的视觉常量。
///
/// 所有页面共享同一内容宽度与内边距,这是「窗口不再跳动、风格不再割裂」的基础。
/// 迁移各功能页面时都应通过 `MTSettingsScaffold` / `MTSettingsSection` 落地这些常量。
enum MTSettingsMetrics {
  /// 详情区内容宽度(所有页面统一)。
  static let contentWidth: CGFloat = 520

  /// 侧栏宽度。
  static let sidebarWidth: CGFloat = 190

  /// 窗口固定内容高度。页面内部超出时自行滚动,高度永不驱动窗口尺寸。
  static let windowContentHeight: CGFloat = 560

  /// 分组卡片之间的垂直间距。
  static let sectionSpacing: CGFloat = 18

  /// 内容区四周内边距。
  static let contentPadding: CGFloat = 20

  /// 表单标签列宽度(标签右对齐,控件左对齐)。
  static let labelColumnWidth: CGFloat = 160
}

/// 页面级脚手架:统一内容宽度 + 内边距 + 垂直滚动。
///
/// 用法:
/// ```swift
/// MTSettingsScaffold {
///   MTSettingsSection("分组标题") { … }
///   MTSettingsSection { … }
/// }
/// ```
struct MTSettingsScaffold<Content: View>: View {
  @ViewBuilder var content: Content

  var body: some View {
    ScrollView(.vertical) {
      VStack(alignment: .leading, spacing: MTSettingsMetrics.sectionSpacing) {
        content
      }
      .frame(width: MTSettingsMetrics.contentWidth, alignment: .leading)
      .padding(MTSettingsMetrics.contentPadding)
      .frame(maxWidth: .infinity, alignment: .center)
    }
    .scrollBounceBehavior(.basedOnSize)
  }
}
