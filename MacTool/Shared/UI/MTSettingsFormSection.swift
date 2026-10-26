import SwiftUI

/// Adapts the original label/content forms to the shared MacTool card layout.
struct MTSettingsFormSection<Label: View, Content: View>: View {
  private let label: Label
  private let content: Content
  private let showsLabel: Bool

  init(bottomDivider: Bool = false, @ViewBuilder label: () -> Label,
       @ViewBuilder content: () -> Content) {
    self.showsLabel = true
    self.label = label()
    self.content = content()
  }

  init(title: String, @ViewBuilder content: () -> Content) where Label == Text {
    self.label = Text(title)
    self.showsLabel = !title.isEmpty
    self.content = content()
  }

  var body: some View {
    MTSettingsSection {
      HStack(alignment: .top, spacing: 12) {
        if showsLabel {
          label.font(.system(size: 12, weight: .medium))
            .frame(width: 100, alignment: .leading)
            .padding(.top, 3)
        }
        VStack(alignment: .leading, spacing: 6) {
          content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }
}
