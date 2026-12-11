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
    statusItem.button?.image = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: "MacTool")
    statusItem.button?.image?.isTemplate = true
    statusItem.button?.toolTip = "MacTool 插件宿主"
    statusItem.button?.target = self
    statusItem.button?.action = #selector(showMenu)
    statusItem.button?.setAccessibilityIdentifier("mactool-status-button")
    if HostAppRuntime.shouldRunAppStartupSideEffects {
      platform = ProductionPluginPlatform.makeIfAvailable()
      if let platform {
        menuBuilder = PluginMenuBuilder(host: platform.host, catalog: platform.catalog, managementStore: platform.managementStore)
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
