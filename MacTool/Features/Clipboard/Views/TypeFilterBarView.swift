import SwiftUI

// Horizontal facet chips shown under the search field. Selecting a chip sets
// `history.typeFilter`, which re-runs the shared filter pipeline. Also
// reachable via ⌘1..⌘6 (see KeyChord / KeyHandlingView).
struct TypeFilterBarView: View {
  @State private var appState = AppState.shared

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
        ForEach(ClipboardItemType.allCases) { type in
          chip(for: type)
        }
      }
      .padding(.horizontal, Popup.horizontalPadding)
      .padding(.vertical, 4)
    }
    .scrollClipDisabled()
  }

  private func chip(for type: ClipboardItemType) -> some View {
    let isActive = appState.history.typeFilter == type
    return Button {
      appState.history.typeFilter = type
      appState.navigator.highlightFirst()
    } label: {
      HStack(spacing: 3) {
        Image(systemName: type.systemImage)
          .font(.system(size: 10, weight: .medium))
        Text(type.description)
          .font(.system(size: 11))
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 3)
      .background(
        Capsule()
          .fill(isActive ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.08))
      )
      .foregroundStyle(isActive ? Color.white : Color.primary)
    }
    .buttonStyle(.plain)
    .help(type.description)
  }
}
