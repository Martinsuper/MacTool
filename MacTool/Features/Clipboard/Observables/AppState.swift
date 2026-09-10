import AppKit
import Defaults
import Foundation
import Settings
import SwiftUI

@Observable
@MainActor
final class AppState {
  static let shared = AppState(history: History.shared, footer: Footer())

  let multiSelectionEnabled = false

  var appDelegate: ClipboardController?
  var popup: Popup
  var history: History
  var footer: Footer
  var navigator: NavigationManager
  var preview: SlideoutController

  // Inline-edit state for the preview pane. `editingItemID` is the item whose
  // text is currently being edited; `editDraft` is the working copy.
  var editingItemID: UUID?
  var editDraft: String = ""

  // ⌘K action panel visibility.
  var actionPanelPresented = false
  var activeCollection: ClipboardCollection?

  var searchVisible: Bool {
    if !Defaults[.showSearch] { return false }
    switch Defaults[.searchVisibility] {
    case .always: return true
    case .duringSearch: return !history.searchQuery.isEmpty
    }
  }

  var menuIconText: String {
    // 用 first(where:) 短路命中首个未固定项, 避免 `unpinnedItems` 先 filter 出整个 O(n) 数组只取首元素。
    var title = history.items.first(where: \.isUnpinned)?.text.shortened(to: 100)
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    title.unicodeScalars.removeAll(where: CharacterSet.newlines.contains)
    return title.shortened(to: 20)
  }

  private let about = About()

  init(history: History, footer: Footer) {
    self.history = history
    self.footer = footer
    popup = Popup()
    navigator = NavigationManager(history: history, footer: footer)
    preview = SlideoutController(
      onContentResize: { contentWidth in
        Defaults[.windowSize].width = contentWidth
      },
      onSlideoutResize: { previewWidth in
        Defaults[.previewWidth] = previewWidth
      })
    preview.contentWidth = Defaults[.windowSize].width
    preview.slideoutWidth = Defaults[.previewWidth]
  }

  @MainActor
  func select() {
    if let shortcutPhraseCandidate = navigator.selectedShortcutPhraseCandidate {
      history.select(shortcutPhraseCandidate)
    } else if !navigator.selection.isEmpty {
      if navigator.isMultiSelectInProgress {
        navigator.isManualMultiSelect = false
        history.startPasteStack(selection: &navigator.selection)
      } else {
        history.select(navigator.selection.first)
      }
    } else if let item = footer.selectedItem {
      // TODO: Use item.suppressConfirmation, but it's not updated!
      if item.confirmation != nil, Defaults[.suppressClearAlert] == false {
        item.showConfirmation = true
      } else {
        item.action()
      }
    } else {
      Clipboard.shared.copyToHistory(history.searchQuery)
      history.searchQuery = ""
    }
  }

  @MainActor
  func togglePin() {
    withTransaction(Transaction()) {
      navigator.selection.forEach { _, item in
        history.togglePin(item)
      }
    }
  }

  @MainActor
  func removePasteStack() {
    history.interruptPasteStack()
    navigator.highlightFirst()
  }

  @MainActor
  func deleteSelection() {
    guard let leadItem = navigator.leadHistoryItem else { return }
    let nextUnselectedItem = history.visibleItems.nearest(to: leadItem) { !$0.isSelected }

    withTransaction(Transaction()) {
      navigator.selection.forEach { _, item in
        history.delete(item)
      }
      navigator.select(item: nextUnselectedItem)
    }
  }

  func openAbout() {
    about.openAbout(nil)
  }

  // MARK: - Inline editing

  var editingItem: HistoryItemDecorator? {
    guard let editingItemID else { return nil }
    return navigator.selection.first(where: { $0.id == editingItemID })
      ?? history.item(withID: editingItemID)
  }

  @MainActor
  func beginEditing(_ item: HistoryItemDecorator) {
    guard !item.hasImage else { return }
    editDraft = item.text
    editingItemID = item.id
  }

  @MainActor
  func commitEditing() {
    guard let item = editingItem else {
      cancelEditing()
      return
    }
    history.updateText(item, to: editDraft)
    editingItemID = nil
    editDraft = ""
  }

  @MainActor
  func cancelEditing() {
    editingItemID = nil
    editDraft = ""
  }

  // MARK: - Actions (⌘K panel)

  // Text the action panel operates on: the lead/selected item's text.
  var actionSourceText: String? {
    guard let item = navigator.leadHistoryItem ?? navigator.selection.first,
          !item.hasImage else {
      return nil
    }
    let text = item.text
    return text.isEmpty ? nil : text
  }

  // Apply a transform to the source text and store the RESULT AS A NEW ITEM.
  // Never mutates the original — that's the transform contract.
  @MainActor
  func applyTransform(_ transform: TextTransform) {
    guard let source = actionSourceText else { return }
    guard let result = transform.apply(source), !result.isEmpty else {
      Notifier.notify(body: NSLocalizedString("TransformFailed", tableName: "ActionPanel", comment: ""), sound: nil)
      return
    }
    Clipboard.shared.copyToHistory(result)
    actionPanelPresented = false
  }

  // MARK: - Merge (⌘-click multi-select)

  enum MergeSeparator {
    case newline, comma, space

    var value: String {
      switch self {
      case .newline: return "\n"
      case .comma: return ", "
      case .space: return " "
      }
    }
  }

  @MainActor
  func mergeMarkedItems(separator: MergeSeparator, paste: Bool) {
    let texts = navigator.markedForMerge.compactMap { id in
      history.item(withID: id)?.text
    }.filter { !$0.isEmpty }

    guard texts.count >= 2 else { return }

    let merged = texts.joined(separator: separator.value)
    Clipboard.shared.copyToHistory(merged)
    navigator.clearMergeMarks()
    actionPanelPresented = false

    if paste {
      Clipboard.shared.paste()
    }
  }

  @MainActor
  func openPreferences() {
    // 统一到 MacTool 的单一设置窗口(取代自带的独立 6 页偏好窗)。
    UnifiedSettings.shared.show(.general)
  }

  func quit() {
    NSApp.terminate(self)
  }
}
