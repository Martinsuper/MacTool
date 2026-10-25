import AppKit

enum SettingsPaneID: String, CaseIterable, Identifiable {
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
    case .menuBarGeneral, .about:
      return .general
    }
  }

  var title: String {
    switch self {
    case .clipboardGeneral: return appLocalized("settings_general", "General")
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
    case .clipboardGeneral: return "gearshape"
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
