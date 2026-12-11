import AppKit
import NativeFeatureContracts
import PluginSDK
import SwiftUI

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

  /// 主动作（状态栏左键 / 宿主 "open" 命令）；默认打开设置页。
  func performPrimaryAction()

  /// 工具子菜单项（仅截图插件提供）；默认无。
  var toolsMenuItem: NSMenuItem? { get }

  /// 按动作字符串执行工具命令（如截图的 editor/pin-images）；返回是否已处理。
  func invokeToolAction(_ action: String) -> Bool

  /// 诊断信息中本 Feature 的本地数据量（字节），其余插件为 0。
  var diagnosticsByteCount: Int64 { get }

  /// UI 测试钩子：仅测试宿主下按启动参数配置夹具，生产调用为空操作。
  func configureUITest(arguments: [String])
}

extension Feature {
  var hasSettings: Bool { true }
  func menuActions() -> [NSMenuItem] { [] }
  func applicationWillTerminate() {}
  func manage(_ request: PluginManagementRequest) -> JSONValue {
    PluginManagementDescriptor.failure("该插件未接入宿主管理")
  }

  func performPrimaryAction() { openSettings() }
  var toolsMenuItem: NSMenuItem? { nil }
  func invokeToolAction(_ action: String) -> Bool { false }
  var diagnosticsByteCount: Int64 { 0 }
  func configureUITest(arguments: [String]) {}
}

/// 需要注入宿主设置存储的 Feature（四控制器均实现，替代按类型分派的 attachSettings 链）。
protocol SettingsAttachable: Feature {
  func attachSettings(_ access: any SettingsAccess) async
}

/// 输入监听状态上报（仅滚动插件实现，替代权限面按具体类型强转）。
protocol InputListenerReporting: Feature {
  var inputTapActive: Bool { get }
  func reconnectInputListener()
}

/// 提供自身设置页视图的 Feature（替代设置壳对全部视图类型的字面引用）。
protocol FeatureSettingsProviding: Feature {
  func makeSettingsView(for pane: SettingsPaneID) -> AnyView?
}

/// Feature 工厂表：按插件 Target 的编译条件只装配本插件的 Feature。
/// 单插件 Target 定义 `MACTOOL_FEATURE_<NAME>`，测试宿主定义
/// `MACTOOL_UI_TEST_HOST` 装配全部四者；其余 Feature 文件在对应
/// Target 中被条件编译排除，不会进入产物。
enum NativeFeatureFactoryRegistry {
  @MainActor
  static func make(_ kind: NativeFeatureKind) -> Feature? {
    if kind == .clipboard {
      #if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
      return ClipboardController()
      #endif
    } else if kind == .screenshot {
      #if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
      return ScreenshotController()
      #endif
    } else if kind == .launcher {
      #if MACTOOL_FEATURE_LAUNCHER || MACTOOL_UI_TEST_HOST
      return LauncherController()
      #endif
    } else if kind == .scroll {
      #if MACTOOL_FEATURE_SCROLL || MACTOOL_UI_TEST_HOST
      return ScrollController()
      #endif
    }
    return nil
  }

  static var allKinds: [NativeFeatureKind] { [.clipboard, .launcher, .scroll, .screenshot] }

  @MainActor
  static func allFeatures() -> [Feature] {
    allKinds.compactMap { make($0) }
  }
}

enum FeatureID: String, CaseIterable {
  case clipboard
  case scroll
  case launcher
  case screenshot

  var enabledDefaultsKey: String { "feature.\(rawValue).enabled" }
}
