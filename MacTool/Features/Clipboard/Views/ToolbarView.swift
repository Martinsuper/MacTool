import Defaults
import KeyboardShortcuts
import SwiftUI

private struct KeyboardShortcutHelpModifier: ViewModifier {
  let name: KeyboardShortcuts.Name
  let key: String
  let tableName: String
  let comment: String = ""
  let replacementKey: String

  func body(content: Content) -> some View {
    if let shortcut = KeyboardShortcuts.Shortcut(name: name) {
      content
        .help(
          Text(
            NSLocalizedString(key, tableName: tableName, comment: comment)
              .replacingOccurrences(
                of: "{\(replacementKey)}",
                with: shortcut.description
              )
          )
        )
    } else {
      content
    }
  }
}

struct ToolbarButton<Label: View>: View {
  @Environment(AppState.self) private var appState

  let action: @MainActor () -> Void
  let label: () -> Label

  var body: some View {
    Button(action: action) {
      label()
    }
    .buttonStyle(.plain)
    .frame(height: 23)
    .onHover(perform: { inside in
      if let window = appState.appDelegate?.panel {
        window.isMovableByWindowBackground = !inside
      }
    })
  }

  func shortcutKeyHelp(
    name: KeyboardShortcuts.Name,
    key: String,
    tableName: String,
    replacementKey: String
  ) -> some View {
    self.modifier(
      KeyboardShortcutHelpModifier(
        name: name,
        key: key,
        tableName: tableName,
        replacementKey: replacementKey
      )
    )
  }

}

struct ToolbarView: View {
  @State private var appState = AppState.shared

  @Namespace var unionNamespace
  @State private var showingCollections = false

  enum Section: Hashable {
    case itemOptions
  }

  private var shouldUnpin: Bool {
    return appState.navigator.selection.items.allSatisfy { $0.isPinned }
  }

  private var pinActionDisabled: Bool {
    return appState.navigator.selection.items.contains { $0.isPinned }
      && appState.navigator.selection.items.contains { !$0.isPinned }
  }

  private var selectedImageItem: HistoryItemDecorator? {
    guard appState.navigator.selection.count == 1,
          let item = appState.navigator.selection.first,
          item.hasImage else {
      return nil
    }

    return item
  }

  private var selectedImageText: String? {
    guard let item = selectedImageItem else {
      return nil
    }

    let text = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : item.title
  }

  // Single, non-image selection is editable in place.
  private var editableItem: HistoryItemDecorator? {
    guard appState.navigator.selection.count == 1,
          let item = appState.navigator.selection.first,
          !item.hasImage else {
      return nil
    }
    return item
  }

  private var isEditing: Bool {
    appState.editingItemID != nil
  }

  private var mergeCount: Int {
    appState.navigator.markedForMerge.count
  }

  var body: some View {
    HStack {
      if mergeCount >= 2 {
        Menu {
          Button("Newlines") { appState.mergeMarkedItems(separator: .newline, paste: false) }
          Button("Commas") { appState.mergeMarkedItems(separator: .comma, paste: false) }
          Button("Spaces") { appState.mergeMarkedItems(separator: .space, paste: false) }
          Divider()
          Button("Paste (newlines)") { appState.mergeMarkedItems(separator: .newline, paste: true) }
          Button("Clear marks") { appState.navigator.clearMergeMarks() }
        } label: {
          HStack(spacing: 3) {
            Image(systemName: "arrow.triangle.merge")
            Text(verbatim: "\(mergeCount)")
          }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(Text("MergePaste", tableName: "PreviewItemView"))

        Spacer()
      }

      if isEditing {
        Spacer()
        ToolbarButton {
          appState.commitEditing()
        } label: {
          Image(systemName: "checkmark")
        }
        .help(Text("SaveEdit", tableName: "PreviewItemView"))

        ToolbarButton {
          appState.cancelEditing()
        } label: {
          Image(systemName: "xmark")
        }
        .help(Text("CancelEdit", tableName: "PreviewItemView"))
      } else if !appState.navigator.selection.isEmpty {
        Spacer()

        if let editableItem {
          ToolbarButton {
            appState.beginEditing(editableItem)
          } label: {
            Image(systemName: "pencil")
          }
          .help(Text("EditItem", tableName: "PreviewItemView"))

          ToolbarButton {
            appState.actionPanelPresented = true
          } label: {
            Image(systemName: "wand.and.stars")
          }
          .help(Text("RunAction", tableName: "PreviewItemView"))
        }

        if let activeCollection = appState.activeCollection {
          ToolbarButton {
            for item in appState.navigator.selection.items {
              appState.history.remove(item, from: activeCollection)
            }
          } label: {
            Image(systemName: "folder.badge.minus")
          }
          .help("Remove from collection")
        }

        Menu {
          if appState.history.collections.isEmpty {
            Text("No collections")
          } else {
            ForEach(appState.history.collections) { collection in
              Button(collection.name) {
                appState.history.add(appState.navigator.selection.items, to: [collection])
              }
            }
          }
        } label: {
          Image(systemName: "folder.badge.plus")
        }
        .menuStyle(.borderlessButton)
        .help("Add to collection")

        if selectedImageItem != nil {
          ToolbarButton {
            guard let selectedImageText else { return }
            Clipboard.shared.copyToHistory(selectedImageText)
          } label: {
            Image(systemName: "text.viewfinder")
          }
          .help(Text("CopyExtractedText", tableName: "PreviewItemView"))
          .disabled(selectedImageText == nil)
        }

        ToolbarButton {
          withAnimation {
            appState.togglePin()
          }
        } label: {
          if (appState.navigator.selection.items.allSatisfy { $0.isPinned }) {
            Image(systemName: "pin.slash")
          } else {
            Image(systemName: "pin")
          }
        }
        .shortcutKeyHelp(
          name: .pin,
          key: shouldUnpin ? "UnpinKey" : "PinKey",
          tableName: "PreviewItemView",
          replacementKey: "pinKey"
        )
        .disabled(pinActionDisabled)

        ToolbarButton {
          appState.deleteSelection()
        } label: {
          Image(systemName: "trash")
        }
        .shortcutKeyHelp(
          name: .delete,
          key: "DeleteKey",
          tableName: "PreviewItemView",
          replacementKey: "deleteKey"
        )
      }

      if appState.navigator.pasteStackSelected {
        ToolbarButton {
          appState.removePasteStack()
        } label: {
          Image(systemName: "stop")
        }
      }
    }
  }
}
