import Defaults
import SwiftUI

@Observable
@MainActor
class Footer: ItemsContainer {
  var items: [FooterItem] = []

  var selectedItem: FooterItem? {
    willSet {
      selectedItem?.isSelected = false
      newValue?.isSelected = true
    }
  }

  var suppressClearUnpinnedAlert = Binding<Bool>(
    get: { Defaults[.suppressClearUnpinnedAlert] },
    set: { Defaults[.suppressClearUnpinnedAlert] = $0 }
  )
  var suppressClearAllAlert = Binding<Bool>(
    get: { Defaults[.suppressClearAllAlert] },
    set: { Defaults[.suppressClearAllAlert] = $0 }
  )

  private var showFooter: Bool {
    return Defaults[.showFooter]
  }
  var containerVisible: Bool {
    return showFooter
  }

  init() { // swiftlint:disable:this function_body_length
    items = [
      FooterItem(
        title: "clear",
        shortcuts: [KeyShortcut(key: .delete, modifierFlags: [.command, .option])],
        help: "clear_tooltip",
        confirmation: .init(
          message: "clear_unpinned_alert_message",
          comment: "clear_unpinned_alert_comment",
          confirm: "clear_unpinned_alert_confirm",
          cancel: "clear_alert_cancel"
        ),
        suppressConfirmation: suppressClearUnpinnedAlert
      ) {
        Task { @MainActor in
          AppState.shared.history.clear()
        }
      },
      FooterItem(
        title: "clear_all",
        shortcuts: [KeyShortcut(key: .delete, modifierFlags: [.command, .option, .shift])],
        help: "clear_all_tooltip",
        confirmation: .init(
          message: "clear_all_alert_message",
          comment: "clear_all_alert_comment",
          confirm: "clear_all_alert_confirm",
          cancel: "clear_alert_cancel"
        ),
        suppressConfirmation: suppressClearAllAlert
      ) {
        Task { @MainActor in
          AppState.shared.history.clearAll()
        }
      },
      FooterItem(
        title: "preferences",
        shortcuts: [KeyShortcut(key: .comma)]
      ) {
        Task { @MainActor in
          AppState.shared.openPreferences()
        }
      },
            FooterItem(
                title: "about",
                help: "about_tooltip"
            ) {
                Task { @MainActor in
                    AppState.shared.openAbout()
                }
            },
      FooterItem(
        title: "quit",
                shortcuts: [KeyShortcut(key: .q)],
                help: "quit_tooltip"
            ) {
                Task { @MainActor in
                    AppState.shared.quit()
                }
            }
    ]
  }
}
