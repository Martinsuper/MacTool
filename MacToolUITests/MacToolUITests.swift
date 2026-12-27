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
    UITestTextInput.paste("duanluyao", into: trigger)
    UITestTextInput.paste("duanluyao1", into: candidate)
    element("quick-phrase-save", in: app).click()
    // 编辑页关闭是动画收尾过程：等待消失而非立即断言（慢机器上立即断言必竞态）。
    XCTAssertFalse(trigger.waitForExistence(timeout: 3), "保存后编辑页应关闭")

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

  @MainActor
  func testScreenshotMoreDismissesWithoutClosingEditor() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-classic-editor"]
    app.launch()
    let more = element("capcap.toolbar.more", in: app)
    let marker = element("capcap.toolbar.marker", in: app)
    let copy = element("capcap.toolbar.confirm", in: app)
    XCTAssertTrue(more.waitForExistence(timeout: 5))
    XCTAssertFalse(marker.exists)
    let close = element("capcap.toolbar.close", in: app)
    XCTAssertGreaterThan(copy.frame.minX, close.frame.maxX)
    XCTAssertEqual(copy.frame.midY, close.frame.midY, accuracy: 2)
    more.click()
    XCTAssertTrue(marker.waitForExistence(timeout: 2))
    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(marker.waitForNonExistence(timeout: 2))
    XCTAssertTrue(copy.exists)
    more.click()
    marker.click()
    XCTAssertTrue(marker.waitForNonExistence(timeout: 2))
    XCTAssertTrue(copy.exists)
  }

  func testScreenshotEditorOpensWithAnImage() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-screenshot"]
    app.launch()

    XCTAssertTrue(element("screenshot-editor-window", in: app).waitForExistence(timeout: 5))
    XCTAssertTrue(element("screenshot-editor-canvas", in: app).exists, app.debugDescription)
    XCTAssertTrue(element("screenshot-editor-copy", in: app).exists)
  }

  /// PASI-127 L3: drive the OCR result page's 复制 / 翻译回写 / 恢复原文 / 搜索
  /// entries through the real UI. Launch hooks provide deterministic text and a
  /// search recorder so no browser is opened and Vision input is not required.
  func testOCRResultToolsEndToEnd() throws {
    let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("mactool-ui-test-search.log")
    try? FileManager.default.removeItem(at: logURL)

    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-ocr", "--ui-test-search-log", logURL.path]
    app.launch()

    XCTAssertTrue(element("screenshot-editor-window", in: app).waitForExistence(timeout: 5))
    let result = element("ocr-result-text", in: app)
    XCTAssertTrue(result.waitForExistence(timeout: 3), app.debugDescription)
    let original = "MacTool OCR 测试文本 Hello"
    XCTAssertTrue(textValue(of: result).contains(original), textValue(of: result))

    let snapshot = snapshotPasteboard()
    defer { restorePasteboard(snapshot) }
    element("ocr-copy", in: app).click()
    XCTAssertEqual(NSPasteboard.general.string(forType: .string), original)

    element("ocr-translate", in: app).click()
    let writeBack = element("ocr-write-back", in: app)
    XCTAssertTrue(writeBack.waitForExistence(timeout: 3), app.debugDescription)
    writeBack.click()
    XCTAssertTrue(element("ocr-written-back", in: app).waitForExistence(timeout: 2))
    let translated = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value CONTAINS[c] %@ OR label CONTAINS[c] %@",
                             "MacTool UI 测试译文", "MacTool UI 测试译文"),
      object: result
    )
    XCTAssertEqual(XCTWaiter().wait(for: [translated], timeout: 3), .completed)

    element("ocr-revert", in: app).click()
    let reverted = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value CONTAINS[c] %@ OR label CONTAINS[c] %@", original, original),
      object: result
    )
    XCTAssertEqual(XCTWaiter().wait(for: [reverted], timeout: 3), .completed)

    element("ocr-search", in: app).click()
    var logged = ""
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline, logged.isEmpty {
      logged = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
      if logged.isEmpty { Thread.sleep(forTimeInterval: 0.1) }
    }
    XCTAssertTrue(logged.contains("bing\t\(original)"), "搜索日志: \(logged)")
    element("ocr-close", in: app).click()
  }

  /// PASI-127 L3: observe upload progress, the result sheet and the history
  /// list in one flow. The uploader is a local test seam and history is stored
  /// in a throwaway file, so no network or user data is involved.
  func testUploadProgressAndHistoryEndToEnd() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-test-mode", "--ui-test-open-screenshot"]
    app.launch()

    XCTAssertTrue(element("screenshot-editor-window", in: app).waitForExistence(timeout: 5))
    element("screenshot-uitest-upload", in: app).click()

    let progress = element("screenshot-upload-progress", in: app)
    XCTAssertTrue(progress.waitForExistence(timeout: 5), app.debugDescription)
    let fraction = progressFraction(of: progress)
    XCTAssertGreaterThan(fraction, 0, "上传进度值: \(progress.value ?? "")")

    XCTAssertTrue(element("ocr-result-text", in: app).waitForExistence(timeout: 5), app.debugDescription)
    element("ocr-close", in: app).click()

    element("screenshot-uitest-history", in: app).click()
    XCTAssertTrue(element("upload-history-row", in: app).waitForExistence(timeout: 3), app.debugDescription)
    XCTAssertTrue(app.staticTexts["mactool-ui-test.png"].waitForExistence(timeout: 2), app.debugDescription)
    XCTAssertTrue(app.staticTexts["https://example.invalid/mactool-ui-test.png"].exists)
    element("upload-history-close", in: app).click()
    // The app writes to its own temporary store, so the user's history is
    // untouched; file-mode persistence is covered by core tests.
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

  private typealias PasteboardSnapshot = [[(NSPasteboard.PasteboardType, Data)]]

  private func snapshotPasteboard() -> PasteboardSnapshot {
    NSPasteboard.general.pasteboardItems?.map { item in
      item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
    } ?? []
  }

  private func restorePasteboard(_ snapshot: PasteboardSnapshot) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.writeObjects(snapshot.map { entries in
      let item = NSPasteboardItem()
      for (type, data) in entries { item.setData(data, forType: type) }
      return item
    })
  }

  private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  /// SwiftUI puts text in AX value on some macOS versions and in AX label on others.
  private func textValue(of element: XCUIElement) -> String {
    element.label.isEmpty ? ((element.value as? String) ?? "") : element.label
  }

  /// ProgressIndicator exposes its AX value either as a string or as NSNumber.
  private func progressFraction(of element: XCUIElement) -> Double {
    if let text = element.value as? String { return Double(text) ?? 0 }
    if let number = element.value as? NSNumber { return number.doubleValue }
    return 0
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
