import SwiftUI

/// 统一的分组卡片:圆角、分组背景、一致的内边距与行间距。
///
/// 这是「圆润、统一、无割裂感」视觉的核心构件。后续各功能页面迁移到 SwiftUI 时,
/// 都用它包裹每一组设置项,从而四个功能共享同一套外观。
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
    VStack(alignment: .leading, spacing: 6) {
      if let title {
        Text(title)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.secondary)
          .padding(.leading, 4)
      }

      VStack(alignment: .leading, spacing: 12) {
        content
      }
      .padding(14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(Color(nsColor: .controlBackgroundColor))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
      )

      if let footer {
        Text(footer)
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .padding(.leading, 4)
      }
    }
  }
}

/// 表单行:左侧固定宽度标签(右对齐)+ 右侧控件(左对齐)。
///
/// 让不同页面的「标签 — 控件」两列对齐方式统一,消除各功能自绘布局导致的错位感。
struct MTSettingsRow<Control: View>: View {
  private let label: String
  @ViewBuilder private var control: Control

  init(_ label: String, @ViewBuilder control: () -> Control) {
    self.label = label
    self.control = control()
  }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(label)
        .frame(width: MTSettingsMetrics.labelColumnWidth, alignment: .trailing)
      control
      Spacer(minLength: 0)
    }
  }
}
