import AppKit
import NativeFeatureContracts
import SwiftUI

@MainActor
final class FeatureRuntimeController: NSObject, NSApplicationDelegate {
  static private(set) var shared: FeatureRuntimeController!
  private(set) var features: [Feature] = []
  private var statusItem: NSStatusItem!
  private var clipboard: ClipboardController? { features.compactMap { $0 as? ClipboardController }.first }
  override init() { super.init(); Self.shared = self }

  func prepare(_ kind: NativeFeatureKind) -> Feature {
    if let existing = features.first(where: { $0.id.rawValue == kind.rawValue }) { return existing }
    let feature: Feature
    switch kind {
    case .clipboard: feature = ClipboardController()
    case .screenshot: feature = ScreenshotController()
    case .launcher: feature = LauncherController()
    case .scroll: feature = ScrollController()
    }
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
    features = [ClipboardController(), LauncherController(), ScrollController(), ScreenshotController()]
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
    statusItem.button?.image = NSImage(systemSymbolName: MTBrand.symbol, accessibilityDescription: "MacTool")
    statusItem.button?.target = self
    statusItem.button?.action = #selector(statusItemClicked)
    statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    statusItem.button?.setAccessibilityIdentifier("mactool-status-button")
  }

  @objc private func statusItemClicked() {
    if NSApp.currentEvent?.type == .rightMouseUp { showMenu() }
    else { clipboard?.togglePopup() }
  }

  private func showMenu() {
    statusItem.menu = buildMenu()
    statusItem.button?.performClick(nil)
    statusItem.menu = nil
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
}
