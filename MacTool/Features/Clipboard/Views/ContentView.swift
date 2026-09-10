import Defaults
import SwiftUI

/// 菜单栏下拉面板。
///
/// 默认显示紧凑的最近项目；用户可切换到完整历史，从而保留搜索、置顶、预览、
/// 操作面板和页脚命令这些原有能力。
struct ContentView: View {
  @State private var appState = AppState.shared
  @State private var modifierFlags = ModifierFlags()
  @State private var scenePhase: ScenePhase = .background
  @State private var showsCompleteHistory = false
  @State private var selectedCollection: ClipboardCollection?
  @FocusState private var searchFocused: Bool
  @Default(.ignoreEvents) private var ignoreEvents

  private var recentItems: [HistoryItemDecorator] {
    Array(appState.history.unpinnedItems.filter(\.isVisible).prefix(5))
  }

  /// Full history grows with its contents up to a practical maximum. A short
  /// list should not inherit the height used for a long history: that leaves
  /// large blank areas above and below the rows.
  private var completeHistoryHeight: CGFloat {
    let visibleItemCount = appState.history.items.filter(\.isVisible).count
    let displayedRowCount = min(max(visibleItemCount, 6), 18)
    let contentHeight = 190 + CGFloat(displayedRowCount) * Popup.itemHeight
    let maximumHeight = min(Popup.completeHistoryPreferredHeight, appState.popup.maximumExpandedHeight)
    return min(max(Popup.initialContentHeight, contentHeight), maximumHeight)
  }

  var body: some View {
    ZStack {
      #if compiler(>=6.2)
      if #available(macOS 26.0, *) {
        GlassEffectView()
      } else {
        VisualEffectView()
      }
      #else
      VisualEffectView()
      #endif

      KeyHandlingView(searchQuery: $appState.history.searchQuery, searchFocused: $searchFocused) {
        SlideoutView(controller: appState.preview) {
          if showsCompleteHistory {
            CompleteHistoryPanel(
              controller: appState.preview,
              searchQuery: $appState.history.searchQuery,
              searchFocused: $searchFocused,
              minimumHeight: completeHistoryHeight,
              selectedCollection: $selectedCollection,
              onBack: showRecentItems
            )
          } else {
            CompactMenuPanel(
              items: recentItems,
              searchQuery: $appState.history.searchQuery,
              searchFocused: $searchFocused,
              ignoreEvents: $ignoreEvents,
              onSelect: { item in appState.history.select(item) },
              onShowCompleteHistory: showCompleteHistory,
              onOpenQuickAccess: { UnifiedSettings.shared.show(.launcherApps) },
              onOpenSettings: { appState.openPreferences() },
              onClose: { appState.popup.close() }
            )
          }
        } slideout: {
          SlideoutContentView()
        }
        .frame(minHeight: 0)
        .layoutPriority(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .overlay {
      if appState.actionPanelPresented {
        ActionPanelView()
      }
    }
    .animation(.easeInOut(duration: 0.2), value: appState.searchVisible)
    .environment(appState)
    .environment(modifierFlags)
    .environment(\.scenePhase, scenePhase)
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
      if let window = $0.object as? NSWindow,
         let bundleIdentifier = Bundle.main.bundleIdentifier,
         window.identifier == NSUserInterfaceItemIdentifier(bundleIdentifier) {
        scenePhase = .active
        searchFocused = true
        appState.navigator.isKeyboardNavigating = true
        appState.navigator.select(
          item: appState.history.unpinnedItems.first ?? appState.history.pinnedItems.first
        )
        appState.preview.enableAutoOpen()
        appState.preview.resetAutoOpenSuppression()
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) {
      if let window = $0.object as? NSWindow,
         let bundleIdentifier = Bundle.main.bundleIdentifier,
         window.identifier == NSUserInterfaceItemIdentifier(bundleIdentifier) {
        scenePhase = .background
        modifierFlags.flags = []
        appState.navigator.isKeyboardNavigating = true
        appState.preview.cancelAutoOpen()
      }
    }
  }

  private func showCompleteHistory() {
    appState.history.searchQuery = ""
    showsCompleteHistory = true
    searchFocused = true
    appState.appDelegate?.panel.verticallyResize(to: completeHistoryHeight)
  }

  private func showRecentItems() {
    showsCompleteHistory = false
    selectedCollection = nil
    appState.history.searchQuery = ""
    searchFocused = true
  }
}

// MARK: - Compact menu

private struct CompactMenuPanel: View {
  let items: [HistoryItemDecorator]
  @Binding var searchQuery: String
  var searchFocused: FocusState<Bool>.Binding
  @Binding var ignoreEvents: Bool
  let onSelect: (HistoryItemDecorator) -> Void
  let onShowCompleteHistory: () -> Void
  let onOpenQuickAccess: () -> Void
  let onOpenSettings: () -> Void
  let onClose: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        MenuPanelSearch(query: $searchQuery, focused: searchFocused)

        Button(action: onShowCompleteHistory) {
          Image(systemName: "clock.arrow.circlepath")
        }
        .buttonStyle(.borderless)
        .help(menuPanelLocalized("menu_panel_view_all", value: "View Complete History"))
        .accessibilityIdentifier("clipboard-show-full-history")

        Menu {
          Button(menuPanelLocalized("menu_panel_open_settings", value: "Open Settings"), action: onOpenSettings)
          Divider()
          Button(menuPanelLocalized("menu_panel_close", value: "Close Menu"), action: onClose)
        } label: {
          Image(systemName: "gearshape")
        }
        .menuStyle(.borderlessButton)
        .accessibilityIdentifier("clipboard-menu-actions")
      }
      .padding(.horizontal, Popup.horizontalPadding)
      .padding(.top, Popup.verticalPadding)
      .padding(.bottom, 8)

      Divider()

      if items.isEmpty {
        ContentUnavailableView("No recent items", systemImage: "clipboard", description: Text("Copied items appear here."))
          .frame(height: 150)
      } else {
        RecentClipboardSection(items: items, onSelect: onSelect)
      }

      Divider()

      Button(action: onShowCompleteHistory) {
        Label(menuPanelLocalized("menu_panel_view_all", value: "View Complete History"), systemImage: "list.bullet")
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .buttonStyle(.plain)
      .padding(.horizontal, Popup.horizontalPadding)
      .padding(.vertical, 9)
      .accessibilityIdentifier("clipboard-show-full-history-bottom")
    }
    .fixedSize(horizontal: false, vertical: true)
    .reportPopupContentHeight()
    .onChange(of: searchQuery) {
      if !searchQuery.isEmpty {
        onShowCompleteHistory()
      }
    }
    .onMouseMove {
      if AppState.shared.navigator.isKeyboardNavigating {
        AppState.shared.navigator.isKeyboardNavigating = false
      }
    }
  }
}

// MARK: - Complete history

private struct CompleteHistoryPanel: View {
  let controller: SlideoutController
  @Binding var searchQuery: String
  var searchFocused: FocusState<Bool>.Binding
  let minimumHeight: CGFloat
  @Binding var selectedCollection: ClipboardCollection?
  let onBack: () -> Void

  @State private var appState = AppState.shared
  @State private var showingCollections = false

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Button(action: onBack) {
          Label(
            menuPanelLocalized("menu_panel_back_to_recent", value: "Back to Recent"),
            systemImage: "chevron.left"
          )
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .accessibilityLabel(menuPanelLocalized("menu_panel_back_to_recent", value: "Back to Recent"))
        .accessibilityIdentifier("clipboard-back-to-recent")

        Spacer()

        Button {
          showingCollections = true
        } label: {
          Image(systemName: "folder")
        }
        .buttonStyle(.plain)
        .help("Collections")
        .accessibilityIdentifier("clipboard-collections")

        Text(verbatim: selectedCollection?.name ?? menuPanelLocalized("menu_panel_full_history", value: "Clipboard History"))
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("clipboard-full-history-title")
      }
      .padding(.top, Popup.verticalPadding + 2)
      .padding(.horizontal, Popup.horizontalPadding)

      HeaderView(
        controller: controller,
        searchFocused: searchFocused,
        searchAccessibilityIdentifier: "clipboard-full-history-search"
      )

      VStack(alignment: .leading, spacing: 0) {
        if let selectedCollection {
          CollectionItemsView(collection: selectedCollection)
            .frame(maxHeight: .infinity, alignment: .top)
        } else {
          ShortcutPhraseCandidatesView(candidates: appState.history.shortcutPhraseCandidates)

          HistoryListView(
            searchQuery: $searchQuery,
            searchFocused: searchFocused,
            reportsPopupHeight: false
          )
          .frame(maxHeight: .infinity, alignment: .top)
        }

        FooterView(footer: AppState.shared.footer)
      }
      .frame(maxHeight: .infinity, alignment: .top)
      .animation(.default.speed(3), value: AppState.shared.history.items)
      .animation(.default.speed(3), value: AppState.shared.history.pasteStack?.id)
      .padding(.horizontal, Popup.horizontalPadding)
    }
    .frame(minHeight: minimumHeight, maxHeight: .infinity, alignment: .top)
    .reportPopupContentHeight(allowsExpandedHeight: true)
    .sheet(isPresented: $showingCollections) {
      CollectionBrowserView(selectedCollection: $selectedCollection)
    }
    .onChange(of: selectedCollection) {
      appState.activeCollection = selectedCollection
      appState.navigator.select(item: nil)
    }
    .onMouseMove {
      if AppState.shared.navigator.isKeyboardNavigating {
        AppState.shared.navigator.isKeyboardNavigating = false
      }
    }
  }
}

private struct CollectionBrowserView: View {
  @Binding var selectedCollection: ClipboardCollection?
  @Environment(\.dismiss) private var dismiss
  @State private var appState = AppState.shared
  @State private var name = ""
  @State private var editingCollection: ClipboardCollection?
  @State private var editedName = ""

  var body: some View {
    VStack(spacing: 12) {
      HStack {
        Text("Collections")
          .font(.headline)
        Spacer()
        Button("Done") { dismiss() }
      }

      HStack {
        TextField("New collection", text: $name)
        Button("Add") {
          if let collection = appState.history.createCollection(named: name) {
            selectedCollection = collection
            name = ""
          }
        }
        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }

      if appState.history.collections.isEmpty {
        ContentUnavailableView("No collections", systemImage: "folder", description: Text("Create a collection to organize frequent clipboard items."))
      } else {
        List(appState.history.collections) { collection in
          HStack {
            Button {
              selectedCollection = collection
              dismiss()
            } label: {
              HStack {
                Text(collection.name)
                Spacer()
                Text("\(collection.memberships.count)")
                  .foregroundStyle(.secondary)
              }
            }
            .buttonStyle(.plain)

            Menu {
              Button("Rename") {
                editingCollection = collection
                editedName = collection.name
              }
              Button("Delete", role: .destructive) {
                if selectedCollection == collection {
                  selectedCollection = nil
                }
                appState.history.delete(collection)
              }
            } label: {
              Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
          }
        }
      }
    }
    .padding()
    .frame(width: 360, height: 420)
    .alert("Rename collection", isPresented: Binding(
      get: { editingCollection != nil },
      set: { if !$0 { editingCollection = nil } }
    )) {
      TextField("Name", text: $editedName)
      Button("Save") {
        if let editingCollection {
          _ = appState.history.rename(editingCollection, to: editedName)
        }
        editingCollection = nil
      }
      Button("Cancel", role: .cancel) {
        editingCollection = nil
      }
    }
  }
}

private struct CollectionItemsView: View {
  let collection: ClipboardCollection
  @State private var appState = AppState.shared

  var body: some View {
    let items = appState.history.items(in: collection)
    if items.isEmpty {
      ContentUnavailableView("No items", systemImage: "tray", description: Text("Add clipboard history items to this collection."))
    } else {
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
            HistoryItemView(item: item, previous: nil, next: nil, index: index)
          }
        }
      }
    }
  }
}

// MARK: - Header and search

private struct MenuPanelHeader: View {
  var body: some View {
    HStack {
      Text("MacTool")
        .font(.system(size: 16, weight: .semibold, design: .serif))
      Spacer()
      HStack(spacing: 6) {
        Circle()
          .fill(Color.green)
          .frame(width: 6, height: 6)
        Text(verbatim: menuPanelLocalized("menu_panel_status_enabled", value: "Enabled"))
          .font(.system(size: 10, design: .monospaced))
          .foregroundStyle(.secondary)
          .textCase(.uppercase)
      }
    }
    .padding(.top, Popup.verticalPadding)
    .padding(.bottom, 10)
  }
}

private struct MenuPanelSearch: View {
  @Binding var query: String
  var focused: FocusState<Bool>.Binding

  var body: some View {
    SearchFieldView(placeholder: "search_placeholder", query: $query, isFocused: focused.wrappedValue)
      .focused(focused)
      .frame(height: 30)
      .padding(.bottom, 10)
  }
}

// MARK: - Recent clipboard

private struct RecentClipboardSection: View {
  let items: [HistoryItemDecorator]
  let onSelect: (HistoryItemDecorator) -> Void

  var body: some View {
    VStack(spacing: 0) {
      ForEach(items) { item in
        RecentClipboardRow(item: item, onSelect: { onSelect(item) })
      }
    }
    .padding(.vertical, 4)
  }
}

private struct RecentClipboardRow: View {
  let item: HistoryItemDecorator
  let onSelect: () -> Void
  @Environment(AppState.self) private var appState

  private var isSelected: Bool {
    appState.navigator.leadSelection == item.id
  }

  var body: some View {
    Button(action: onSelect) {
      HStack(spacing: 8) {
        AppImageView(appImage: item.applicationImage, size: CGSize(width: 18, height: 18))

        Text(item.title.isEmpty ? item.text : item.title)
          .font(.system(size: 13))
          .lineLimit(1)
          .truncationMode(.tail)

        Spacer(minLength: 0)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .padding(.horizontal, Popup.horizontalPadding)
    .padding(.vertical, 7)
    .background(isSelected ? Color.accentColor.opacity(0.16) : .clear)
  }
}

// MARK: - Shared sizing

private struct PopupContentHeightReporter: ViewModifier {
  @Environment(AppState.self) private var appState
  let allowsExpandedHeight: Bool

  func body(content: Content) -> some View {
    content.onGeometryChange(for: CGFloat.self) { proxy in
      proxy.size.height
    } action: { newHeight in
      updatePopupHeight(newHeight)
    }
  }

  private func updatePopupHeight(_ newHeight: CGFloat) {
    guard newHeight > 0, abs(appState.popup.height - newHeight) > 1 else { return }

    appState.popup.height = newHeight
    guard let panel = appState.appDelegate?.panel, panel.isPresented else { return }
    panel.verticallyResize(to: appState.popup.preferredHeight(
      for: newHeight,
      allowsExpandedHeight: allowsExpandedHeight
    ))
  }
}

private extension View {
  func reportPopupContentHeight(allowsExpandedHeight: Bool = false) -> some View {
    modifier(PopupContentHeightReporter(allowsExpandedHeight: allowsExpandedHeight))
  }
}

private func menuPanelLocalized(_ key: String, value: String) -> String {
  NSLocalizedString(key, value: value, comment: "Menu panel")
}

#Preview {
  ContentView()
    .environment(\.locale, .init(identifier: "en"))
    .modelContainer(Storage.shared.container)
}
