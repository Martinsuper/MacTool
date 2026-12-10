import AppKit

@MainActor
final class MacToolAppDelegate: NSObject, NSApplicationDelegate {
  static private(set) var shared: MacToolAppDelegate!

  private var statusItem: NSStatusItem!
  private(set) var features: [Feature] = []
  private var activationObserver: NSObjectProtocol?
  // 插件平台宿主组装（T39）：仅在启动副作用守卫内创建并持有至终止关闭。
  private var pluginPlatform: ProductionPluginPlatform?
  // 插件菜单构建器（T40）：随平台装配创建并持有至终止关闭；平台为 nil 时为 nil（菜单零影响）。
  private var pluginMenuBuilder: PluginMenuBuilder?
  private var clipboard: ClipboardController? {
    features.compactMap { $0 as? ClipboardController }.first
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    // 二次启动只激活既有实例后退出，避免热键注册与事件 tap 双实例冲突。
    // UI 测试/单元测试宿主不注册全局副作用，也跳过该保护，避免测试被本机常驻实例打断。
    if AppRuntime.shouldRunAppStartupSideEffects, SingleInstanceGuard.activateExistingInstanceIfNeeded() {
      NSApp.terminate(nil)
      return
    }

    MacToolAppDelegate.shared = self
    NSApp.setActivationPolicy(.accessory)

    // Prime the image-import frameworks once during startup on a background
    // queue. Their first initialization otherwise lands on the main thread
    // during the first large-image import (PASI-158 / AC1).
    EditorImageImportWarmup.warm()

    activationObserver = DistributedNotificationCenter.default().addObserver(
      forName: .macToolActivateExistingInstance, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated { UnifiedSettings.shared.show() }
    }

    setupStatusItem()
    setupFeatures()

    for feature in features {
      feature.boot()
    }

    // 插件平台宿主组装（T39）：既有启动路径之后、以与启动副作用守卫
    // 同等条件异步 bootstrap；无插件时宿主完全可用，不阻塞界面建立。
    if AppRuntime.shouldRunAppStartupSideEffects {
      let platform = ProductionPluginPlatform.makeIfAvailable()
      pluginPlatform = platform
      if let platform {
        let host = platform.host
        // 菜单构建器（T40）：只读消费宿主/目录公开面；bootstrap 完成后刷新激活集合缓存。
        let menuBuilder = PluginMenuBuilder(host: platform.host, catalog: platform.catalog)
        pluginMenuBuilder = menuBuilder
        Task {
          _ = await host.bootstrap()
          _ = await menuBuilder.refreshActivatedPluginIDs()
        }
      }
    }

    if AppRuntime.shouldRunAppStartupSideEffects,
       ProcessInfo.processInfo.arguments.contains("--show-settings") ||
        !UserDefaults.standard.bool(forKey: "mactool.hasShownOverview") {
      UserDefaults.standard.set(true, forKey: "mactool.hasShownOverview")
      DispatchQueue.main.async { UnifiedSettings.shared.show() }
    }

    if AppRuntime.shouldRunAppStartupSideEffects,
       ProcessInfo.processInfo.arguments.contains("--show-plugin-management"),
       let pluginPlatform {
      DispatchQueue.main.async {
        PluginManagementPageWindow.present(platform: pluginPlatform)
      }
    }

    // Menu-bar-only apps do not expose a normal window for accessibility tools
    // before their status item is clicked. UI tests use explicit launch
    // contracts to exercise real settings and panel hierarchies without global
    // monitors or fragile menu-bar coordinates.
    if AppRuntime.isRunningUITest {
      // UI smoke intercepts 搜索 so a test click never opens a real browser.
      ScreenshotSearch.testOpenHandler = { query, engine in
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--ui-test-search-log"), index + 1 < arguments.count else { return }
        let line = "\(engine.rawValue)\t\(ScreenshotSearch.query(for: query))\n"
        try? line.write(toFile: arguments[index + 1], atomically: true, encoding: .utf8)
      }

      // Deterministic in-memory fixture for panel interaction tests; no user
      // clipboard database or persisted phrases are touched.
      if ProcessInfo.processInfo.arguments.contains("--ui-test-seed-quick-phrase") {
        clipboard?.savePhrase(ClipPhrase(id: "ui-test-phrase", trigger: "AbC", values: ["alpha", "beta"]))
      }

      if ProcessInfo.processInfo.arguments.contains("--ui-test-open-menu") {
        DispatchQueue.main.async { [weak self] in self?.showMenu() }
      }
      if ProcessInfo.processInfo.arguments.contains("--ui-test-open-settings") {
        DispatchQueue.main.async {
          if ProcessInfo.processInfo.arguments.contains("--ui-test-screen-permission") {
            UnifiedSettings.shared.showPermissions(for: .screenRecording)
          } else {
            UnifiedSettings.shared.show()
          }
        }
      }
      if ProcessInfo.processInfo.arguments.contains("--ui-test-open-clipboard") {
        DispatchQueue.main.async { [weak self] in
          self?.clipboard?.togglePopup()
        }
      }
      if ProcessInfo.processInfo.arguments.contains("--ui-test-open-screenshot") ||
          ProcessInfo.processInfo.arguments.contains("--ui-test-open-ocr") ||
          ProcessInfo.processInfo.arguments.contains("--ui-test-open-classic-editor") {
        DispatchQueue.main.async { [weak self] in
          guard let context = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
          context.setFillColor(NSColor.systemTeal.cgColor)
          context.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
          guard let image = context.makeImage() else { return }
          // Never read or write the user's upload history from a UI test.
          let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-ui-test-upload-history.json")
          try? FileManager.default.removeItem(at: store)
          let history = UploadHistory(store: store)
          guard let screenshot = self?.features.compactMap({ $0 as? ScreenshotController }).first else { return }
          if ProcessInfo.processInfo.arguments.contains("--ui-test-open-classic-editor") {
            screenshot.presentUITestClassicEditor(image)
            return
          }
          screenshot.openEditor(image, history: history)
          if ProcessInfo.processInfo.arguments.contains("--ui-test-open-ocr") {
            screenshot.presentUITestOCRResult("MacTool OCR 测试文本 Hello")
          }
        }
      }
    }
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if let panel = clipboard?.panel, panel.isVisible {
      panel.makeKeyAndOrderFront(nil)
      return true
    }
    UnifiedSettings.shared.show()
    return true
  }

  // MARK: - Control status item

  private func setupStatusItem() {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let button = statusItem.button
    button?.image = NSImage(systemSymbolName: MTBrand.symbol, accessibilityDescription: "MacTool")
    button?.image?.isTemplate = true
    button?.setAccessibilityIdentifier("mactool-status-button")
    button?.toolTip = NSLocalizedString(
      "status_item_tooltip",
      value: "左键点击：剪贴板历史 · 右键点击：MacTool 菜单",
      comment: "Status item interaction hint"
    )
    button?.target = self
    button?.action = #selector(statusItemClicked)
    button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
  }

  @objc private func statusItemClicked() {
    let event = NSApp.currentEvent
    if event?.type == .rightMouseUp {
      showMenu()
    } else {
      // Left-click toggles the clipboard popup if that feature is enabled;
      // otherwise fall back to the control menu so the app stays usable.
      if let clipboard, clipboard.isEnabled {
        clipboard.togglePopup()
      } else {
        showMenu()
      }
    }
  }

  private func showMenu() {
    let menu = buildMenu()
    statusItem.menu = menu
    statusItem.button?.performClick(nil)
    statusItem.menu = nil
  }

  func buildMenu(features suppliedFeatures: [Feature]? = nil) -> NSMenu {
    let menu = NSMenu()
    let active = (suppliedFeatures ?? features).filter(\.isEnabled)

    // Frequent actions stay at the top; secondary tools and launchers form a separate group.
    for id in [FeatureID.clipboard, .screenshot] {
      for item in active.first(where: { $0.id == id })?.menuActions() ?? [] {
        menu.addItem(item)
      }
    }
    var tools: [NSMenuItem] = []
    if let screenshot = active.compactMap({ $0 as? ScreenshotController }).first {
      tools.append(screenshot.imageToolsMenuItem())
    }
    for id in [FeatureID.launcher, .scroll] {
      tools += active.first(where: { $0.id == id })?.menuActions() ?? []
    }
    if !tools.isEmpty {
      if !menu.items.isEmpty { menu.addItem(.separator()) }
      for item in tools { menu.addItem(item) }
    }

    // 插件区段（T40/T42）：工具区段之后、设置项之前插入；已激活插件条目来自
    // 构建器快照，管理页入口随平台装配常驻（无插件时也可见，页面内呈现空态）。
    // 构建器为 nil（平台未装配/测试宿主）时整段零行插入，现有菜单逐项不变。
    if let pluginMenuBuilder {
      var pluginItems = pluginMenuBuilder.makeItems()
      let managementItem = NSMenuItem(
        title: "插件管理…",
        action: #selector(openPluginManagement),
        keyEquivalent: ""
      )
      managementItem.target = self
      if !pluginItems.isEmpty { pluginItems.append(.separator()) }
      pluginItems.append(managementItem)
      if !menu.items.isEmpty { menu.addItem(.separator()) }
      for item in pluginItems { menu.addItem(item) }
    }

    if !menu.items.isEmpty { menu.addItem(.separator()) }
    let settingsItem = NSMenuItem(
      title: NSLocalizedString("menu_settings", value: "设置…", comment: ""),
      action: #selector(openSettings),
      keyEquivalent: ","
    )
    settingsItem.target = self
    menu.addItem(settingsItem)

    let quitItem = NSMenuItem(
      title: NSLocalizedString("menu_quit", value: "退出 MacTool", comment: ""),
      action: #selector(quit),
      keyEquivalent: "q"
    )
    quitItem.target = self
    menu.addItem(quitItem)
    return menu
  }

  func setFeatureEnabled(_ id: FeatureID, enabled: Bool) {
    guard let feature = features.first(where: { $0.id == id }), feature.isEnabled != enabled else { return }
    feature.isEnabled = enabled
    guard AppRuntime.shouldRunAppStartupSideEffects else { return }
    if enabled { feature.start() } else { feature.stop() }
  }

  @objc private func openSettings() {
    UnifiedSettings.shared.show()
  }

  @objc private func openPluginManagement() {
    guard let pluginPlatform else { return }
    PluginManagementPageWindow.present(platform: pluginPlatform)
  }

  @objc private func quit() {
    NSApp.terminate(nil)
  }

  // MARK: - Feature registration

  private func setupFeatures() {
    let clipboard = ClipboardController()
    clipboard.statusBarButton = statusItem.button
    features.append(clipboard)

    features.append(LauncherController())
    features.append(ScrollController())
    features.append(ScreenshotController())
  }

  func applicationWillTerminate(_ notification: Notification) {
    if let activationObserver {
      DistributedNotificationCenter.default().removeObserver(activationObserver)
    }
    activationObserver = nil
    for feature in features {
      feature.applicationWillTerminate()
    }

    // 插件平台关闭屏障（T39）：有界同步等待，等待上限与宿主 shutdown
    // 总期限常量一致；期限内未停完的插件由宿主核心记录诊断后放弃。
    if let pluginPlatform {
      let host = pluginPlatform.host
      let semaphore = DispatchSemaphore(value: 0)
      Task {
        _ = await host.shutdown(
          deadlineMilliseconds: ProductionPluginPlatform.shutdownDeadlineMilliseconds
        )
        semaphore.signal()
      }
      _ = semaphore.wait(
        timeout: .now()
          + .milliseconds(Int(ProductionPluginPlatform.shutdownDeadlineMilliseconds))
      )
      self.pluginPlatform = nil
    }
  }
}
