import AppKit

@MainActor
final class MacToolAppDelegate: NSObject, NSApplicationDelegate {
  static private(set) var shared: MacToolAppDelegate!
  private var statusItem: NSStatusItem!
  private var platform: ProductionPluginPlatform?
  private var menuBuilder: PluginMenuBuilder?
  private var activationObserver: NSObjectProtocol?
  private let terminationBarrier = PluginTerminationBarrier()

  func applicationDidFinishLaunching(_ notification: Notification) {
    if HostAppRuntime.shouldRunAppStartupSideEffects, HostSingleInstanceGuard.activateExistingInstanceIfNeeded() {
      NSApp.terminate(nil)
      return
    }
    Self.shared = self
    NSApp.setActivationPolicy(.accessory)
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    // 显式 autosave 名与旧版单体应用的自动名（Item-0，其 Visible 持久值
    // 可能为 0）脱钩：新名下无历史记录，默认可见；此后显隐由宿主设置
    // （StatusMenuCustomization.showStatusItem）决定并持久化。旧遗留键
    // feature.menuBar.enabled / hideStatusItem 不参与解析（写入它们的是
    // 已移除的代码路径，遵循会让图标永久消失）。
    statusItem.autosaveName = "MacTool.statusItem"
    statusItem.button?.image = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: "MacTool")
    statusItem.button?.image?.isTemplate = true
    statusItem.button?.toolTip = "MacTool 插件宿主"
    statusItem.button?.target = self
    statusItem.button?.action = #selector(showMenu)
    statusItem.button?.setAccessibilityIdentifier("mactool-status-button")
    let showsStatusItem = StatusMenuCustomizationStore().load().showsStatusItem
    statusItem.isVisible = showsStatusItem
    // 启动诊断一行（无凭据/用户数据）：解析后图标生效值、创建结果与旧键在场情况。
    NSLog(
      "MacTool host: statusItem created=%@ visible=%@ image=%@ legacyFeatureMenuBarEnabled=%@ legacyHideStatusItem=%@",
      "true", String(statusItem.isVisible), String(statusItem.button?.image != nil),
      String(UserDefaults.standard.object(forKey: "feature.menuBar.enabled") != nil),
      String(UserDefaults.standard.object(forKey: "hideStatusItem") != nil)
    )
    if HostAppRuntime.shouldRunAppStartupSideEffects {
      platform = ProductionPluginPlatform.makeIfAvailable()
      if let platform {
        menuBuilder = PluginMenuBuilder(
          host: platform.host, catalog: platform.catalog, managementStore: platform.managementStore,
          openPluginSettings: { [weak self] pluginID in
            guard let self, let platform = self.platform else { return }
            HostSettingsPageWindow.present(platform: platform, selectedPluginID: pluginID)
          }
        )
        Task { _ = await platform.host.bootstrap(); _ = await menuBuilder?.refreshActivatedPluginIDs() }
      }
    }
    activationObserver = DistributedNotificationCenter.default().addObserver(
      forName: .macToolHostActivateExistingInstance, object: nil, queue: .main
    ) { [weak self] notification in
      MainActor.assumeIsolated {
        // 二次启动可携带页面意图：--show-settings 开设置页，其余开插件管理页。
        let action = notification.userInfo?["mactoolHostAction"] as? String
        if action == "settings" { self?.openSettings() } else { self?.openManagement() }
      }
    }
    // 两参数同传时管理页优先，与二次启动转发口径（activationAction）一致，只开一个窗口。
    if CommandLine.arguments.contains("--show-plugin-management") {
      DispatchQueue.main.async { self.openManagement() }
    } else if CommandLine.arguments.contains("--show-settings") {
      DispatchQueue.main.async { self.openSettings() }
    }
  }

  func buildMenu() -> NSMenu {
    let menu = NSMenu()
    for item in menuBuilder?.makeItems() ?? [] { menu.addItem(item) }
    if !menu.items.isEmpty { menu.addItem(.separator()) }
    // 「设置…」打开宿主统一设置页（聚合各插件设置贡献与设置命令入口），
    // 与打开插件管理页的「插件管理…」是两个不同页面。
    for (title, action) in [("插件管理…", #selector(openManagement)), ("设置…", #selector(openSettings)),
                            ("关于 MacTool", #selector(showAbout)), ("退出 MacTool", #selector(quit))] {
      let keyEquivalent = title == "退出 MacTool" ? "q" : (title == "设置…" ? "," : "")
      let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
      // 平台未装配（降级启动/测试）时两项无页面可开，直接禁用避免点了无反应。
      if action == #selector(openManagement) || action == #selector(openSettings) {
        item.isEnabled = platform != nil
      }
      item.target = self
      menu.addItem(item)
    }
    return menu
  }

  @objc private func showMenu() {
    statusItem.menu = buildMenu()
    statusItem.button?.performClick(nil)
    statusItem.menu = nil
  }

  /// 设置页「在菜单栏显示图标」开关的实时应用（持久化由设置页经
  /// StatusMenuCustomizationStore 完成，本方法只切换当前状态项）。
  func setStatusItemVisible(_ visible: Bool) {
    statusItem?.isVisible = visible
  }

  @objc private func openManagement() {
    guard let platform else { return }
    PluginManagementPageWindow.present(platform: platform)
  }

  @objc private func openSettings() {
    guard let platform else { return }
    HostSettingsPageWindow.present(platform: platform)
  }

  @objc private func showAbout() {
    let alert = NSAlert()
    alert.messageText = "MacTool"
    alert.informativeText = "轻量插件宿主。安装插件后获得相应功能。"
    alert.runModal()
  }

  @objc private func quit() { NSApp.terminate(nil) }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    openManagement()
    return true
  }

  func applicationWillTerminate(_ notification: Notification) {
    if let activationObserver { DistributedNotificationCenter.default().removeObserver(activationObserver) }
  }

  // 菜单栏常驻应用：插件管理/设置等窗口只是临时面板，关掉最后一个
  // 窗口不应退出宿主；退出只经状态栏菜单的「退出 MacTool」。
  // 前提是经典 AppKit 主循环（见 MacToolApp.swift）：SwiftUI App 场景
  // 生命周期会绕过本委托直接终止，此回调在彼时不被咨询。
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let platform else { return .terminateNow }
    terminationBarrier.begin(shutdown: {
      _ = await platform.host.shutdown(deadlineMilliseconds: ProductionPluginPlatform.shutdownDeadlineMilliseconds)
    }, reply: {
      self.platform = nil
      sender.reply(toApplicationShouldTerminate: true)
    })
    return .terminateLater
  }
}
