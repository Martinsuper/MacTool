import AppKit

enum SettingsPaneID: String, CaseIterable, Identifiable {
  case appGeneral
  case permissions
  case clipboardGeneral
  case clipboardStorage
  case clipboardRules
  case clipboardPins
  case clipboardQuickPhrases
  case clipboardAppearance
  case input
  case buttons
  case launcher
  case launcherShortcuts
  case screenshotGeneral
  case about

  var id: String { rawValue }

  enum Group: String, CaseIterable, Identifiable {
    case clipboard
    case input
    case quickAccess
    case general

    var id: String { rawValue }

    var title: String {
      switch self {
      case .clipboard: return String(localized: "剪贴板")
      case .input: return String(localized: "鼠标与滚动")
      case .quickAccess: return String(localized: "快速启动")
      case .general: return String(localized: "通用")
      }
    }
  }

  var group: Group {
    switch self {
    case .clipboardGeneral, .clipboardStorage, .clipboardRules, .clipboardPins, .clipboardQuickPhrases, .clipboardAppearance:
      return .clipboard
    case .input, .buttons:
      return .input
    case .launcher, .launcherShortcuts:
      return .quickAccess
    case .appGeneral, .permissions, .screenshotGeneral, .about:
      return .general
    }
  }

  var title: String {
    switch self {
    case .appGeneral: return String(localized: "概览")
    case .permissions: return String(localized: "权限与系统")
    case .clipboardGeneral: return String(localized: "使用与快捷键")
    case .clipboardStorage: return String(localized: "存储")
    case .clipboardRules: return String(localized: "规则")
    case .clipboardPins: return String(localized: "固定项")
    case .clipboardQuickPhrases: return String(localized: "快捷短语")
    case .clipboardAppearance: return String(localized: "外观")
    case .input: return String(localized: "滚动")
    case .buttons: return String(localized: "鼠标按键")
    case .launcher: return String(localized: "应用列表")
    case .launcherShortcuts: return String(localized: "启动与快捷键")
    case .screenshotGeneral: return String(localized: "截图")
    case .about: return String(localized: "关于")
    }
  }

  var systemImage: String {
    switch self {
    case .appGeneral: return "square.grid.2x2"
    case .permissions: return "lock.shield"
    case .clipboardGeneral: return "doc.on.clipboard"
    case .clipboardStorage: return "externaldrive"
    case .clipboardRules: return "line.3.horizontal.decrease.circle"
    case .clipboardPins: return "pin"
    case .clipboardQuickPhrases: return "text.badge.plus"
    case .clipboardAppearance: return "paintbrush"
    case .input: return "computermouse"
    case .buttons: return "cursorarrow.click.2"
    case .launcher: return "square.grid.2x2"
    case .launcherShortcuts: return "command"
    case .screenshotGeneral: return "camera.viewfinder"
    case .about: return "info.circle"
    }
  }

  /// 侧栏仅保留功能入口，详细选项放在功能内的分页中。
  static var sidebarPanes: [SettingsPaneID] {
    let available: [SettingsPaneID] = [.appGeneral, .permissions, .clipboardGeneral, .input, .launcher, .screenshotGeneral, .about]
    guard let raw = Bundle.main.object(forInfoDictionaryKey: "MacToolFeatureID") as? String,
          let feature = FeatureID(rawValue: raw) else { return available }
    return available.filter { $0.feature == feature || $0 == .permissions || $0 == .about }
  }

  var sidebarPane: SettingsPaneID {
    switch self {
    case .clipboardGeneral, .clipboardStorage, .clipboardRules, .clipboardPins,
         .clipboardQuickPhrases, .clipboardAppearance: return .clipboardGeneral
    case .launcher, .launcherShortcuts: return .launcher
    case .input, .buttons: return .input
    default: return self
    }
  }

  var sidebarTitle: String {
    switch self {
    case .clipboardGeneral: return String(localized: "剪贴板")
    case .input: return String(localized: "鼠标与滚动")
    case .launcher: return String(localized: "启动器")
    default: return title
    }
  }

  var tabs: [SettingsPaneID] {
    switch sidebarPane {
    case .clipboardGeneral:
      return [.clipboardGeneral, .clipboardAppearance, .clipboardStorage,
              .clipboardRules, .clipboardPins, .clipboardQuickPhrases]
    case .input: return [.input, .buttons]
    case .launcher: return [.launcher, .launcherShortcuts]
    default: return []
    }
  }

  var feature: FeatureID? {
    switch sidebarPane {
    case .clipboardGeneral: return .clipboard
    case .input: return .scroll
    case .launcher: return .launcher
    case .screenshotGeneral: return .screenshot
    default: return nil
    }
  }
}
