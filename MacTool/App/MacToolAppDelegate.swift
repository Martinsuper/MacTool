import AppKit

@MainActor
final class MacToolAppDelegate: NSObject, NSApplicationDelegate {
  static private(set) var shared: MacToolAppDelegate!

  private var statusItem: NSStatusItem!
  private(set) var features: [Feature] = []

  private var clipboard: ClipboardController? {
    features.compactMap { $0 as? ClipboardController }.first
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    MacToolAppDelegate.shared = self
    NSApp.setActivationPolicy(.accessory)

    #if DEBUG
    MainThreadStallProbe.shared.start()
    #endif

    setupStatusItem()
    setupFeatures()

    for feature in features {
      feature.boot()
    }
  }

  // MARK: - Control status item

  private func setupStatusItem() {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let button = statusItem.button
    button?.image = NSImage(systemSymbolName: "square.stack.3d.up", accessibilityDescription: "MacTool")
    button?.image?.isTemplate = true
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

    if let clipboard, clipboard.isEnabled {
      let popupItem = NSMenuItem(
        title: "Show Clipboard History",
        action: #selector(showClipboard),
        keyEquivalent: ""
      )
      popupItem.target = self
      menu.addItem(popupItem)
      menu.addItem(.separator())
    }

    // 每个功能一个启用开关(设置统一到下方的「设置…」窗口)。
    for feature in features {
      let featureItem = NSMenuItem(
        title: feature.title,
        action: #selector(toggleFeature(_:)),
        keyEquivalent: ""
      )
      featureItem.target = self
      featureItem.state = feature.isEnabled ? .on : .off
      featureItem.representedObject = feature.id.rawValue
      menu.addItem(featureItem)
    }

    menu.addItem(.separator())

    // 统一设置入口
    let settingsItem = NSMenuItem(
      title: "设置…",
      action: #selector(openSettings),
      keyEquivalent: ","
    )
    settingsItem.target = self
    menu.addItem(settingsItem)

    let quitItem = NSMenuItem(
      title: "退出 MacTool",
      action: #selector(quit),
      keyEquivalent: "q"
    )
    quitItem.target = self
    menu.addItem(quitItem)

    statusItem.menu = menu
    statusItem.button?.performClick(nil)
    statusItem.menu = nil
  }

  @objc private func showClipboard() {
    clipboard?.togglePopup()
  }

  @objc private func toggleFeature(_ sender: NSMenuItem) {
    guard let raw = sender.representedObject as? String,
          let feature = features.first(where: { $0.id.rawValue == raw }) else { return }
    feature.isEnabled.toggle()
    if feature.isEnabled { feature.start() } else { feature.stop() }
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
  }

  func applicationWillTerminate(_ notification: Notification) {
    for feature in features {
      feature.applicationWillTerminate()
    }
  }
}
