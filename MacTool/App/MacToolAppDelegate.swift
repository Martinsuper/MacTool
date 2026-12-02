import AppKit

@MainActor
final class MacToolAppDelegate: NSObject, NSApplicationDelegate {
  static private(set) var shared: MacToolAppDelegate!

  private var statusItem: NSStatusItem!
  private(set) var features: [Feature] = []
  private var activationObserver: NSObjectProtocol?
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

    if AppRuntime.shouldRunAppStartupSideEffects,
       ProcessInfo.processInfo.arguments.contains("--show-settings") ||
        !UserDefaults.standard.bool(forKey: "mactool.hasShownOverview") {
      UserDefaults.standard.set(true, forKey: "mactool.hasShownOverview")
      DispatchQueue.main.async { UnifiedSettings.shared.show() }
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

      if ProcessInfo.processInfo.arguments.contains("--ui-test-open-settings") {
        DispatchQueue.main.async {
          UnifiedSettings.shared.show()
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
      value: "Left-click: Clipboard History · Right-click: MacTool Menu",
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
    let menu = NSMenu()

    // 各已启用功能自报的动作条目(剪贴板/截图/菜单栏图标/启动器/滚动)。
    for feature in features where feature.isEnabled {
      for item in feature.menuActions() {
        menu.addItem(item)
      }
    }

    // 功能设置子菜单:聚合全部功能(含已停用的),直达各自设置页。
    if !menu.items.isEmpty {
      menu.addItem(.separator())
    }
    let settingsSubmenu = NSMenu()
    for feature in features {
      let item = NSMenuItem(
        title: feature.title,
        action: #selector(openFeatureSettings(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.representedObject = feature.id.rawValue
      settingsSubmenu.addItem(item)
    }
    let featureSettingsItem = NSMenuItem(
      title: NSLocalizedString("menu_feature_settings", value: "Feature Settings", comment: ""),
      action: nil,
      keyEquivalent: ""
    )
    featureSettingsItem.submenu = settingsSubmenu
    menu.addItem(featureSettingsItem)

    // 统一设置入口
    menu.addItem(.separator())
    let settingsItem = NSMenuItem(
      title: NSLocalizedString("menu_settings", value: "Settings…", comment: ""),
      action: #selector(openSettings),
      keyEquivalent: ","
    )
    settingsItem.target = self
    menu.addItem(settingsItem)

    let quitItem = NSMenuItem(
      title: NSLocalizedString("menu_quit", value: "Quit MacTool", comment: ""),
      action: #selector(quit),
      keyEquivalent: "q"
    )
    quitItem.target = self
    menu.addItem(quitItem)

    statusItem.menu = menu
    statusItem.button?.performClick(nil)
    statusItem.menu = nil
  }

  @objc private func openFeatureSettings(_ sender: NSMenuItem) {
    guard let rawID = sender.representedObject as? String,
          let id = FeatureID(rawValue: rawID),
          let feature = features.first(where: { $0.id == id }) else { return }
    feature.openSettings()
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

  @objc private func quit() {
    NSApp.terminate(nil)
  }

  // MARK: - Feature registration

  private func setupFeatures() {
    let clipboard = ClipboardController()
    clipboard.statusBarButton = statusItem.button
    features.append(clipboard)

    features.append(MenuBarController())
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
  }
}
