import AppKit
import NativeFeatureContracts
import SwiftUI

@MainActor
final class FeatureRuntimeController: NSObject, NSApplicationDelegate {
  static private(set) var shared: FeatureRuntimeController?
  private(set) var features: [Feature] = []
  private var statusItem: NSStatusItem?
  override init() { super.init(); Self.shared = self }

  func prepare(_ kind: NativeFeatureKind) -> Feature? {
    if let existing = features.first(where: { $0.id.rawValue == kind.rawValue }) { return existing }
    guard let feature = NativeFeatureFactoryRegistry.make(kind) else { return nil }
    features = [feature]
    feature.isEnabled = true
    feature.boot()
    return feature
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    guard AppRuntime.isRunningUITest else { return }
    setupStatusItem()
    setupFeatures()
    for feature in features { feature.boot() }
    configureUITestHarness()
  }

  private func setupFeatures() {
    features = NativeFeatureFactoryRegistry.allFeatures()
  }

  func setFeatureEnabled(_ id: FeatureID, enabled: Bool) {
    guard let feature = features.first(where: { $0.id == id }) else { return }
    feature.isEnabled = enabled
    if AppRuntime.shouldRunAppStartupSideEffects {
      if enabled { feature.start() } else { feature.stop() }
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    for feature in features { feature.stop() }
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    features.first?.openSettings()
    return true
  }

  private func setupStatusItem() {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    statusItem?.button?.image = NSImage(systemSymbolName: MTBrand.symbol, accessibilityDescription: "MacTool")
    statusItem?.button?.target = self
    statusItem?.button?.action = #selector(statusItemClicked)
    statusItem?.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    statusItem?.button?.setAccessibilityIdentifier("mactool-status-button")
  }

  @objc private func statusItemClicked() {
    if NSApp.currentEvent?.type == .rightMouseUp { showMenu() }
    else { features.first?.performPrimaryAction() }
  }

  private func showMenu() {
    // 直接 popUp 而非临时挂 statusItem.menu + performClick：后者在 macOS 27 上
    // 会被随后到达的真实 mouseUp 在 tracking 中取消（菜单闪退），与宿主同 bug。
    guard let button = statusItem?.button, let window = button.window else { return }
    button.highlight(true)
    // 屏幕坐标：菜单左上角落在状态项左下角。
    buildMenu().popUp(positioning: nil, at: NSPoint(x: window.frame.minX, y: window.frame.minY), in: nil)
    button.highlight(false)
  }

  @objc private func openSettings() { UnifiedSettings.shared.show() }
  @objc private func quit() { NSApp.terminate(nil) }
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
    for feature in active {
      if let item = feature.toolsMenuItem { tools.append(item) }
    }
    for id in [FeatureID.launcher, .scroll] {
      tools += active.first(where: { $0.id == id })?.menuActions() ?? []
    }
    if !tools.isEmpty {
      if !menu.items.isEmpty { menu.addItem(.separator()) }
      for item in tools { menu.addItem(item) }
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

  private func configureUITestHarness() {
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
    // Feature 专属夹具（搜索拦截、短语种子、截图/OCR 打开）由各 Feature 自行处理。
    let arguments = ProcessInfo.processInfo.arguments
    for feature in features {
      feature.configureUITest(arguments: arguments)
    }
  }
}
