import Defaults
import SwiftUI

struct HistoryListView: View {
  @Binding var searchQuery: String
  @FocusState.Binding var searchFocused: Bool
  /// The compact panel owns sizing when this list is embedded in its explicit
  /// complete-history mode. The standalone list keeps the legacy behaviour.
  var reportsPopupHeight: Bool = true

  @Environment(AppState.self) private var appState
  @Environment(ModifierFlags.self) private var modifierFlags
  @Environment(\.scenePhase) private var scenePhase

  @Default(.pinTo) private var pinTo
  @Default(.previewDelay) private var previewDelay
  @Default(.showFooter) private var showFooter

  private var pinnedItems: [HistoryItemDecorator] {
    appState.history.pinnedItems.filter(\.isVisible)
  }
  private var unpinnedItems: [HistoryItemDecorator] {
    appState.history.unpinnedItems.filter(\.isVisible)
  }
  private var showPinsSeparator: Bool {
    pinsVisible && !unpinnedItems.isEmpty
  }

  private var pinsVisible: Bool {
    return !pinnedItems.isEmpty
  }

  private var pasteStackVisible: Bool {
    if let stack = appState.history.pasteStack,
       !stack.items.isEmpty {
      return true
    }
    return false
  }

  private var topPadding: CGFloat {
    return Popup.verticalSeparatorPadding
  }

  private var bottomPadding: CGFloat {
    return showFooter
      ? Popup.verticalSeparatorPadding
      : (Popup.verticalSeparatorPadding - 1)
  }

  private func topSeparator() -> some View {
    Divider()
      .padding(.horizontal, Popup.horizontalSeparatorPadding)
      .padding(.top, Popup.verticalSeparatorPadding)
  }

  @ViewBuilder
  private func bottomSeparator() -> some View {
    Divider()
      .padding(.horizontal, Popup.horizontalSeparatorPadding)
      .padding(.bottom, Popup.verticalSeparatorPadding)
  }

  @ViewBuilder
  private func separator() -> some View {
    Divider()
      .padding(.horizontal, Popup.horizontalSeparatorPadding)
      .padding(.vertical, Popup.verticalSeparatorPadding)
  }

  var body: some View {
    // 各算一次存局部常量: pinnedItems/unpinnedItems 是 O(n) filter 计算属性,
    // 一次 body 求值里会被 pinsVisible / PinsView / 列表等多处引用, 避免重复过滤全量。
    let pinnedItems = pinnedItems
    let unpinnedItems = unpinnedItems
    let pinsVisible = !pinnedItems.isEmpty
    let topPinsVisible = pinTo == .top && pinsVisible
    let bottomPinsVisible = pinTo == .bottom && pinsVisible
    let topSeparatorVisible = topPinsVisible || pasteStackVisible
    let bottomSeparatorVisible = bottomPinsVisible
    let scrollTopPadding = topSeparatorVisible ? Popup.verticalSeparatorPadding : topPadding
    let scrollBottomPadding = bottomSeparatorVisible ? Popup.verticalSeparatorPadding : bottomPadding

    VStack(spacing: 0) {
      // These three regions must share one vertical layout. Previously they
      // were sibling views, so a full-height history panel let the empty top
      // region absorb flexible space and visually centred the item list.
      VStack(spacing: 0) {
        if let stack = appState.history.pasteStack,
           !stack.items.isEmpty {
          PasteStackView(stack: stack)

          if topPinsVisible {
            separator()
          }
        }

        if topPinsVisible {
          PinsView(items: pinnedItems)
        }

        if topSeparatorVisible {
          topSeparator()
        }
      }
      .padding(.top, topSeparatorVisible ? topPadding : 0)
      .readHeight(appState, into: \.popup.extraTopHeight)

      ScrollView {
        ScrollViewReader { proxy in
          MultipleSelectionListView(items: unpinnedItems) { previous, item, next, index in
            HistoryItemView(item: item, previous: previous, next: next, index: index)
          }
          .padding(.top, scrollTopPadding)
          .padding(.bottom, scrollBottomPadding)
          .task(id: appState.navigator.scrollTarget) {
            guard appState.navigator.scrollTarget != nil else { return }

            try? await Task.sleep(for: .milliseconds(10))
            guard !Task.isCancelled else { return }

            if let selection = appState.navigator.scrollTarget {
              proxy.scrollTo(selection)
              appState.navigator.scrollTarget = nil
            }
          }
          .onChange(of: scenePhase) {
            if scenePhase == .active {
              searchFocused = true
              appState.navigator.isKeyboardNavigating = true
              appState.navigator.select(item: appState.history.unpinnedItems.first ?? appState.history.pinnedItems.first)
              appState.preview.enableAutoOpen()
              appState.preview.resetAutoOpenSuppression()
              appState.preview.startAutoOpen()
            } else {
              modifierFlags.flags = []
              appState.navigator.isKeyboardNavigating = true
              appState.preview.cancelAutoOpen()
            }
          }
          // Calculate the total height inside a scroll view.
          .background {
            GeometryReader { geo in
              Color.clear
                .task(id: appState.popup.needsResize) {
                  guard reportsPopupHeight else { return }
                  try? await Task.sleep(for: .milliseconds(10))
                  guard !Task.isCancelled else { return }

                  if appState.popup.needsResize {
                    appState.popup.resize(height: geo.size.height)
                  }
                }
            }
          }
        }
        .contentMargins(.leading, 10, for: .scrollIndicators)
        .contentMargins(.top, scrollTopPadding, for: .scrollIndicators)
        .contentMargins(.bottom, scrollBottomPadding, for: .scrollIndicators)
      }
      .historyContentTopAligned()
      .frame(maxHeight: .infinity, alignment: .top)

      VStack(spacing: 0) {
        if bottomSeparatorVisible {
          bottomSeparator()
        }

        if bottomPinsVisible {
          PinsView(items: pinnedItems)
        }
      }
      .padding(.bottom, bottomSeparatorVisible ? bottomPadding : 0)
      .readHeight(appState, into: \.popup.extraBottomHeight)
    }
    .frame(maxHeight: .infinity, alignment: .top)
  }
}

private extension View {
  /// On macOS 15+ the alignment anchor controls how short scroll content is
  /// positioned inside an expanded viewport. Pinning it to the top keeps a
  /// short history adjacent to the filters instead of vertically centred.
  @ViewBuilder
  func historyContentTopAligned() -> some View {
    if #available(macOS 15.0, *) {
      defaultScrollAnchor(.top, for: .alignment)
    } else {
      defaultScrollAnchor(.top)
    }
  }
}
