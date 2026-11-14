import AppKit

/// A single MacTool feature (Clipboard, Scroll, Launcher, Menu Bar).
/// Each wraps one of the four merged apps and is booted by MacToolAppDelegate.
/// `@MainActor`: all feature lifecycle runs on the main thread, matching the
/// implicit isolation the wrapped apps had as NSApplicationDelegates.
@MainActor
protocol Feature: AnyObject {
  var id: FeatureID { get }
  var title: String { get }

  /// Whether the user has this feature enabled. Backed by UserDefaults.
  var isEnabled: Bool { get set }

  /// Called once at launch after the control icon exists. Should be a no-op
  /// if `isEnabled` is false; the delegate calls `start()`/`stop()` on toggle.
  func boot()
  func start()
  func stop()

  /// Whether this feature has its own settings UI to open from the menu.
  var hasSettings: Bool { get }

  /// Open this feature's native settings window.
  func openSettings()

  /// Menu items this feature contributes to the right-click control menu.
  /// Only asked while `isEnabled`; return `[]` for no entries. Items are built
  /// fresh on every menu open, so toggle state and dynamic titles stay current.
  func menuActions() -> [NSMenuItem]

  /// Called on app termination so the feature can flush state / release taps.
  func applicationWillTerminate()
}

extension Feature {
  var hasSettings: Bool { true }
  func menuActions() -> [NSMenuItem] { [] }
  func applicationWillTerminate() {}
}

enum FeatureID: String, CaseIterable {
  case clipboard
  case scroll
  case launcher
  case menuBar
  case screenshot

  var enabledDefaultsKey: String { "feature.\(rawValue).enabled" }
}
