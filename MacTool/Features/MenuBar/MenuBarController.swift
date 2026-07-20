import Cocoa
import KeyboardShortcuts
import Settings
import Defaults

/// Menu-bar icon hider feature.
/// Booted by MacToolAppDelegate. The multiple marker NSStatusItems it manages
/// via MenuBarIcons.shared are the core mechanism and are intentionally kept.
final class MenuBarController: NSObject, Feature {
  static private(set) var shared: MenuBarController!

  let id: FeatureID = .menuBar
  let title = "Hide Menu Bar Icons"

  var isEnabled: Bool {
    get { FeatureFlags.isEnabled(.menuBar) }
    set { FeatureFlags.setEnabled(.menuBar, newValue) }
  }

  private var started = false

  override init() {
    super.init()
    MenuBarController.shared = self
  }

  func boot() {
    // 一次性迁移旧 MASShortcut 切换热键 → KeyboardShortcuts。
    MenuBarShortcutMigration.migrateIfNeeded()

    KeyboardShortcuts.onKeyDown(for: .toggleMenuBarIcons) {
      MenuBarIcons.shared.toggle()
    }
    KeyboardShortcuts.enable(.toggleMenuBarIcons)

    if isEnabled {
      start()
    }
  }

  func start() {
    guard !started else { return }
    started = true

    // Initialize menu-bar icons and hide at launch if configured.
    MenuBarIcons.shared.showAll()
    MenuBarIcons.shared.hideAtLaunch()
  }

  func stop() {
    guard started else { return }
    started = false
    // Reveal everything so hidden icons aren't stranded while disabled.
    MenuBarIcons.shared.showAll()
  }

  func openSettings() {
    UnifiedSettings.shared.show(.menuBarGeneral)
  }
}
