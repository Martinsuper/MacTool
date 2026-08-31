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
  /// 1) keyed-archived 的字典(含 keyCode / modifierFlags);
  /// 2) 直接存的字典 ["keyCode": Int, "modifierFlags": UInt]。
  ///
  /// 旧版也可能保存了 MASShortcut 自定义对象。为了避免对旧归档关闭
  /// NSSecureCoding，迁移只接受由 Foundation 值类型组成的字典；无法安全
  /// 验证的自定义对象会保守地跳过，而不是在启动时解档任意类。
  private static func extractKeyCodeAndModifiers(from raw: Any) -> (Int, UInt)? {
    if let dict = raw as? [String: Any],
       let keyCode = (dict["keyCode"] as? NSNumber)?.intValue,
       let modifiers = (dict["modifierFlags"] as? NSNumber)?.uintValue {
      return (keyCode, modifiers)
    }

    if let data = raw as? Data,
       let dict = decodeLegacyArchive(data),
       let keyCode = (dict["keyCode"] as? NSNumber)?.intValue,
       let modifiers = (dict["modifierFlags"] as? NSNumber)?.uintValue {
      return (keyCode, modifiers)
    }
    return nil
  }

  private static func decodeLegacyArchive(_ data: Data) -> [String: Any]? {
    // Do not add NSObject here. Keeping the allow-list to the value classes
    // used by the documented dictionary format prevents an old archive from
    // instantiating arbitrary Objective-C classes during app launch.
    guard let object = try? NSKeyedUnarchiver.unarchivedObject(
      ofClasses: [NSDictionary.self, NSString.self, NSNumber.self],
      from: data
    ), let dictionary = object as? [String: Any] else {
      return nil
    }
    return dictionary
  }
}
