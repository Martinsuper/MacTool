import SwiftUI

/// 设置页眉:眉题(等宽小字)+ 大标题(衬线)+ 导语 + 右上操作区。
///
/// 对应设计稿 `.pane-header`:四个中心页共享的标题区,取代旧 NavigationTitle。
struct MTSettingsPageHeader<Actions: View>: View {
  private let eyebrow: String
  private let headline: String
  private let lead: String
  @ViewBuilder private var actions: Actions

  init(
    _ eyebrow: String,
    _ headline: String,
    _ lead: String,
    @ViewBuilder actions: () -> Actions
  ) {
    self.eyebrow = eyebrow
    self.headline = headline
    self.lead = lead
    self.actions = actions()
  }

  var body: some View {
    HStack(alignment: .top, spacing: 24) {
      VStack(alignment: .leading, spacing: 9) {
        Text(verbatim: eyebrow)
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.tertiary)
          .textCase(.uppercase)
          .tracking(0.8)

        Text(verbatim: headline)
          .font(.system(size: 26, weight: .semibold, design: .serif))
          .lineLimit(2)

        Text(verbatim: lead)
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: 460, alignment: .leading)
      }

      Spacer(minLength: 0)
      actions
        .padding(.top, 4)
    }
    .padding(.bottom, 22)
    .overlay(alignment: .bottom) {
      Rectangle()
        .fill(Color(nsColor: .separatorColor).opacity(0.5))
        .frame(height: 1)
    }
  }
}

struct MTSettingsCompactTitle: View {
  let title: String

  init(_ title: String) {
    self.title = title
  }

  var body: some View {
    Text(verbatim: title)
      .font(.title3.weight(.semibold))
      .padding(.bottom, 2)
  }
}
