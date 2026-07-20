import Defaults
import KeyboardShortcuts
import SwiftUI

/// Clipboard manager feature.
/// No longer the NSApplicationDelegate — booted by MacToolAppDelegate and
/// anchored to the shared control status-bar button.
@MainActor
final class ClipboardController: NSObject, Feature {
  let id: FeatureID = .clipboard
  let title = "Clipboard History"

  var isEnabled: Bool {
    get { FeatureFlags.isEnabled(.clipboard) }
    set { FeatureFlags.setEnabled(.clipboard, newValue) }
  }

  // nonisolated so Popup/SlideoutController (nonisolated) can read it, exactly
  // as they did against the original AppDelegate.panel.
  nonisolated(unsafe) var panel: FloatingPanel<ContentView>!

  /// The shared control status-bar button the popup anchors against.
  /// Set by MacToolAppDelegate before boot().
  weak var statusBarButton: NSStatusBarButton?

  private var started = false

  func boot() {
    // Bridge FloatingPanel via AppState.
    AppState.shared.appDelegate = self

    migrateUserDefaults()
    disableUnusedGlobalHotkeys()

    panel = FloatingPanel(
      contentRect: NSRect(origin: .zero, size: Defaults[.windowSize]),
      identifier: Bundle.main.bundleIdentifier ?? "com.mactool.MacTool",
      statusBarButton: statusBarButton,
      onClose: { AppState.shared.popup.reset() }
    ) {
      ContentView()
    }

    if isEnabled {
      start()
    }
  }

  func start() {
    guard !started else { return }
    started = true

    Clipboard.shared.onNewCopy { History.shared.add($0) }
    Clipboard.shared.start()

    Task {
      for await _ in Defaults.updates(.clipboardCheckInterval, initial: false) {
        Clipboard.shared.restart()
      }
    }
  }

  func stop() {
    guard started else { return }
    started = false
    Clipboard.shared.stop()
    panel?.close()
  }

  /// Toggle the clipboard popup. Called on left-click of the control icon.
  func togglePopup() {
    guard isEnabled else { return }
    panel.toggle(height: AppState.shared.popup.height, at: .statusItem)
  }

  func openSettings() {
    UnifiedSettings.shared.show(.general)
  }

  func clearOnQuitIfNeeded() {
    if Defaults[.clearOnQuit] {
      AppState.shared.history.clear()
    }
  }

  func applicationWillTerminate() {
    clearOnQuitIfNeeded()
  }

  private func migrateUserDefaults() {
    if Defaults[.migrations]["2024-07-01-version-2"] != true {
      // Start 2.x from scratch.
      Defaults.reset(.migrations)

      // Inverse hide* configuration keys.
      Defaults[.showFooter] = !UserDefaults.standard.bool(forKey: "hideFooter")
      Defaults[.showSearch] = !UserDefaults.standard.bool(forKey: "hideSearch")
      Defaults[.showTitle] = !UserDefaults.standard.bool(forKey: "hideTitle")
      UserDefaults.standard.removeObject(forKey: "hideFooter")
      UserDefaults.standard.removeObject(forKey: "hideSearch")
      UserDefaults.standard.removeObject(forKey: "hideTitle")

      Defaults[.migrations]["2024-07-01-version-2"] = true
    }
  }

  private func disableUnusedGlobalHotkeys() {
    let names: [KeyboardShortcuts.Name] = [.delete, .pin]
    KeyboardShortcuts.disable(names)

    NotificationCenter.default.addObserver(
      forName: Notification.Name("KeyboardShortcuts_shortcutByNameDidChange"),
      object: nil,
      queue: nil
    ) { notification in
      if let name = notification.userInfo?["name"] as? KeyboardShortcuts.Name, names.contains(name) {
        KeyboardShortcuts.disable(name)
      }
    }
  }
}
