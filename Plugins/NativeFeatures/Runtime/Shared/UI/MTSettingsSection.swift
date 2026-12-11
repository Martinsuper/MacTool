import PluginUI
import SwiftUI

/// 统一的分组卡片:圆角、分组背景、一致的内边距与行间距。
///
/// 这是「圆润、统一、无割裂感」视觉的核心构件。后续各功能页面迁移到 SwiftUI 时,
/// 都用它包裹每一组设置项,从而四个功能共享同一套外观。外观实现已收敛到共享
/// 设计系统 SettingsDesignSectionCard（宿主统一设置页与插件内设置窗共用同一套
/// token 与容器），本类型仅保留既有调用面（标题/脚注字符串入参）。
///
/// 用法:
/// ```swift
/// MTSettingsSection("外观") {
///   Toggle("显示搜索框", isOn: $showSearch)
///   Toggle("显示页脚", isOn: $showFooter)
/// }
/// ```
struct MTSettingsSection<Content: View>: View {
  private let title: String?
  private let footer: String?
  @ViewBuilder private var content: Content

  init(
    _ title: String? = nil,
    footer: String? = nil,
    @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.footer = footer
    self.content = content()
  }

  var body: some View {
    SettingsDesignSectionCard(title: title, footer: footer) { content }
  }
}

/// 表单行:左侧固定宽度标签(右对齐)+ 右侧控件(左对齐)。
///
/// 让不同页面的「标签 — 控件」两列对齐方式统一,消除各功能自绘布局导致的错位感。
struct MTSettingsRow<Control: View>: View {
  private let label: LocalizedStringKey
  @ViewBuilder private var control: Control

  init(_ label: String, @ViewBuilder control: () -> Control) {
    self.label = LocalizedStringKey(label)
    self.control = control()
  }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 7) {
      Text(label)
        .frame(width: MTSettingsMetrics.labelColumnWidth, alignment: .trailing)
      control
      Spacer(minLength: 0)
    }
  }
}

private struct MTLegacySettingsSurfaceModifier: ViewModifier {
  func body(content: Content) -> some View {
    content
      // MTSettingsScaffold owns the page edge inset. Adding it here made the
      // old Settings.Container panes 40pt wider than the shared canvas.
      .frame(maxWidth: .infinity, alignment: .topLeading)
  }
}

extension View {
  func mtLegacySettingsSurface() -> some View {
    modifier(MTLegacySettingsSurfaceModifier())
  }
}
