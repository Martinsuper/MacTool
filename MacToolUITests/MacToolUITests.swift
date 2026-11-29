import AppKit
import XCTest

final class MacToolUITests: XCTestCase {
  private enum SettingsPage: String, CaseIterable {
    case appGeneral
    case permissions
    case clipboardGeneral
    case clipboardStorage
    case clipboardRules
    case clipboardPins
    case clipboardQuickPhrases
    case clipboardAppearance
    case input
    case buttons
    case launcher
    case launcherShortcuts
    case menuBarGeneral
    case screenshotGeneral
    case about
  }

  override func setUpWithError() throws {
    continueAfterFailure = false
  }

  func testSettingsPagesAreReachable() throws {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-settings", "enable-testing"]
    app.launch()

    XCTAssertTrue(element("mactool-settings-window", in: app).waitForExistence(timeout: 5))

    for page in SettingsPage.allCases {
      openPage(page.rawValue, in: app)
      XCTAssertTrue(
        element("settings-page-\(page.rawValue)", in: app).waitForExistence(timeout: 2),
        "Could not open \(page.rawValue)"
      )
    }
  }

  func testUnifiedPermissionCenterAndOverview() throws {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-settings", "enable-testing"]
    app.launch()
    XCTAssertTrue(element("feature-toggle-clipboard", in: app).waitForExistence(timeout: 5))
    XCTAssertTrue(element("feature-toggle-scroll", in: app).exists)
    element("overview-permissions", in: app).click()
    XCTAssertTrue(element("settings-page-permissions", in: app).waitForExistence(timeout: 2))
    XCTAssertTrue(element("permissions-accessibility-settings", in: app).exists)
    XCTAssertTrue(element("permissions-refresh", in: app).exists)
    element("permissions-refresh", in: app).click()
    XCTAssertEqual(app.windows.count, 1, "Permission checks must not open another window")
  }

  func testQuickPhraseManagement() throws {
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-test-mode", "--ui-test-open-settings", "enable-testing",
      "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
    ]
    app.launch()

    navigate(
      app,
      sidebarIdentifier: "settings-sidebar-clipboardQuickPhrases",
      expectedHubIdentifier: "settings-page-clipboardQuickPhrases"
    )

    let add = element("quick-phrase-add", in: app)
    XCTAssertTrue(add.waitForExistence(timeout: 2))
    add.click()

    let trigger = element("quick-phrase-trigger", in: app)
    let candidate = element("quick-phrase-candidate-0", in: app)
    XCTAssertTrue(trigger.waitForExistence(timeout: 2))
    XCTAssertTrue(candidate.exists)
    trigger.click()
    trigger.typeText("duanluyao")
    candidate.click()
    candidate.typeText("duanluyao1")
    element("quick-phrase-save", in: app).click()
    XCTAssertFalse(trigger.exists, "保存后编辑页应关闭")

    let count = element("quick-phrase-count", in: app)
    XCTAssertTrue(count.waitForExistence(timeout: 2))
    XCTAssertTrue(count.label.contains("1") || (count.value as? String)?.contains("1") == true)
  }

  /// 逐页视觉审计：只做导航，不修改任何开关或用户偏好。
  /// 截图和 AX 树会保存在 xcresult，供人工检查层级、截断和可访问性。
  func testSettingsVisualAudit() throws {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-settings", "enable-testing"]
    app.launch()

    XCTAssertTrue(element("mactool-settings-window", in: app).waitForExistence(timeout: 5))

    for (index, page) in SettingsPage.allCases.enumerated() {
      openPage(page.rawValue, in: app)
      XCTAssertTrue(element("settings-page-\(page.rawValue)", in: app).waitForExistence(timeout: 2))

      if page == .buttons {
        XCTAssertTrue(element("scroll-add-button-binding", in: app).waitForExistence(timeout: 2))
        element("scroll-add-button-binding", in: app).click()
        XCTAssertTrue(element("scroll-record-button-trigger", in: app).waitForExistence(timeout: 2))
        XCTAssertTrue(element("scroll-binding-action", in: app).exists)
      }

      capture(String(format: "%02d-%@", index + 1, page.rawValue), app: app)
    }
  }

  /// 菜单栏主入口审计：验证紧凑剪贴板面板和完整历史可由状态栏图标到达。
  /// 该测试使用内存存储，不读取或改写用户的剪贴板历史。
  func testMenuBarPanelVisualAudit() throws {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-clipboard", "enable-testing"]
    app.launch()

    let statusButton = element("mactool-status-button", in: app)
    XCTAssertTrue(statusButton.waitForExistence(timeout: 5))

    let completeHistory = element("clipboard-show-full-history", in: app)
    XCTAssertTrue(completeHistory.waitForExistence(timeout: 3))
    capture("07-clipboard-compact-menu", app: app)

    completeHistory.click()
    XCTAssertTrue(element("clipboard-full-history-title", in: app).waitForExistence(timeout: 2))
    let backToRecent = element("clipboard-back-to-recent", in: app)
    let historySearch = element("clipboard-full-history-search", in: app)
    XCTAssertTrue(backToRecent.waitForExistence(timeout: 2))
    XCTAssertTrue(historySearch.exists)
    let collections = element("clipboard-collections", in: app)
    XCTAssertTrue(collections.exists)
    XCTAssertGreaterThanOrEqual(backToRecent.frame.minY, 0, "Full history header must not be clipped")
    XCTAssertGreaterThanOrEqual(historySearch.frame.minY, 0, "Full history search must not be clipped")
    capture("08-clipboard-full-history", app: app)
  }

  func testScreenshotEditorOpensWithAnImage() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-screenshot"]
    app.launch()

    XCTAssertTrue(element("screenshot-editor-window", in: app).waitForExistence(timeout: 5))
    XCTAssertTrue(element("screenshot-editor-canvas", in: app).exists, app.debugDescription)
    XCTAssertTrue(element("capcap.toolbar.confirm", in: app).exists)
    XCTAssertTrue(element("capcap.toolbar.rectangle", in: app).exists)
    XCTAssertTrue(element("capcap.toolbar.ocr", in: app).exists)
    capture("09-restored-screenshot-editor", app: app)
    element("capcap.toolbar.close", in: app).click()
    XCTAssertFalse(element("screenshot-editor-window", in: app).exists)
  }

  func testScreenshotAnnotationUndoRedoAndCopy() throws {
    let pasteboard = NSPasteboard.general
    let savedItems = pasteboard.pasteboardItems?.map { item in
      item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
    } ?? []
    defer {
      pasteboard.clearContents()
      let items = savedItems.map { saved -> NSPasteboardItem in
        let item = NSPasteboardItem()
        for (type, data) in saved { item.setData(data, forType: type) }
        return item
      }
      if !items.isEmpty { pasteboard.writeObjects(items) }
    }
    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-screenshot", "-screenshot.savePNGToDesktop", "NO"]
    app.launch()
    let canvas = element("screenshot-editor-canvas", in: app)
    XCTAssertTrue(canvas.waitForExistence(timeout: 5))
    element("capcap.toolbar.rectangle", in: app).click()
    canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.15))
      .click(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.7)))
    capture("10-screenshot-after-drawing", app: app)
    let undo = element("capcap.toolbar.undo", in: app)
    XCTAssertTrue(undo.isEnabled, app.debugDescription)
    undo.click()
    let redo = element("capcap.toolbar.redo", in: app)
    XCTAssertTrue(redo.isEnabled)
    redo.click()
    element("capcap.toolbar.confirm", in: app).click()
    XCTAssertFalse(element("screenshot-editor-window", in: app).exists)
    let data = try XCTUnwrap(pasteboard.data(forType: .png))
    let image = try XCTUnwrap(NSBitmapImageRep(data: data))
    XCTAssertEqual(image.pixelsWide, 320)
    XCTAssertEqual(image.pixelsHigh, 200)
  }

  private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  private func navigate(
    _ app: XCUIApplication,
    sidebarIdentifier: String,
    expectedHubIdentifier: String
  ) {
    openPage(String(sidebarIdentifier.dropFirst("settings-sidebar-".count)), in: app)
    XCTAssertTrue(
      element(expectedHubIdentifier, in: app).waitForExistence(timeout: 2),
      "Could not open \(expectedHubIdentifier)"
    )
  }

  private func openPage(_ page: String, in app: XCUIApplication) {
    let root: String
    if page.hasPrefix("clipboard") { root = "clipboardGeneral" }
    else if page == "launcherShortcuts" { root = "launcher" }
    else if page == "buttons" { root = "input" }
    else { root = page }
    let sidebar = element("settings-sidebar-\(root)", in: app)
    XCTAssertTrue(sidebar.waitForExistence(timeout: 2), "Missing \(root)")
    sidebar.click()
    let tab = element("settings-tab-\(page)", in: app)
    if tab.exists { tab.click() }
  }

  private func capture(_ name: String, app: XCUIApplication) {
    let settingsWindow = element("mactool-settings-window", in: app)
    let target = settingsWindow.exists ? settingsWindow : app
    let screenshot = XCTAttachment(screenshot: target.screenshot())
    screenshot.name = name
    screenshot.lifetime = .keepAlways
    add(screenshot)

    let accessibilityTree = XCTAttachment(string: app.debugDescription)
    accessibilityTree.name = "\(name)-accessibility"
    accessibilityTree.lifetime = .keepAlways
    add(accessibilityTree)
  }
}
