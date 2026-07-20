import AppKit

/// 统一设置窗口的页面标识。
///
/// 取代原先分散在各功能 `Settings.PaneIdentifier` 扩展里的定义,
/// 让 SwiftUI 外壳(`SettingsRootView`)有一个单一的、类型安全的页面枚举来驱动侧栏与详情。
///
/// 迁移期间与 sindresorhus `Settings` 包并存:`rawValue` 与旧
/// `Settings.PaneIdentifier` 保持一致,以便 `show(pane:)` 的 8 处调用点无需改动。
enum SettingsPaneID: String, CaseIterable, Identifiable {
  // 剪贴板
  case general
  case appearance
  case storage
  case pins
  case ignore
  case advanced

  // 滚动
  case scrollScrolling
  case scrollButtons

  // 启动器
  case launcherApps
  case launcherGeneral

  // 菜单栏
  case menuBarGeneral

  var id: String { rawValue }

  /// 侧栏分组:同一功能的页面归为一组,视觉上不再割裂。
  enum Group: String, CaseIterable, Identifiable {
    case clipboard
    case scroll
    case launcher
    case menuBar

    var id: String { rawValue }

    var title: String {
      switch self {
      case .clipboard: return "剪贴板"
      case .scroll: return "滚动"
      case .launcher: return "启动器"
      case .menuBar: return "菜单栏"
      }
    }
  }

  var group: Group {
    switch self {
    case .general, .appearance, .storage, .pins, .ignore, .advanced: return .clipboard
    case .scrollScrolling, .scrollButtons: return .scroll
    case .launcherApps, .launcherGeneral: return .launcher
    case .menuBarGeneral: return .menuBar
    }
  }

  /// 侧栏显示的标题。
  var title: String {
    switch self {
    case .general: return "通用"
    case .appearance: return "外观"
    case .storage: return "存储"
    case .pins: return "固定项"
    case .ignore: return "忽略"
    case .advanced: return "高级"
    case .scrollScrolling: return "滚动"
    case .scrollButtons: return "按键"
    case .launcherApps: return "应用启动"
    case .launcherGeneral: return "通用"
    case .menuBarGeneral: return "通用"
    }
  }

  /// 侧栏图标(SF Symbols)。
  var systemImage: String {
    switch self {
    case .general: return "gearshape"
    case .appearance: return "paintpalette"
    case .storage: return "externaldrive"
    case .pins: return "pin"
    case .ignore: return "nosign"
    case .advanced: return "gearshape.2"
    case .scrollScrolling: return "arrow.up.arrow.down"
    case .scrollButtons: return "computermouse"
    case .launcherApps: return "square.grid.3x3.fill"
    case .launcherGeneral: return "gearshape"
    case .menuBarGeneral: return "menubar.rectangle"
    }
  }
}
