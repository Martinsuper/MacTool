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
    ) { [weak self] _ in MainActor.assumeIsolated { self?.openManagement() } }
    if CommandLine.arguments.contains("--show-plugin-management") || CommandLine.arguments.contains("--show-settings") {
      DispatchQueue.main.async { self.openManagement() }
    }
  }

  func buildMenu() -> NSMenu {
    let menu = NSMenu()
    for item in menuBuilder?.makeItems() ?? [] { menu.addItem(item) }
    if !menu.items.isEmpty { menu.addItem(.separator()) }
    for (title, action) in [("插件管理…", #selector(openManagement)), ("设置…", #selector(openManagement)),
                            ("关于 MacTool", #selector(showAbout)), ("退出 MacTool", #selector(quit))] {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: title == "退出 MacTool" ? "q" : "")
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
