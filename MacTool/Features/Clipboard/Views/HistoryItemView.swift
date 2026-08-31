import Defaults
import SwiftUI

struct HistoryItemView: View {
  @Bindable var item: HistoryItemDecorator
  var previous: HistoryItemDecorator?
  var next: HistoryItemDecorator?
  var index: Int

  private var visualIndex: Int? {
    if appState.navigator.multiSelectActive && item.selectionIndex >= 0 {
      return item.selectionIndex
    }
    return nil
  }

  private var selectionAppearance: SelectionAppearance {
    let previousSelected = previous?.isSelected ?? false
    let nextSelected = next?.isSelected ?? false
    switch (previousSelected, nextSelected) {
    case (true, false):
      return .topConnection
    case (false, true):
      return .bottomConnection
    case (true, true):
      return .topBottomConnection
    default:
      return .none
    }
  }

  @Default(.showHexColorSwatch) private var showHexColorSwatch
  @Environment(AppState.self) private var appState

  private var colorSwatchImage: NSImage? {
    guard showHexColorSwatch else { return nil }
    return item.colorSwatch
  }

  var body: some View {
    #if DEBUG
    let t0 = Date()
    defer {
      let ms = Date().timeIntervalSince(t0) * 1000
      if ms > 30 {
        probeLog("[PerfProbe] HistoryItemView.body \(Int(ms))ms (index=\(index), hasImage=\(item.hasImage))")
      }
    }
    #endif
    return ListItemView(
      id: item.id,
      selectionId: item.id,
      appIcon: item.applicationImage,
      image: item.thumbnailImage,
      accessoryImage: item.thumbnailImage != nil ? nil : colorSwatchImage,
      attributedTitle: item.attributedTitle,
      shortcuts: item.shortcuts,
      isSelected: item.isSelected,
      selectionIndex: visualIndex,
      isMarkedForMerge: item.isMarkedForMerge,
      selectionAppearance: selectionAppearance
    ) {
      Text(verbatim: item.title)
    }
    .accessibilityIdentifier("clipboard-history-item-\(index)")
    .onAppear {
      item.ensureThumbnailImage()
    }
    .onTapGesture {
      if NSEvent.modifierFlags.contains(.command) {
        // ⌘-click marks items for merge (independent of the disabled
        // multi-select selection model).
        appState.navigator.toggleMerge(item.id)
      } else {
        Task {
          appState.history.select(item)
        }
      }
    }
  }
}
