import SwiftUI

private struct HoverSelectionModifier: ViewModifier {
  @Environment(AppState.self) private var appState
  var id: UUID

  func body(content: Content) -> some View {
    // Use continuous hover (driven by mouseMoved) rather than `.onHover`.
    // `.onHover` relies on enter/exit events, which macOS coalesces and drops
    // during fast pointer movement, leaving the highlight lagging behind the
    // cursor. Continuous hover fires while the pointer moves within the row, so
    // the highlight keeps up. We guard on the current selection so a moving
    // pointer that stays inside one row doesn't re-trigger selection every frame.
    content.onContinuousHover { phase in
      switch phase {
      case .active:
        selectIfNeeded()
      case .ended:
        break
      }
    }
  }

  private func selectIfNeeded() {
    let navigator = appState.navigator
    if !navigator.isKeyboardNavigating && !navigator.isMultiSelectInProgress {
      guard navigator.leadSelection != id else { return }
      navigator.selectWithoutScrolling(id: id)
    } else {
      navigator.hoverSelectionWhileKeyboardNavigating = id
    }
  }
}

extension View {
  func hoverSelectionId(_ id: UUID) -> some View {
    modifier(HoverSelectionModifier(id: id))
  }
}
