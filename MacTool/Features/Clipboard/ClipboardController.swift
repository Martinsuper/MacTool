import Defaults
import KeyboardShortcuts
import SwiftUI

/// Clipboard manager feature.
/// No longer the NSApplicationDelegate — booted by MacToolAppDelegate and
/// anchored to the shared control status-bar button.
@MainActor
final class ClipboardController: NSObject, Feature {
  let id: FeatureID = .clipboard
  let title = NSLocalizedString("feature_clipboard", value: "Clipboard History", comment: "")

  var isEnabled: Bool {
    get { FeatureFlags.isEnabled(.clipboard) }
    set { FeatureFlags.setEnabled(.clipboard, newValue) }
  }

  // nonisolated so Popup/SlideoutController (nonisolated) can read it, exactly
  // as they did against the original AppDelegate.panel.
  private var storedPanel: FloatingPanel<ContentView>?
  var panel: FloatingPanel<ContentView> {
    if let storedPanel { return storedPanel }
    precondition(Thread.isMainThread)
    let panel = FloatingPanel(
      contentRect: NSRect(origin: .zero, size: Defaults[.windowSize]),
      identifier: Bundle.main.bundleIdentifier ?? "com.mactool.MacTool",
      statusBarButton: statusBarButton,
      onClose: { AppState.shared.popup.reset() }
    ) {
      ContentView()
    }
    storedPanel = panel
    return panel
  }

  /// The shared control status-bar button the popup anchors against.
  /// Set by MacToolAppDelegate before boot().
  weak var statusBarButton: NSStatusBarButton?

  private var started = false
  private var checkIntervalUpdatesTask: Task<Void, Never>?
  private var historyLoadTask: Task<Void, Never>?
  private var historyLoaded = false

  func boot() {
    // Bridge FloatingPanel via AppState.
    AppState.shared.appDelegate = self

    guard AppRuntime.shouldRunAppStartupSideEffects else {
      NSLog("Running under UI test; skipping clipboard monitoring and shortcut migration")
      return
    }

    migrateUserDefaults()
    disableUnusedGlobalHotkeys()

    if isEnabled {
      start()
    }
  }

  func start() {
    guard !started else { return }
    started = true
    KeyboardShortcuts.enable(.popup)

    Clipboard.shared.onNewCopy { History.shared.add($0) }
    Clipboard.shared.start()

    checkIntervalUpdatesTask?.cancel()
    checkIntervalUpdatesTask = Task { [weak self] in
      for await _ in Defaults.updates(.clipboardCheckInterval, initial: false) {
        guard !Task.isCancelled, self?.started == true else { continue }
        Clipboard.shared.restart()
      }
    }
  }

  func stop() {
    guard started else { return }
    started = false
    checkIntervalUpdatesTask?.cancel()
    checkIntervalUpdatesTask = nil
    Clipboard.shared.stop()
    storedPanel?.close()
    KeyboardShortcuts.disable(.popup)
  }

  /// Toggle the clipboard popup. Called on left-click of the control icon
  /// and from the right-click menu's "Show Clipboard History" entry.
  @objc func togglePopup() {
    guard isEnabled else { return }
    panel.toggle(height: AppState.shared.popup.height, at: .statusItem)
    loadHistoryIfNeeded()
  }

  private func loadHistoryIfNeeded() {
    guard !historyLoaded, historyLoadTask == nil else { return }
    historyLoadTask = Task { [weak self] in
      await Task.yield()
      do {
        try await History.shared.load()
        self?.historyLoaded = true
      } catch {
        History.shared.logger.error("Unable to load clipboard history: \(error)")
      }
      self?.historyLoadTask = nil
    }
  }

  func openSettings() {
    UnifiedSettings.shared.show(.general)
  }

  func menuActions() -> [NSMenuItem] {
    let item = NSMenuItem(
      title: NSLocalizedString("menu_show_clipboard", value: "Show Clipboard History", comment: ""),
      action: #selector(togglePopup),
      keyEquivalent: ""
    )
    item.target = self
    return [item]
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
    if Defaults[.migrations]["2026-08-28-split-clear-confirmation"] != true {
      Defaults[.suppressClearUnpinnedAlert] = Defaults[.suppressClearAlert]
      Defaults[.migrations]["2026-08-28-split-clear-confirmation"] = true
    }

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
