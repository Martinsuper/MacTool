// swiftlint:disable file_length

import AppKit.NSRunningApplication
import Defaults
import Foundation
import Logging
import Observation
import Sauce
import Settings
import SwiftData

@Observable
@MainActor
class History: ItemsContainer { // swiftlint:disable:this type_body_length
  static let shared = History()
  let logger = Logging.Logger(label: "com.mactool.MacTool.internal")

  var items: [HistoryItemDecorator] = [] {
    didSet {
      rebuildItemsByID()
    }
  }
  var pasteStack: PasteStack?
  var collections: [ClipboardCollection] = []
  var shortcutPhrases: [ShortcutPhrase] = []

  var shortcutPhraseCandidates: [ShortcutPhraseCandidate] {
    let normalizedQuery = ShortcutPhrase.normalize(searchQuery)
    guard !normalizedQuery.isEmpty else { return [] }
    return shortcutPhrases.first(where: { $0.normalizedTrigger == normalizedQuery })?.sortedCandidates ?? []
  }

  // O(1) id → item lookup, kept in sync with `items`. Used by hover selection
  // which fires on every row the cursor passes over.
  @ObservationIgnored
  private var itemsByID: [UUID: HistoryItemDecorator] = [:]

  private func rebuildItemsByID() {
    itemsByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
  }

  func item(withID id: UUID) -> HistoryItemDecorator? {
    return itemsByID[id]
  }

  var pinnedItems: [HistoryItemDecorator] { items.filter(\.isPinned) }
  var unpinnedItems: [HistoryItemDecorator] { items.filter(\.isUnpinned) }

  var searchQuery: String = "" {
    didSet {
      guard oldValue != searchQuery else { return }

      throttler.throttle { [self] in
        applyFilters()

        if searchQuery.isEmpty {
          AppState.shared.navigator.select(item: unpinnedItems.first)
        } else {
          AppState.shared.navigator.highlightFirst()
        }

        AppState.shared.popup.needsResize = true
      }
    }
  }

  var typeFilter: ClipboardItemType = .all {
    didSet {
      guard oldValue != typeFilter else { return }

      throttler.throttle { [self] in
        applyFilters()
        AppState.shared.navigator.highlightFirst()
        AppState.shared.popup.needsResize = true
      }
    }
  }

  // Single filter pipeline shared by search and type-filter: run the text
  // search over `all`, then keep only items matching the active type facet.
  private func applyFilters() {
    let results = search.search(string: searchQuery, within: all)
    if typeFilter == .all {
      updateItems(results)
    } else {
      updateItems(results.filter { typeFilter.matches($0.object) })
    }
  }

  var pressedShortcutItem: HistoryItemDecorator? {
    guard let event = NSApp.currentEvent else {
      return nil
    }

    let modifierFlags = event.modifierFlags
      .intersection(.deviceIndependentFlagsMask)
      .subtracting(.capsLock)

    guard HistoryItemAction(modifierFlags) != .unknown else {
      return nil
    }

    let key = Sauce.shared.key(for: Int(event.keyCode))
    return items.first { $0.shortcuts.contains(where: { $0.key == key }) }
  }

  private let search = Search()
  private let sorter = Sorter()
  private let throttler = Throttler(minimumDelay: 0.2)

  @ObservationIgnored
  private var sessionLog: [Int: HistoryItem] = [:]

  // The distinction between `all` and `items` is the following:
  // - `all` stores all history items, even the ones that are currently hidden by a search
  // - `items` stores only visible history items, updated during a search
  @ObservationIgnored
  var all: [HistoryItemDecorator] = []

  init() {
    Task {
      for await _ in Defaults.updates(.pasteByDefault, initial: false) {
        updateShortcuts()
      }
    }

    Task {
      for await _ in Defaults.updates(.sortBy, initial: false) {
        try? await load()
      }
    }

    Task {
      for await _ in Defaults.updates(.pinTo, initial: false) {
        try? await load()
      }
    }

    Task {
      for await _ in Defaults.updates(.showSpecialSymbols, initial: false) {
        for item in items {
          updateTitle(item: item, title: item.item.generateTitle())
        }
      }
    }

    Task {
      for await _ in Defaults.updates(.imageMaxHeight, initial: false) {
        for item in items {
          item.cleanupImages()
        }
      }
    }
  }

  @MainActor
  func load() async throws {
    let sortDescriptors = sorter.sortDescriptors()
    let pinnedDescriptor = FetchDescriptor<HistoryItem>(
      predicate: #Predicate { $0.pin != nil },
      sortBy: sortDescriptors
    )
    let unpinnedDescriptor = FetchDescriptor<HistoryItem>(
      predicate: #Predicate { $0.pin == nil },
      sortBy: sortDescriptors
    )
    let unpinned = try Storage.shared.context.fetch(unpinnedDescriptor)
    let protectedItems = unpinned.filter { !$0.memberships.isEmpty }
    let recentItems = unpinned.filter { $0.memberships.isEmpty }.prefix(max(Defaults[.size], 0))
    let results = try Storage.shared.context.fetch(pinnedDescriptor) + protectedItems + recentItems
    all = sorter.sort(results).map { HistoryItemDecorator($0) }
    items = all
    collections = try Storage.shared.context.fetch(FetchDescriptor<ClipboardCollection>(
      sortBy: [SortDescriptor(\ClipboardCollection.name)]
    ))
    try reloadShortcutPhrases()

    trimStoredHistory(to: Defaults[.size])

    updateShortcuts()
    Task {
      AppState.shared.popup.needsResize = true
    }
  }

  func reloadShortcutPhrases() throws {
    shortcutPhrases = try Storage.shared.context.fetch(FetchDescriptor<ShortcutPhrase>(
      sortBy: [SortDescriptor(\ShortcutPhrase.createdAt)]
    ))
    AppState.shared.popup.needsResize = true
  }

  func createCollection(named name: String) -> ClipboardCollection? {
    let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalizedName.isEmpty,
          !collections.contains(where: { $0.name.localizedCaseInsensitiveCompare(normalizedName) == .orderedSame }) else {
      return nil
    }

    let collection = ClipboardCollection(name: normalizedName)
    Storage.shared.context.insert(collection)
    try? Storage.shared.context.save()
    collections.append(collection)
    collections.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    logger.info("Created clipboard collection")
    return collection
  }

  func rename(_ collection: ClipboardCollection, to name: String) -> Bool {
    let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalizedName.isEmpty,
          !collections.contains(where: { $0 != collection && $0.name.localizedCaseInsensitiveCompare(normalizedName) == .orderedSame }) else {
      return false
    }

    collection.name = normalizedName
    collection.updatedAt = .now
    try? Storage.shared.context.save()
    collections.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    return true
  }

  func delete(_ collection: ClipboardCollection) {
    Storage.shared.context.delete(collection)
    try? Storage.shared.context.save()
    collections.removeAll { $0 == collection }
    logger.info("Deleted clipboard collection")
  }

  func add(_ items: [HistoryItemDecorator], to collections: [ClipboardCollection]) {
    guard !items.isEmpty, !collections.isEmpty else { return }

    for collection in collections {
      for item in items where !collection.memberships.contains(where: { $0.historyItem == item.item }) {
        let membership = ClipboardCollectionMembership(collection: collection, historyItem: item.item)
        collection.memberships.append(membership)
        item.item.memberships.append(membership)
        Storage.shared.context.insert(membership)
      }
      collection.updatedAt = .now
    }
    try? Storage.shared.context.save()
    logger.info("Added \(items.count) clipboard items to \(collections.count) collections")
  }

  func remove(_ item: HistoryItemDecorator, from collection: ClipboardCollection) {
    guard let membership = collection.memberships.first(where: { $0.historyItem == item.item }) else { return }
    collection.memberships.removeAll { $0 == membership }
    item.item.memberships.removeAll { $0 == membership }
    Storage.shared.context.delete(membership)
    collection.updatedAt = .now
    try? Storage.shared.context.save()
  }

  func items(in collection: ClipboardCollection) -> [HistoryItemDecorator] {
    let collectionItems = sorter.sort(collection.memberships.compactMap(\.historyItem)).map { historyItem in
      all.first(where: { $0.item == historyItem }) ?? HistoryItemDecorator(historyItem)
    }
    let results = search.search(string: searchQuery, within: collectionItems)
    if typeFilter == .all {
      return results.map(\.object)
    }
    return results.map(\.object).filter { typeFilter.matches($0) }
  }

  @MainActor
  private func limitHistorySize(to maxSize: Int) {
    let unpinned = all.filter { $0.isUnpinned && $0.item.memberships.isEmpty }
    guard maxSize >= 0, unpinned.count > maxSize else { return }
    let excess = Array(unpinned.dropFirst(maxSize))
    let excessIDs = Set(excess.map(\.id))
    excess.forEach { item in
      cleanup(item)
      Storage.shared.context.delete(item.item)
      sessionLog.removeValues { $0 == item.item }
    }
    all.removeAll { excessIDs.contains($0.id) }
    items.removeAll { excessIDs.contains($0.id) }
    Storage.shared.context.processPendingChanges()
    try? Storage.shared.context.save()
  }

  @MainActor
  private func trimStoredHistory(to maxSize: Int) {
    guard maxSize >= 0 else { return }
    let descriptor = FetchDescriptor<HistoryItem>(
      predicate: #Predicate { $0.pin == nil },
      sortBy: sorter.sortDescriptors()
    )
    guard let unpinned = try? Storage.shared.context.fetch(descriptor) else { return }
    let excess = unpinned.filter { $0.memberships.isEmpty }.dropFirst(maxSize)
    guard !excess.isEmpty else { return }
    excess.forEach(Storage.shared.context.delete)
    Storage.shared.context.processPendingChanges()
    try? Storage.shared.context.save()
  }

  @MainActor
  func insertIntoStorage(_ item: HistoryItem) throws {
    logger.info("Inserting item with id '\(item.title)'")
    Storage.shared.context.insert(item)
    Storage.shared.context.processPendingChanges()
    try? Storage.shared.context.save()
  }

  @discardableResult
  @MainActor
  func add(_ item: HistoryItem) -> HistoryItemDecorator {
    if #available(macOS 15.0, *) {
      try? History.shared.insertIntoStorage(item)
    } else {
      // On macOS 14 the history item needs to be inserted into storage directly after creating it.
      // It was already inserted after creation in Clipboard.swift
    }

    var removedItemIndex: Int?
    if let existingHistoryItem = findSimilarItem(item) {
      if isModified(item) == nil {
        item.contents = existingHistoryItem.contents
      }
      item.firstCopiedAt = existingHistoryItem.firstCopiedAt
      item.numberOfCopies += existingHistoryItem.numberOfCopies
      item.pin = existingHistoryItem.pin
      item.title = existingHistoryItem.title
      if !item.fromSelf {
        item.application = existingHistoryItem.application
      }
      for membership in existingHistoryItem.memberships {
        membership.historyItem = item
      }
      logger.info("Removing duplicate item '\(item.title)'")
      Storage.shared.context.delete(existingHistoryItem)
      removedItemIndex = all.firstIndex(where: { $0.item == existingHistoryItem })
      if let removedItemIndex {
        all.remove(at: removedItemIndex)
      }
    } else {
      Task {
        Notifier.notify(body: item.title, sound: .write)
      }
    }

    // Remove exceeding items. Do this after the item is added to avoid removing something
    // if a duplicate was found as then the size already stayed the same.
    limitHistorySize(to: Defaults[.size] - 1)

    sessionLog[Clipboard.shared.changeCount] = item

    var itemDecorator: HistoryItemDecorator
    if let pin = item.pin {
      itemDecorator = HistoryItemDecorator(item, shortcuts: KeyShortcut.create(character: pin))
      // Keep pins in the same place.
      if let removedItemIndex {
        all.insert(itemDecorator, at: removedItemIndex)
      }
    } else {
      itemDecorator = HistoryItemDecorator(item)

      // `all` 始终维持在 sorter.sort 的顺序,故只需线性找插入点,避免每次复制
      // 对全量做两趟排序 + firstIndex。结果与 sorter.sort(all + [item]) 一致。
      let index = sorter.insertionIndex(for: item, into: all.map(\.item))
      all.insert(itemDecorator, at: index)

      items = all
      updateUnpinnedShortcuts()
      AppState.shared.popup.needsResize = true
    }

    return itemDecorator
  }

  @MainActor
  private func withLogging(_ msg: String, _ block: () throws -> Void) rethrows {
    #if DEBUG
    func dataCounts() -> String {
      let historyItemCount = try? Storage.shared.context.fetchCount(FetchDescriptor<HistoryItem>())
      let historyContentCount = try? Storage.shared.context.fetchCount(FetchDescriptor<HistoryItemContent>())
      return "HistoryItem=\(historyItemCount ?? 0) HistoryItemContent=\(historyContentCount ?? 0)"
    }

    logger.info("\(msg) Before: \(dataCounts())")
    #else
    logger.info("\(msg)")
    #endif
    try? block()
    #if DEBUG
    logger.info("\(msg) After: \(dataCounts())")
    #endif
  }

  @MainActor
  func clear() {
    withLogging("Clearing history") {
      let removable = all.filter { $0.isUnpinned && $0.item.memberships.isEmpty }
      removable.forEach(cleanup)
      let removableIDs = Set(removable.map(\.id))
      all.removeAll { removableIDs.contains($0.id) }
      items.removeAll { removableIDs.contains($0.id) }
      sessionLog.removeValues { $0.pin == nil && $0.memberships.isEmpty }
      AppState.shared.navigator.clearMergeMarks()

      removable.forEach { Storage.shared.context.delete($0.item) }
      Storage.shared.context.processPendingChanges()
      try? Storage.shared.context.save()
    }

    Clipboard.shared.clear()
    AppState.shared.popup.close()
    Task {
      AppState.shared.popup.needsResize = true
    }
  }

  @MainActor
  func clearAll() {
    withLogging("Clearing all history") {
      all.forEach { item in
        cleanup(item)
      }
      all.removeAll()
      sessionLog.removeAll()
      items = all
      AppState.shared.navigator.clearMergeMarks()

      try? Storage.shared.context.delete(model: HistoryItem.self)
      Storage.shared.context.processPendingChanges()
      try? Storage.shared.context.save()
    }

    Clipboard.shared.clear()
    AppState.shared.popup.close()
    Task {
      AppState.shared.popup.needsResize = true
    }
  }

  @MainActor
  func delete(_ item: HistoryItemDecorator?) {
    guard let item else { return }

    cleanup(item)
    withLogging("Removing history item") {
      Storage.shared.context.delete(item.item)
      Storage.shared.context.processPendingChanges()
      try? Storage.shared.context.save()
    }

    all.removeAll { $0 == item }
    items.removeAll { $0 == item }
    sessionLog.removeValues { $0 == item.item }
    AppState.shared.navigator.markedForMerge.removeAll { $0 == item.id }

    updateUnpinnedShortcuts()
    Task {
      AppState.shared.popup.needsResize = true
    }
  }

  @MainActor
  private func cleanup(_ item: HistoryItemDecorator) {
    item.cleanupImages()
  }

  // Inline-edit write path. Rewrites the plain-text representation and drops
  // rich-text (rtf/html) so the preview stays WYSIWYG. Edits the record in
  // place — unlike transforms, whose contract is to create a new item.
  @MainActor
  func updateText(_ item: HistoryItemDecorator, to newText: String) {
    let historyItem = item.item
    let stringType = NSPasteboard.PasteboardType.string.rawValue
    let richTypes: Set<String> = [
      NSPasteboard.PasteboardType.rtf.rawValue,
      NSPasteboard.PasteboardType.html.rawValue
    ]
    let newValue = Data(newText.utf8)

    withLogging("Editing history item text") {
      // Drop rich-text representations.
      for content in historyItem.contents where richTypes.contains(content.type) {
        Storage.shared.context.delete(content)
      }
      historyItem.contents.removeAll { richTypes.contains($0.type) }

      // Rewrite (or add) the plain-text representation.
      if let stringContent = historyItem.contents.first(where: { $0.type == stringType }) {
        stringContent.value = newValue
      } else {
        let content = HistoryItemContent(type: stringType, value: newValue)
        historyItem.contents.append(content)
      }

      historyItem.title = historyItem.generateTitle()
      Storage.shared.context.processPendingChanges()
      try? Storage.shared.context.save()
    }

    // Keep decorator + any active search highlight in sync.
    item.title = historyItem.title
    if !searchQuery.isEmpty {
      applyFilters()
    }
    Task {
      AppState.shared.popup.needsResize = true
    }
  }

  private func currentModifierFlags() -> NSEvent.ModifierFlags {
    return NSApp.currentEvent?.modifierFlags
      .intersection(.deviceIndependentFlagsMask)
      .subtracting([.capsLock, .numericPad, .function]) ?? []
  }

  @MainActor
  func select(_ shortcutPhraseCandidate: ShortcutPhraseCandidate) {
    let modifierFlags = currentModifierFlags()
    let action = HistoryItemAction(modifierFlags)
    guard modifierFlags.isEmpty || action != .unknown else { return }

    AppState.shared.popup.close()
    Clipboard.shared.copyShortcutText(shortcutPhraseCandidate.content)

    if modifierFlags.isEmpty {
      if Defaults[.pasteByDefault] {
        Clipboard.shared.paste()
      }
    } else if action != .copy {
      Clipboard.shared.paste()
    }

    Task {
      searchQuery = ""
    }
  }

  @MainActor
  func select(_ item: HistoryItemDecorator?) {
    guard let item else {
      return
    }

    let modifierFlags = currentModifierFlags()

    if modifierFlags.isEmpty {
      AppState.shared.popup.close()
      Clipboard.shared.copy(item.item, removeFormatting: Defaults[.removeFormattingByDefault])
      if Defaults[.pasteByDefault] {
        Clipboard.shared.paste()
      }
    } else {
      switch HistoryItemAction(modifierFlags) {
      case .copy:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item)
      case .paste:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item)
        Clipboard.shared.paste()
      case .pasteWithoutFormatting:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item, removeFormatting: true)
        Clipboard.shared.paste()
      case .unknown:
        return
      }
    }

    Task {
      searchQuery = ""
    }
  }

  @MainActor
  func startPasteStack(selection: inout Selection<HistoryItemDecorator>) {
    guard AppState.shared.multiSelectionEnabled else { return }
    guard let item = selection.first else { return }
    PasteStack.initializeIfNeeded()

    let modifierFlags = currentModifierFlags()

    let stack = PasteStack(items: selection.items, modifierFlags: modifierFlags)
    pasteStack = stack

    logger.info("Initialising PasteStack with \(stack.items.count) items")
    logger.info("Copying \(item.item.title) from PasteStack")

    if modifierFlags.isEmpty {
      AppState.shared.popup.close()
      Clipboard.shared.copy(item.item, removeFormatting: Defaults[.removeFormattingByDefault])
    } else {
      switch HistoryItemAction(modifierFlags) {
      case .copy:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item)
      case .paste:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item)
      case .pasteWithoutFormatting:
        AppState.shared.popup.close()
        Clipboard.shared.copy(item.item, removeFormatting: true)
        Clipboard.shared.paste()
      case .unknown:
        return
      }
    }

    Task {
      searchQuery = ""
    }
  }

  func handlePasteStack() {
    guard let stack = pasteStack else {
      return
    }

    guard let pasted = stack.items.first else {
      pasteStack = nil
      logger.info("PasteStack is empty")
      return
    }

    logger.info("PasteStack pasted \(pasted.item.title)")

    stack.items.removeFirst()

    guard let item = stack.items.first else {
      pasteStack = nil
      logger.info("PasteStack is empty")
      return
    }

    logger.info("Copying \(item.item.title) from PasteStack. \(stack.items.count) items remaining in stack.")

    Task {
      if stack.modifierFlags.isEmpty {
        Clipboard.shared.copy(item.item, removeFormatting: Defaults[.removeFormattingByDefault])
      } else {
        switch HistoryItemAction(stack.modifierFlags) {
        case .copy:
          Clipboard.shared.copy(item.item)
        case .paste:
          Clipboard.shared.copy(item.item)
        case .pasteWithoutFormatting:
          Clipboard.shared.copy(item.item, removeFormatting: true)
        case .unknown:
          return
        }
      }
    }
  }

  func interruptPasteStack() {
    guard pasteStack != nil else {
      return
    }
    logger.info("Interrupting PasteStack")
    pasteStack = nil
  }

  @MainActor
  func togglePin(_ item: HistoryItemDecorator?) {
    guard let item else { return }

    item.togglePin()

    let sortedItems = sorter.sort(all.map(\.item))
    if let currentIndex = all.firstIndex(of: item),
       let newIndex = sortedItems.firstIndex(of: item.item) {
      all.remove(at: currentIndex)
      all.insert(item, at: newIndex)
    }

    items = all

    searchQuery = ""
    updateUnpinnedShortcuts()
    if item.isUnpinned {
      AppState.shared.navigator.scrollTarget = item.id
    }
  }

  @MainActor
  private func findSimilarItem(_ item: HistoryItem) -> HistoryItem? {
    // `all` 是与存储同步的内存全量历史,且此刻尚不含刚插入的 `item`(它稍后才加入 all)。
    // 直接在其上找内容超集,等价于原来"全表 fetch 后 filter supersedes 再排除 item 自身",
    // 但省去每次复制的 FetchDescriptor 全表拉取 + 对每个已存在 item 的 contents 关系 fault。
    if let duplicate = all.first(where: { $0.item.supersedes(item) }) {
      return duplicate.item
    }

    return isModified(item)
  }

  private func isModified(_ item: HistoryItem) -> HistoryItem? {
    if let modified = item.modified, sessionLog.keys.contains(modified) {
      return sessionLog[modified]
    }

    return nil
  }

  private func updateItems(_ newItems: [Search.SearchResult]) {
    items = newItems.map { result in
      let item = result.object
      item.highlight(searchQuery, result.ranges)

      return item
    }

    updateUnpinnedShortcuts()
  }

  private func updateShortcuts() {
    for item in pinnedItems {
      if let pin = item.item.pin {
        item.shortcuts = KeyShortcut.create(character: pin)
      }
    }

    updateUnpinnedShortcuts()
  }

  @MainActor
  private func updateTitle(item: HistoryItemDecorator, title: String) {
    item.title = title
    item.item.title = title
  }

  private func updateUnpinnedShortcuts() {
    let visibleUnpinnedItems = unpinnedItems.filter(\.isVisible)
    // 只对"当前持有快捷键"的项清空,避免给本就为空的项重复赋 [] 触发无效 @Observable 通知
    // (Observation 的 setter 不做相等去重,即便原值已是空数组也会让观察该行的视图失效重绘)。
    for item in visibleUnpinnedItems where !item.shortcuts.isEmpty {
      item.shortcuts = []
    }

    var index = 1
    for item in visibleUnpinnedItems.prefix(9) {
      item.shortcuts = KeyShortcut.create(character: String(index))
      index += 1
    }
  }
}
