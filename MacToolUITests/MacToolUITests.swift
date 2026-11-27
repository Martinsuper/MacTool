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
    XCTAssertTrue(element("screenshot-editor-copy", in: app).exists)
  }

  /// 关于页「复制诊断信息」：验证按钮可用、复制成功提示生效，并读回剪贴板内容做结构断言。
  /// 复制前备份、结束后恢复剪贴板，避免影响本机内容。
  func testAboutPageCopiesDiagnostics() throws {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-settings", "enable-testing"]
    app.launch()

    XCTAssertTrue(element("mactool-settings-window", in: app).waitForExistence(timeout: 5))
    openPage("about", in: app)

    let pasteboard = NSPasteboard.general
    // 快照为「类型 + 数据」，恢复时重建条目：旧条目已归属另一个 pasteboard，不能直接写回。
    let backup = pasteboard.pasteboardItems?.map { item in
      item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
    }
    defer {
      pasteboard.clearContents()
      if let backup {
        pasteboard.writeObjects(backup.map { entries in
          let item = NSPasteboardItem()
          for (type, data) in entries { item.setData(data, forType: type) }
          return item
        })
      }
    }

    let copy = element("about-copy-diagnostics", in: app)
    XCTAssertTrue(copy.waitForExistence(timeout: 3), app.debugDescription)
    copy.click()

    let copiedHint = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "label CONTAINS %@", "已复制"),
      object: copy
    )
    XCTAssertEqual(XCTWaiter().wait(for: [copiedHint], timeout: 3), .completed, "复制后应显示成功提示")

    let copied = pasteboard.string(forType: .string) ?? ""
    XCTAssertTrue(copied.contains("MacTool 诊断信息"), copied)
    XCTAssertTrue(copied.contains("macOS 版本"), copied)
    XCTAssertTrue(copied.contains("辅助功能"), copied)
    XCTAssertTrue(copied.contains("剪贴板数据库"), copied)
    print("DIAGNOSTICS_SAMPLE_BEGIN\n\(copied)\nDIAGNOSTICS_SAMPLE_END")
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
