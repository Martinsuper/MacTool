import AppKit
import PluginSDK

/// A single MacTool feature (Clipboard, Scroll, Launcher, Screenshot).
/// The composition root adapts these features to the plugin lifecycle.
/// `@MainActor`: all feature lifecycle runs on the main thread, matching the
/// implicit isolation the wrapped apps had as NSApplicationDelegates.
@MainActor
protocol Feature: AnyObject {
  var id: FeatureID { get }
  var title: String { get }

  /// Whether the user has this feature enabled. Backed by UserDefaults.
  var isEnabled: Bool { get set }

  /// Prepare static settings and callback wiring once. Runtime listeners and
  /// windows are started/stopped exclusively by the native plugin adapter.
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

  /// 宿主管理协议（manage 命令）：返回 PluginManagementDescriptor JSON 或业务失败 JSON。
  func manage(_ request: PluginManagementRequest) -> JSONValue
}

extension Feature {
  var hasSettings: Bool { true }
  func menuActions() -> [NSMenuItem] { [] }
  func applicationWillTerminate() {}
  func manage(_ request: PluginManagementRequest) -> JSONValue {
    PluginManagementDescriptor.failure("该插件未接入宿主管理")
  }
}

enum FeatureID: String, CaseIterable {
  case clipboard
  case scroll
  case launcher
  case screenshot

  var enabledDefaultsKey: String { "feature.\(rawValue).enabled" }
}
