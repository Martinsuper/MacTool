import SwiftUI

enum MTBrand {
  static let symbol = "square.stack.3d.up"
}

struct MTBrandMark: View {
  var size: CGFloat = 42

  var body: some View {
    Image(nsImage: NSImage(named: "MacToolBrand") ?? NSImage())
      .resizable().interpolation(.high)
      .frame(width: size, height: size)
      .accessibilityHidden(true)
  }
}
