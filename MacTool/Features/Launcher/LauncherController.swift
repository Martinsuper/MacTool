//  LauncherController.swift
//  MacTool
//  Booted by MacToolAppDelegate. The launcher's own menu-bar icon is replaced by the
//  shared control icon, so status-item show/hide is dropped; the app-launch
//  hotkeys are the actual feature — now driven by KeyboardShortcuts (per app),
//  replacing the old MASShortcut monitor.

import Cocoa
import KeyboardShortcuts
import LaunchAtLogin

extension KeyboardShortcuts.Name {
    /// 启动器菜单栏图标显隐/启用切换热键(⇧⌃⌥⌘T)。
    static let launcherToggleMenuBarIcon = Self(
        "launcher.toggleMenuBarIcon",
        default: .init(.t, modifiers: [.shift, .control, .option, .command])
    )
}

final class LauncherController: NSObject, Feature {
  static private(set) var shared: LauncherController!

  let id: FeatureID = .launcher
  let title = NSLocalizedString("feature_launcher", value: "App Launcher", comment: "")

  var isEnabled: Bool {
    get { FeatureFlags.isEnabled(.launcher) }
    set { FeatureFlags.setEnabled(.launcher, newValue) }
  }

  var isGoingToDisableShortcut = false
  var anewShortcutTimer: Timer?
  var delayTimer: Timer?

  /// 停用键 flagsChanged 监视器 (global + local) 的 token, 随 start/stop 生命周期注册与移除。
  private var deactivateKeyGlobalMonitor: Any?
  private var deactivateKeyLocalMonitor: Any?

  private var started = false

  override init() {
    super.init()
    LauncherController.shared = self
  }

  func boot() {
    defaults.register(defaults: [
      DefaultsKeys.DeactivateKey.key: 0,
      DefaultsKeys.DelayInterval.key: 0.3,
      DefaultsKeys.EnableShortcut.key: true,
      DefaultsKeys.enableMenuBarIcon.key: true,
      DefaultsKeys.enableMenuBarIconShowHideKey.key: true
    ])

    guard AppRuntime.shouldRunAppStartupSideEffects else {
      NSLog("Running under UI test; skipping launcher shortcuts and launch-at-login migration")
      return
    }

    // 一次性把旧 apps.json 里的启动热键迁移到 KeyboardShortcuts。
    LauncherShortcutMigration.migrateIfNeeded()

    if defaults.object(forKey: DefaultsKeys.LaunchAtLoginKey.key) != nil {
      defaults.removeObject(forKey: DefaultsKeys.LaunchAtLoginKey.key)
      LaunchAtLogin.isEnabled = defaults[.LaunchAtLoginKey]
    }

    if isEnabled {
      start()
    }
  }

  func start() {
    guard !started else { return }
    started = true
    registerAppShortcuts()
    // The former icon hotkey has no role in the unified MacTool menu.
    KeyboardShortcuts.disable(.launcherToggleMenuBarIcon)
    shortcutEnableMonitor()
  }

  func stop() {
    guard started else { return }
    started = false
    unregisterAppShortcuts()
    KeyboardShortcuts.disable(.launcherToggleMenuBarIcon)
    removeShortcutEnableMonitor()
  }

  func openSettings() {
    UnifiedSettings.shared.show(.launcherApps)
  }

  func menuActions() -> [NSMenuItem] {
    let apps = AppsManager.manager.selectedApps
    guard !apps.isEmpty else {
      // 未配置任何应用时退化为设置入口。
      let item = NSMenuItem(
        title: NSLocalizedString("menu_launcher_settings", value: "App Launcher Settings…", comment: ""),
        action: #selector(openLauncherSettings),
        keyEquivalent: ""
      )
      item.target = self
      return [item]
    }

    // 子菜单直接列出已配置的应用,点击即启动/隐藏。
    let submenu = NSMenu()
    for app in apps {
      let item = NSMenuItem(
        title: app.appDisplayName,
        action: #selector(launchApp(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.representedObject = app.appBundleURL.absoluteString
      item.image = NSWorkspace.shared.icon(forFile: app.appBundleURL.path)
      submenu.addItem(item)
    }

    let parent = NSMenuItem(
      title: NSLocalizedString("menu_app_launcher", value: "App Launcher", comment: ""),
      action: nil,
      keyEquivalent: ""
    )
    parent.submenu = submenu
    return [parent]
  }

  @objc private func launchApp(_ sender: NSMenuItem) {
    guard let urlString = sender.representedObject as? String,
          let bundleURL = URL(string: urlString) else { return }
    Self.launchOrHide(bundleURL)
  }

  @objc private func openLauncherSettings() {
    openSettings()
  }

  // MARK: App-launch hotkeys (KeyboardShortcuts, one per app)

  /// (重新)注册所有应用的启动热键。增删/排序后由 AppsManager 调用。
  func registerAppShortcuts() {
    // 先清空启动器注册的全部处理器,再按当前列表重建,避免重复注册。
    for app in AppsManager.manager.selectedApps {
      KeyboardShortcuts.disable(app.shortcutName)
    }
    guard defaults[.EnableShortcut] else { return }

    for app in AppsManager.manager.selectedApps {
      let bundleURL = app.appBundleURL
      KeyboardShortcuts.onKeyDown(for: app.shortcutName) {
        guard defaults[.EnableShortcut] else { return }
        LauncherController.launchOrHide(bundleURL)
      }
      KeyboardShortcuts.enable(app.shortcutName)
    }
  }

  func unregisterAppShortcuts() {
    for app in AppsManager.manager.selectedApps {
      KeyboardShortcuts.disable(app.shortcutName)
    }
  }

  /// 前台则隐藏,否则启动/激活。等价于旧 ShortcutMonitor 的行为。
  /// 右键菜单的应用子菜单与热键共用此入口。
  static func launchOrHide(_ bundleURL: URL) {
    if let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
       let target = Bundle(url: bundleURL)?.bundleIdentifier,
       frontmost == target {
      NSRunningApplication.runningApplications(withBundleIdentifier: frontmost).first?.hide()
    } else {
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = true
      NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { _, error in
        if let error = error {
          NSLog("ERROR: \(error)")
        }
      }
    }
  }

  // MARK: Deactivate-key monitor (hold a modifier to temporarily disable shortcuts)

  private func shortcutEnableMonitor() {
    // 重复注册前先移除, 避免 token 泄漏 (start 已有 !started 守卫, 此处为防御性).
    removeShortcutEnableMonitor()

    let delayInterval: TimeInterval = 0.3

    let shortcutActivateHandler = { [weak self] (event: NSEvent) in
      guard let self else { return }
      // 功能未开启时直接返回, 避免每次按/松修饰键都读 Defaults + 计算 intersection。
      guard defaults[.EnableDeactivateKey] else { return }

      let anewShortcutInterval: TimeInterval = defaults[.DelayInterval]
      let deactivateKey = Self.supportedModifiers[defaults[.DeactivateKey]]
      let modifier = event.modifierFlags.intersection(deactivateKey)

      if modifier == deactivateKey {
        if self.isGoingToDisableShortcut {
          self.isGoingToDisableShortcut = false

          self.unregisterAppShortcuts()
          defaults[.EnableShortcut] = false

          self.anewShortcutTimer = Timer(timeInterval: anewShortcutInterval,
                                         target: self,
                                         selector: #selector(self.anewShortcutEnable),
                                         userInfo: nil,
                                         repeats: false)
          RunLoop.current.add(self.anewShortcutTimer!, forMode: RunLoop.Mode.common)
        } else {
          self.isGoingToDisableShortcut = true

          self.delayTimer = Timer(timeInterval: delayInterval,
                                  target: self,
                                  selector: #selector(self.checkShortcutEnable(_:)),
                                  userInfo: nil,
                                  repeats: false)
          RunLoop.current.add(self.delayTimer!, forMode: RunLoop.Mode.common)
        }
      }
    }

    deactivateKeyGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged], handler: { (event) in
      shortcutActivateHandler(event)
    })

    deactivateKeyLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged], handler: { (event) -> NSEvent? in
      shortcutActivateHandler(event)
      return event
    })
  }

  private func removeShortcutEnableMonitor() {
    if let deactivateKeyGlobalMonitor {
      NSEvent.removeMonitor(deactivateKeyGlobalMonitor)
    }
    if let deactivateKeyLocalMonitor {
      NSEvent.removeMonitor(deactivateKeyLocalMonitor)
    }
    deactivateKeyGlobalMonitor = nil
    deactivateKeyLocalMonitor = nil
  }

  /// 停用键候选修饰键(取代旧 MASShortcut.supportedModifiers,顺序须与设置页 popup 一致)。
  static let supportedModifiers: [NSEvent.ModifierFlags] = [.control, .option, .command, .shift]

  @objc private func checkShortcutEnable(_ timer: Timer) {
    delayTimer?.invalidate()
    delayTimer = nil
    isGoingToDisableShortcut = false
  }

  @objc private func anewShortcutEnable(_ timer: Timer) {
    anewShortcutTimer?.invalidate()
    anewShortcutTimer = nil

    defaults[.EnableShortcut] = true
    registerAppShortcuts()
  }

}
