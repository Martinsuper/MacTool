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
  let title = NSLocalizedString("feature_menubar", value: "Hide Menu Bar Icons", comment: "")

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
    guard AppRuntime.shouldRunAppStartupSideEffects else {
      NSLog("Running under UI test; skipping menu-bar icon management and shortcut migration")
      return
    }

    // 一次性迁移旧 MASShortcut 切换热键 → KeyboardShortcuts。
    MenuBarShortcutMigration.migrateIfNeeded()

    if isEnabled {
      start()
    }
  }

  func start() {
    guard !started else { return }
    started = true

    KeyboardShortcuts.onKeyDown(for: .toggleMenuBarIcons) {
      MenuBarIcons.shared.toggle()
    }
    KeyboardShortcuts.enable(.toggleMenuBarIcons)

    // Initialize menu-bar icons and hide at launch if configured.
    MenuBarIcons.shared.showAll()
    MenuBarIcons.shared.hideAtLaunch()
    MenuBarIcons.shared.startSmartRevealMonitoring()
  }

  func stop() {
    guard started else { return }
    started = false
    KeyboardShortcuts.disable(.toggleMenuBarIcons)
    MenuBarIcons.shared.stopSmartRevealMonitoring()
    // Reveal everything so hidden icons aren't stranded while disabled.
    MenuBarIcons.shared.showAll(restartAutoHide: false)
  }

  func openSettings() {
    UnifiedSettings.shared.show(.menuBarGeneral)
  }

  func menuActions() -> [NSMenuItem] {
    let item = NSMenuItem(
      title: NSLocalizedString("menu_toggle_menubar_icons", value: "Show/Hide Menu Bar Icons", comment: ""),
      action: #selector(toggleMenuBarIcons),
      keyEquivalent: ""
    )
    item.target = self
    return [item]
  }

  @objc private func toggleMenuBarIcons() {
    MenuBarIcons.shared.toggle()
  }
}
