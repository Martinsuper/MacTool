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
    if !AppRuntime.isRunningXCTest {
      MainThreadStallProbe.shared.start()
    }
    #endif

    setupStatusItem()
    setupFeatures()

    for feature in features {
      feature.boot()
    }

    // Menu-bar-only apps do not expose a normal window for accessibility tools
    // before their status item is clicked. UI tests use explicit launch
    // contracts to exercise real settings and panel hierarchies without global
    // monitors or fragile menu-bar coordinates.
    if AppRuntime.isRunningUITest {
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
    }
  }

  // MARK: - Control status item

  private func setupStatusItem() {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let button = statusItem.button
    button?.image = NSImage(systemSymbolName: "square.stack.3d.up", accessibilityDescription: "MacTool")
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

    if let clipboard, clipboard.isEnabled {
      let popupItem = NSMenuItem(
        title: NSLocalizedString("menu_show_clipboard", value: "Show Clipboard History", comment: ""),
        action: #selector(showClipboard),
        keyEquivalent: ""
      )
      popupItem.target = self
      menu.addItem(popupItem)
      menu.addItem(.separator())
    }

    // 每个功能一个启用开关(设置统一到下方的「设置…」窗口)。
    let featuresMenu = NSMenu(title: "功能开关")
    for feature in features {
      let featureItem = NSMenuItem(
        title: feature.title,
        action: #selector(toggleFeature(_:)),
        keyEquivalent: ""
      )
      featureItem.target = self
      featureItem.state = feature.isEnabled ? .on : .off
      featureItem.representedObject = feature.id.rawValue
      featuresMenu.addItem(featureItem)
    }

    menu.addItem(.separator())

    let featuresItem = NSMenuItem(title: "功能开关", action: nil, keyEquivalent: "")
    featuresItem.submenu = featuresMenu
    menu.insertItem(featuresItem, at: menu.items.count - 1)

    // 统一设置入口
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
