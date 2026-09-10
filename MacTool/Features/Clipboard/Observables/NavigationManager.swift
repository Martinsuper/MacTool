import Foundation
import SwiftUI

@Observable
@MainActor
class NavigationManager { // swiftlint:disable:this type_body_length
  private var history: History
  private var footer: Footer

  init(history: History, footer: Footer) {
    self.history = history
    self.footer = footer
  }

  var selection: Selection<HistoryItemDecorator> = Selection() {
    willSet {
      selection.forEach { _, item in item.selectionIndex = -1 }
      newValue.forEach { index, item in item.selectionIndex = index }
    }
    didSet {
      updateMultiSelectActive()
    }
  }

  // Stored mirror of `isMultiSelectInProgress` that only changes when the
  // multi-select state actually flips. Row views observe this instead of
  // `selection` so that single-select hover/scroll doesn't invalidate every
  // visible row.
  var multiSelectActive: Bool = false

  private func updateMultiSelectActive() {
    let newValue = isManualMultiSelect || selection.count > 1
    if multiSelectActive != newValue {
      multiSelectActive = newValue
    }
  }

  var scrollTarget: UUID?

  // Ordered set of items ⌘-clicked for merge. Kept independent of `selection`
  // so the single-select flow is untouched (multi-select is hard-disabled).
  var markedForMerge: [UUID] = []

  func toggleMerge(_ id: UUID) {
    if let index = markedForMerge.firstIndex(of: id) {
      markedForMerge.remove(at: index)
    } else {
      markedForMerge.append(id)
    }
    if let item = history.item(withID: id) {
      item.isMarkedForMerge = markedForMerge.contains(id)
    }
  }

  func clearMergeMarks() {
    for id in markedForMerge {
      history.item(withID: id)?.isMarkedForMerge = false
    }
    markedForMerge.removeAll()
  }

  var selectedShortcutPhraseCandidate: ShortcutPhraseCandidate?

  var leadSelection: UUID? {
    if let candidate = selectedShortcutPhraseCandidate {
      return candidate.id
    }
    if let item = leadHistoryItem {
      return item.id
    }
    if let footerItem = footer.selectedItem {
      return footerItem.id
    }
    return history.pasteStack?.id
  }
  private(set) var leadHistoryItem: HistoryItemDecorator? {
    didSet {
      guard oldValue?.id != leadHistoryItem?.id else { return }

      let preview = AppState.shared.preview
      if leadHistoryItem != nil {
        preview.resetAutoOpenSuppression()
        preview.startAutoOpen()
      } else {
        preview.cancelAutoOpen()
      }
    }
  }

  var pasteStackSelected: Bool {
    return leadSelection != nil && leadSelection == history.pasteStack?.id
  }

  var isManualMultiSelect: Bool = false {
    didSet {
      updateMultiSelectActive()
    }
  }
  var isMultiSelectInProgress: Bool {
    return isManualMultiSelect || selection.count > 1
  }

  var hoverSelectionWhileKeyboardNavigating: UUID?
  var isKeyboardNavigating: Bool = true {
    didSet {
      if !isKeyboardNavigating && !isMultiSelectInProgress,
         let hoverSelection = hoverSelectionWhileKeyboardNavigating {
        hoverSelectionWhileKeyboardNavigating = nil
        selectWithoutScrolling(id: hoverSelection)
      }
    }
  }

  private func scroll(to id: UUID?, item: HistoryItemDecorator? = nil) {
    scrollTarget = id
  }

  func select(id: UUID) {
    if let candidate = history.shortcutPhraseCandidates.first(where: { $0.id == id }) {
      select(shortcutPhraseCandidate: candidate)
    } else if let item = history.item(withID: id) {
      select(item: item, footerItem: nil)
    } else if let item = footer.items.first(where: { $0.id == id }) {
      select(item: nil, footerItem: item)
    } else {
      select(item: nil, footerItem: nil)
    }
  }

  func select(item: HistoryItemDecorator? = nil, footerItem: FooterItem? = nil) {
    withTransaction(Transaction()) {
      selectWithoutScrolling(item: item, footerItem: footerItem)
      scroll(to: item?.id, item: item)
    }
  }

  func select(shortcutPhraseCandidate: ShortcutPhraseCandidate) {
    withTransaction(Transaction()) {
      selectedShortcutPhraseCandidate = shortcutPhraseCandidate
      leadHistoryItem = nil
      selection = .init()
      footer.selectedItem = nil
      scrollTarget = shortcutPhraseCandidate.id
    }
  }

  func isSelected(_ shortcutPhraseCandidate: ShortcutPhraseCandidate) -> Bool {
    return selectedShortcutPhraseCandidate?.id == shortcutPhraseCandidate.id
  }

  func addToSelection(item: HistoryItemDecorator) {
    var newSelectionState = selection

    if item.isSelected {
      if newSelectionState.count <= 1 {
        isManualMultiSelect = !isManualMultiSelect
      } else {
        newSelectionState.remove(item)
      }
    } else {
      newSelectionState.add(item)
    }

    withTransaction(Transaction()) {
      selection = newSelectionState
      leadHistoryItem = item
      scrollTarget = leadSelection
    }
  }

  func extendSelection(
    from fromItem: HistoryItemDecorator,
    to toItem: HistoryItemDecorator,
    isRange: Bool
  ) {
    var newSelectionState = selection

    if isRange {
      if let itemRange = history.visibleItems.between(
        from: fromItem,
        to: toItem,
        inOrder: false
      ) {
        newSelectionState = Selection(items: itemRange)
      }
    } else {
      if toItem.isSelected {
        newSelectionState.remove(fromItem)
      } else {
        newSelectionState.add(toItem)
      }
    }

    withTransaction(Transaction()) {
      selection = newSelectionState
      leadHistoryItem = toItem
      scrollTarget = leadSelection
    }
  }

  func selectWithoutScrolling(id: UUID) {
    if let stack = history.pasteStack,
       stack.id == id {
      selectWithoutScrolling(item: nil, footerItem: nil)
    } else if let candidate = history.shortcutPhraseCandidates.first(where: { $0.id == id }) {
      select(shortcutPhraseCandidate: candidate)
    } else if let item = history.item(withID: id) {
      if !isMultiSelectInProgress {
        selectWithoutScrolling(item: item, footerItem: nil)
      }
    } else if let item = footer.items.first(where: { $0.id == id }) {
      selectWithoutScrolling(item: nil, footerItem: item)
    } else {
      selectWithoutScrolling(item: nil, footerItem: nil)
    }
  }

  func selectWithoutScrolling(
    item: HistoryItemDecorator? = nil,
    footerItem: FooterItem? = nil
  ) {
    if let item = item {
      selectInHistory(item)
    } else if let footerItem = footerItem {
      selectInFooter(footerItem)
    } else {
      selectedShortcutPhraseCandidate = nil
      leadHistoryItem = nil
      selection = .init()
      footer.selectedItem = nil
    }
  }

  private func selectInHistory(_ item: HistoryItemDecorator) {
    selectedShortcutPhraseCandidate = nil
    leadHistoryItem = item
    selection = .init(items: [item])
    footer.selectedItem = nil
  }

  private func selectInFooter(_ item: FooterItem) {
    selectedShortcutPhraseCandidate = nil
    leadHistoryItem = nil
    if !isMultiSelectInProgress {
      selection = .init()
    }
    footer.selectedItem = item
  }

  private func selectFromKeyboardNavigation(
    item: HistoryItemDecorator? = nil,
    footerItem: FooterItem? = nil
  ) {
    isKeyboardNavigating = true
    isManualMultiSelect = false
    select(item: item, footerItem: footerItem)
  }

  private func extendHistorySelectionFromKeyboardNavigation(
    from fromItem: HistoryItemDecorator,
    to toItem: HistoryItemDecorator,
    isRange: Bool
  ) {
    isKeyboardNavigating = true
    extendSelection(from: fromItem, to: toItem, isRange: isRange)
  }

  func highlightFirst() {
    if let candidate = history.shortcutPhraseCandidates.first {
      isKeyboardNavigating = true
      isManualMultiSelect = false
      select(shortcutPhraseCandidate: candidate)
    } else if let item = history.firstVisibleItem {
      selectFromKeyboardNavigation(item: item)
    } else {
      selectFromKeyboardNavigation(item: nil)
    }
  }

  func highlightPrevious() {
    guard let lead = leadSelection else { return }

    if let candidateIndex = history.shortcutPhraseCandidates.firstIndex(where: { $0.id == lead }) {
      if candidateIndex > 0 {
        select(shortcutPhraseCandidate: history.shortcutPhraseCandidates[candidateIndex - 1])
      } else {
        highlightFirst()
      }
    } else if let historyItem = history.firstVisibleItem(where: { $0.id == lead }) {
      if let nextItem = history.visibleItem(before: historyItem) {
        selectFromKeyboardNavigation(item: nextItem)
      } else if let candidate = history.shortcutPhraseCandidates.last {
        select(shortcutPhraseCandidate: candidate)
      } else if history.pasteStack != nil {
        selectWithoutScrolling(item: nil)
      } else {
        highlightFirst()
      }
    } else if let footerItem = footer.firstVisibleItem(where: { $0.id == lead }) {
      if let nextItem = footer.visibleItem(before: footerItem) {
        selectFromKeyboardNavigation(footerItem: nextItem)
      } else if let nextItem = history.lastVisibleItem {
        selectFromKeyboardNavigation(item: nextItem)
      } else if let candidate = history.shortcutPhraseCandidates.last {
        select(shortcutPhraseCandidate: candidate)
      }
    }
  }

  func highlightNext(allowCycle: Bool = false) {
    guard let lead = leadSelection else { return }

    if leadSelection == history.pasteStack?.id {
      highlightFirst()
      return
    }

    if let candidateIndex = history.shortcutPhraseCandidates.firstIndex(where: { $0.id == lead }) {
      if candidateIndex + 1 < history.shortcutPhraseCandidates.count {
        select(shortcutPhraseCandidate: history.shortcutPhraseCandidates[candidateIndex + 1])
      } else if let item = history.firstVisibleItem {
        selectFromKeyboardNavigation(item: item)
      } else if let item = footer.firstVisibleItem {
        selectFromKeyboardNavigation(footerItem: item)
      } else if allowCycle {
        highlightFirst()
      }
    } else if let historyItem = history.firstVisibleItem(where: { $0.id == lead }) {
      if let nextItem = history.visibleItem(after: historyItem) {
        selectFromKeyboardNavigation(item: nextItem)
      } else if let nextItem = footer.firstVisibleItem {
        selectFromKeyboardNavigation(footerItem: nextItem)
      } else if allowCycle {
        highlightFirst()
      }
    } else if let footerItem = footer.firstVisibleItem(where: { $0.id == lead }) {
      if let nextItem = footer.visibleItem(after: footerItem) {
        selectFromKeyboardNavigation(footerItem: nextItem)
      } else if let nextItem = footer.firstVisibleItem {
        selectFromKeyboardNavigation(footerItem: nextItem)
      } else if allowCycle {
        highlightFirst()
      }
    }
  }

  func highlightLast() {
    guard let lead = leadSelection else { return }

    if let historyItem = history.firstVisibleItem(where: { $0.id == lead }) {
      if historyItem == history.lastVisibleItem,
         let nextItem = footer.firstVisibleItem {
        selectFromKeyboardNavigation(footerItem: nextItem)
      } else {
        selectFromKeyboardNavigation(item: history.lastVisibleItem)
      }
    } else if footer.selectedItem != nil {
      selectFromKeyboardNavigation(footerItem: footer.lastVisibleItem)
    } else if let item = footer.firstVisibleItem {
      selectFromKeyboardNavigation(footerItem: item)
    } else if let item = history.lastVisibleItem {
      selectFromKeyboardNavigation(item: item)
    } else if let candidate = history.shortcutPhraseCandidates.last {
      select(shortcutPhraseCandidate: candidate)
    }
  }

  func extendHighlightToNext() {
    if let leadSelection,
       let leadItem = history.firstVisibleItem(where: {$0.id == leadSelection}) {
      guard let nextItem = history.visibleItem(after: leadItem) else { return }
      extendHistorySelectionFromKeyboardNavigation(from: leadItem, to: nextItem, isRange: false)
    } else {
      highlightNext()
    }
  }

  func extendHighlightToPrevious() {
    if let leadSelection,
       let leadItem = history.firstVisibleItem(where: {$0.id == leadSelection}) {
      guard let nextItem = history.visibleItem(before: leadItem) else { return }
      extendHistorySelectionFromKeyboardNavigation(from: leadItem, to: nextItem, isRange: false)
    } else {
      highlightPrevious()
    }
  }

  func extendHighlightToFirst() {
    if let leadSelection,
       let leadItem = history.firstVisibleItem(where: {$0.id == leadSelection}) {
      guard let nextItem = history.firstVisibleItem else { return }
      extendHistorySelectionFromKeyboardNavigation(from: leadItem, to: nextItem, isRange: true)
    } else {
      highlightFirst()
    }
  }

  func extendHighlightToLast() {
    if let leadSelection,
       let leadItem = history.firstVisibleItem(where: {$0.id == leadSelection}) {
      guard let nextItem = history.lastVisibleItem else { return }
      extendHistorySelectionFromKeyboardNavigation(from: leadItem, to: nextItem, isRange: true)
    } else {
      highlightFirst()
    }
  }

}
