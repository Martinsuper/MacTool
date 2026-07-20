//  MenuBarShortcutMigration.swift
//  MacTool
//  一次性把 Dozer 时代用 MASShortcut 存储的切换热键(UserDefaults["toggleMenuItems"])
//  迁移到 KeyboardShortcuts 的具名存储(.toggleMenuBarIcons)。迁移后清除旧键。

import AppKit
import KeyboardShortcuts
import Defaults

enum MenuBarShortcutMigration {
  private static let migratedFlagKey = "menuBar.shortcutMigratedV2"
  private static let legacyKey = "toggleMenuItems"

  static func migrateIfNeeded() {
    guard !UserDefaults.standard.bool(forKey: migratedFlagKey) else { return }
    defer { UserDefaults.standard.set(true, forKey: migratedFlagKey) }

    guard let raw = UserDefaults.standard.object(forKey: legacyKey) else { return }

    if let (keyCode, modifiers) = extractKeyCodeAndModifiers(from: raw) {
      let shortcut = KeyboardShortcuts.Shortcut(
        KeyboardShortcuts.Key(rawValue: keyCode),
        modifiers: NSEvent.ModifierFlags(rawValue: modifiers)
      )
      if KeyboardShortcuts.getShortcut(for: .toggleMenuBarIcons) == nil {
        KeyboardShortcuts.setShortcut(shortcut, for: .toggleMenuBarIcons)
        Defaults[.isShortcutSet] = true
      }
    }

    UserDefaults.standard.removeObject(forKey: legacyKey)
  }

  /// MASShortcut 在 UserDefaults 里有两种历史格式:
  /// 1) keyed-archived 的对象(含 keyCode / modifierFlags);
  /// 2) 直接存的字典 ["keyCode": Int, "modifierFlags": UInt]。
  /// 两种都尝试解析。
  private static func extractKeyCodeAndModifiers(from raw: Any) -> (Int, UInt)? {
    if let dict = raw as? [String: Any],
       let keyCode = (dict["keyCode"] as? NSNumber)?.intValue,
       let modifiers = (dict["modifierFlags"] as? NSNumber)?.uintValue {
      return (keyCode, modifiers)
    }

    if let data = raw as? Data,
       let obj = try? NSKeyedUnarchiver.unarchiveTopLevelObjectWithData(data) {
      if let dict = obj as? [String: Any],
         let keyCode = (dict["keyCode"] as? NSNumber)?.intValue,
         let modifiers = (dict["modifierFlags"] as? NSNumber)?.uintValue {
        return (keyCode, modifiers)
      }
      // MASShortcut 对象:用 KVC 读取。
      if let mas = obj as? NSObject,
         let keyCode = (mas.value(forKey: "keyCode") as? NSNumber)?.intValue,
         let modifiers = (mas.value(forKey: "modifierFlags") as? NSNumber)?.uintValue {
        return (keyCode, modifiers)
      }
    }
    return nil
  }
}
