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
  case menuBarGeneral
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
      case .clipboard: return appLocalized("settings_group_clipboard", "Clipboard")
      case .input: return appLocalized("settings_group_input", "Mouse & Trackpad")
      case .quickAccess: return appLocalized("settings_group_quick_access", "Quick Launch")
      case .general: return appLocalized("settings_group_general", "General")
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
    case .appGeneral, .permissions, .menuBarGeneral, .about:
      return .general
    }
  }

  var title: String {
    switch self {
    case .appGeneral: return "概览"
    case .permissions: return "权限与系统"
    case .clipboardGeneral: return "使用与快捷键"
    case .clipboardStorage: return appLocalized("settings_storage", "Storage")
    case .clipboardRules: return appLocalized("settings_rules", "Rules")
    case .clipboardPins: return appLocalized("settings_pins", "Pinned Items")
    case .clipboardQuickPhrases: return appLocalized("settings_quick_phrases", "Quick Phrases")
    case .clipboardAppearance: return appLocalized("settings_appearance", "Appearance")
    case .input: return appLocalized("settings_scrolling", "Scrolling")
    case .buttons: return appLocalized("settings_buttons", "Mouse Buttons")
    case .launcher: return appLocalized("settings_launcher_apps", "Applications")
    case .launcherShortcuts: return appLocalized("settings_launcher_shortcuts", "Launch & Shortcuts")
    case .menuBarGeneral: return appLocalized("settings_menu_bar", "Menu Bar")
    case .about: return appLocalized("settings_about", "About")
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
    case .menuBarGeneral: return "menubar.rectangle"
    case .about: return "info.circle"
    }
  }

  /// 侧栏仅保留功能入口，详细选项放在功能内的分页中。
  static let sidebarPanes: [SettingsPaneID] = [
    .appGeneral, .permissions, .clipboardGeneral, .input, .launcher, .menuBarGeneral, .about
  ]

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
    case .clipboardGeneral: return "剪贴板"
    case .input: return "鼠标与滚动"
    case .launcher: return "启动器"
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
    case .menuBarGeneral: return .menuBar
    default: return nil
    }
  }

  static func pane(forLegacy rawValue: String) -> SettingsPaneID {
    switch rawValue {
    case "general": return .clipboardGeneral
    case "storage": return .clipboardStorage
    case "ignore", "advanced": return .clipboardRules
    case "pins": return .clipboardPins
    case "appearance": return .clipboardAppearance
    case "scrollScrolling": return .input
    case "scrollButtons": return .buttons
    case "launcherApps": return .launcher
    case "launcherGeneral": return .launcherShortcuts
    case "menuBarGeneral": return .menuBarGeneral
    default: return .clipboardGeneral
    }
  }
}

private func appLocalized(_ key: String, _ fallback: String) -> String {
  NSLocalizedString(key, value: fallback, comment: "")
}
