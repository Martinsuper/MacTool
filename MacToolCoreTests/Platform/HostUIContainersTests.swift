//
// HostUIContainersTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// 宿主统一 UI 容器四件套单元测试（W1 Track E）：
// - CommandPaletteModel：模糊匹配（标题/关键词/插件名加权、子序列兜底）、
//   MRU 同分决胜与空查询默认序、导航栈 push/replace/pop、键盘选中回绕、
//   Cmd+K 动作面板与 Esc 逐层裁决；
// - PluginSchemePathResolver：根内命中与 MIME 映射、路径穿越拒绝、
//   符号链接逃逸拒绝、缺文件 404、未知插件；
// - WindowPinningGeometry：8 槽位贴边帧、拖拽吸附与屏内钳制；
// - ApprovalQueueState：FIFO/决议簿、点击外部抑制与同 ID 重弹、
//   超时过期拒绝；
// - InteractiveUIHostModel 事件分发与 InteractiveFormLogic 表单
//   提交构建（归一化 + 校验）；桥消息解码与 HUD 状态机。
// 全部经注入时刻/手动 tick 确定性驱动，严禁真实等待。
//

import AppKit
import Foundation
import PluginSDK
import PluginUI
import XCTest

// MARK: - 夹具

/// 面板条目夹具（插件命令/关键词/插件名覆盖）。
private func hostUIEntries() -> [CommandPaletteEntry] {
    [
        .pluginCommand(
            title: "搜索条目",
            subtitle: "快速查找并复制",
            keywords: ["search", "find"],
            pluginID: "com.example.tools",
            pluginName: "示例工具",
            commandID: "com.example.tools.search",
            shortcut: "⌘P",
            actions: [
                InteractiveAction(id: "copy", title: "复制", kind: .copy),
                InteractiveAction(id: "open", title: "打开", kind: .openURL)
            ]
        ),
        .pluginCommand(
            title: "导出报告",
            subtitle: "生成 markdown",
            keywords: ["export", "report"],
            pluginID: "com.example.tools",
            pluginName: "示例工具",
            commandID: "com.example.tools.export"
        ),
        .localApplication(
            title: "Safari",
            keywords: ["browser", "浏览器"],
            bundleID: "com.apple.Safari"
        ),
        .action(
            id: "host.quit",
            title: "退出工具",
            subtitle: "关闭面板",
            keywords: ["quit"]
        )
    ]
}

/// 临时目录夹具（调用方负责删除）。
private func hostUITempRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("host-ui-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: true
    )
    return root
}

/// 写包内相对文件（自动建中间目录）。
private func hostUIWrite(_ root: URL, _ relativePath: String, _ text: String) throws {
    let url = root.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try Data(text.utf8).write(to: url)
}

/// 事件等价比较（InteractiveUIEvent 无 Equatable，经 JSON 表示比对）。
private func hostUIEventsEqual(
    _ lhs: InteractiveUIEvent, _ rhs: InteractiveUIEvent
) -> Bool {
    lhs.jsonRepresentation == rhs.jsonRepresentation
}

// MARK: - 测试用例

@MainActor
final class HostUIContainersTests: XCTestCase {
    // MARK: CommandPalette 模糊匹配

    /// 标题命中优先于副标题/关键词命中；子序列兜底（srch → 搜索…不，英文标题）。
    func testCommandPaletteFuzzyRanking() {
        let entries = hostUIEntries()
        // "search" 命中标题关键词（keywords 整词）应排在仅副标题含 search 者之前。
        let keywordRanked = CommandPaletteFuzzyMatcher.sortedEntries(
            entries, query: "search"
        )
        XCTAssertEqual(keywordRanked.first?.commandID, "com.example.tools.search")

        // 标题前缀命中（"搜" 为「搜索条目」前缀）压过副标题子串命中。
        let titleRanked = CommandPaletteFuzzyMatcher.sortedEntries(
            entries, query: "搜"
        )
        XCTAssertEqual(titleRanked.first?.title, "搜索条目")

        // 子序列兜底：s-r-c-h 按序出现在 search 中。
        let subsequence = CommandPaletteFuzzyMatcher.sortedEntries(
            entries, query: "srch"
        )
        XCTAssertEqual(subsequence.first?.commandID, "com.example.tools.search")

        // 插件名参与匹配：查插件名命中其两条命令（保持输入序）。
        let byPlugin = CommandPaletteFuzzyMatcher.sortedEntries(
            entries, query: "示例"
        )
        XCTAssertEqual(
            byPlugin.map(\.commandID),
            ["com.example.tools.search", "com.example.tools.export"]
        )

        // 完全无命中返回空；多词须全部命中才保留条目。
        XCTAssertTrue(CommandPaletteFuzzyMatcher.sortedEntries(entries, query: "zzzz").isEmpty)
        XCTAssertTrue(
            CommandPaletteFuzzyMatcher.sortedEntries(entries, query: "搜索 退出").isEmpty
        )
        // 打分纯函数：空查询恒 0。
        XCTAssertEqual(CommandPaletteFuzzyMatcher.score(query: "", entry: entries[0]), 0)
        XCTAssertNil(CommandPaletteFuzzyMatcher.score(query: "qqqq", entry: entries[0]))
    }

    /// MRU：空查询默认序按最近使用置顶；同分查询以 MRU 决胜；
    /// recordUse 后去重置顶且不重复。
    func testCommandPaletteMRUOrdering() {
        let entries = hostUIEntries()
        let model = CommandPaletteModel(entries: entries)
        // 空查询初始序 = 输入序。
        XCTAssertEqual(model.results.map(\.id), entries.map(\.id))

        model.recordUse(entryID: "com.example.tools.export")
        XCTAssertEqual(model.results.first?.id, "com.example.tools.export")
        model.recordUse(entryID: "com.example.tools.search")
        XCTAssertEqual(model.results.first?.id, "com.example.tools.search")
        XCTAssertEqual(model.results[1].id, "com.example.tools.export")
        // 去重：再次 recordUse 不产生重复项。
        model.recordUse(entryID: "com.example.tools.search")
        XCTAssertEqual(
            model.recentEntryIDs,
            ["com.example.tools.search", "com.example.tools.export"]
        )

        // 同分决胜：两条命令在 "示例" 查询下同分（插件名命中），MRU 在前者胜出。
        model.query = "示例"
        XCTAssertEqual(model.results.first?.id, "com.example.tools.search")
    }

    /// 键盘选中：下移/上移回绕、confirm 返回并记 MRU、结果重置回首项。
    func testCommandPaletteSelectionAndConfirm() async {
        var invoked: [String] = []
        let model = CommandPaletteModel(
            entries: hostUIEntries(),
            onInvokeEntry: { entry in invoked.append(entry.id) }
        )
        XCTAssertEqual(model.selectedEntry?.id, "com.example.tools.search")

        model.moveSelectionDown()
        XCTAssertEqual(model.selectedIndex, 1)
        model.moveSelectionUp()
        XCTAssertEqual(model.selectedIndex, 0)
        // 首项上移回绕到末项，末项下移回绕到首项。
        model.moveSelectionUp()
        XCTAssertEqual(model.selectedIndex, model.results.count - 1)
        model.moveSelectionDown()
        XCTAssertEqual(model.selectedIndex, 0)

        // 查询收窄后选中重置首项；清空查询恢复全集。
        model.query = "export"
        XCTAssertEqual(model.results.map(\.id), ["com.example.tools.export"])
        XCTAssertEqual(model.selectedIndex, 0)
        let confirmed = await model.confirmSelection()
        XCTAssertEqual(confirmed?.id, "com.example.tools.export")
        XCTAssertEqual(invoked, ["com.example.tools.export"])
        XCTAssertEqual(model.recentEntryIDs.first, "com.example.tools.export")

        model.query = "qqqq"
        XCTAssertNil(model.selectedEntry)
        let none = await model.confirmSelection()
        XCTAssertNil(none)
        XCTAssertEqual(invoked, ["com.example.tools.export"])
    }

    /// 导航栈与 Esc 逐层裁决：动作面板 > 退栈 > 收窗。
    func testCommandPaletteNavigationStackAndEscape() {
        var events: [InteractiveUIEvent] = []
        let model = CommandPaletteModel(
            entries: hostUIEntries(),
            onEvent: { events.append($0) }
        )
        let listView = InteractiveUIView.list(InteractiveListView(
            id: "root-list",
            sections: [InteractiveListSection(id: "s1", items: [
                InteractiveListItem(id: "i1", title: "条目一")
            ])]
        ))
        let detailView = InteractiveUIView.detail(InteractiveDetailView(
            id: "detail-1", markdown: "# 标题"
        ))

        // 栈空 Esc 直接收窗。
        XCTAssertEqual(model.handleEscape(), .shouldClose)
        XCTAssertNil(model.popView())

        model.pushView(listView)
        XCTAssertEqual(model.currentView?.id, "root-list")
        XCTAssertTrue(model.isShowingPushedView)
        model.pushView(detailView)
        XCTAssertEqual(model.currentView?.id, "detail-1")

        // Esc 先退栈（不关动作面板无关时）。
        XCTAssertEqual(model.handleEscape(), .poppedView)
        XCTAssertEqual(model.currentView?.id, "root-list")

        // replaceTopView 替换栈顶不增层。
        model.replaceTopView(detailView)
        XCTAssertEqual(model.currentView?.id, "detail-1")
        XCTAssertEqual(model.handleEscape(), .poppedView)
        XCTAssertNil(model.currentView)
        XCTAssertEqual(model.handleEscape(), .shouldClose)

        // replaceTopView 在空栈等价推入。
        model.replaceTopView(listView)
        XCTAssertEqual(model.viewStack.count, 1)
        model.resetNavigation()
        XCTAssertTrue(model.viewStack.isEmpty)

        // Cmd+K：有动作时开/关；无动作条目不打开。
        model.selectEntry(id: "com.example.tools.search")
        model.toggleActionPanel()
        XCTAssertTrue(model.isActionPanelPresented)
        // Esc 在动作面板展开时先关面板，不退栈。
        model.pushView(detailView)
        model.presentActionPanel()
        XCTAssertTrue(model.isActionPanelPresented)
        XCTAssertEqual(model.handleEscape(), .dismissedActionPanel)
        XCTAssertEqual(model.currentView?.id, "detail-1")
        XCTAssertEqual(model.handleEscape(), .poppedView)

        // 动作触发经事件回调发出并关闭面板。
        model.selectEntry(id: "com.example.tools.search")
        model.presentActionPanel()
        let triggered = model.triggerActionPanelItem(at: 1)
        XCTAssertEqual(triggered?.id, "open")
        XCTAssertFalse(model.isActionPanelPresented)
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(hostUIEventsEqual(
            events[0],
            .actionTriggered(actionID: "open", itemID: "com.example.tools.search", values: nil)
        ))
        // 无动作条目（Safari）无法开面板。
        model.selectEntry(id: "com.apple.Safari")
        model.presentActionPanel()
        XCTAssertFalse(model.isActionPanelPresented)

        // dispatch 直通注入回调。
        model.dispatch(event: .viewClosed)
        XCTAssertEqual(events.count, 2)
    }

    /// 导航键翻译纯函数（keyCode 表）。
    func testCommandPaletteKeyTranslator() {
        typealias Translator = CommandPaletteKeyTranslator
        XCTAssertEqual(
            Translator.translate(keyCode: 126, commandPressed: false, characters: nil), .up
        )
        XCTAssertEqual(
            Translator.translate(keyCode: 125, commandPressed: false, characters: nil), .down
        )
        XCTAssertEqual(
            Translator.translate(keyCode: 36, commandPressed: false, characters: nil), .confirm
        )
        XCTAssertEqual(
            Translator.translate(keyCode: 76, commandPressed: false, characters: nil), .confirm
        )
        XCTAssertEqual(
            Translator.translate(keyCode: 53, commandPressed: false, characters: nil), .escape
        )
        XCTAssertEqual(
            Translator.translate(keyCode: 40, commandPressed: true, characters: "k"), .commandK
        )
        XCTAssertEqual(
            Translator.translate(keyCode: 40, commandPressed: true, characters: "K"), .commandK
        )
        XCTAssertNil(Translator.translate(keyCode: 40, commandPressed: false, characters: "k"))
        XCTAssertNil(Translator.translate(keyCode: 0, commandPressed: false, characters: "a"))
    }

    // MARK: PluginSchemePathResolver

    /// 根内命中 + MIME 类型映射（html/js/css/json/svg/png/woff2 与未知兜底）。
    func testPluginSchemeResolverServesFilesAndMIME() throws {
        let root = try hostUITempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try hostUIWrite(root, "index.html", "<html></html>")
        try hostUIWrite(root, "assets/app.js", "console.log(1)")
        try hostUIWrite(root, "assets/style.css", "body{}")
        try hostUIWrite(root, "assets/data.json", "{}")
        try hostUIWrite(root, "assets/icon.svg", "<svg/>")
        try hostUIWrite(root, "assets/font.woff2", "wOF2")
        try hostUIWrite(root, "assets/logo.png", "PNG")
        try hostUIWrite(root, "assets/blob.bin", "bin")

        let roots = ["com.example.tools": root]
        func mime(_ path: String) throws -> String {
            let url = try XCTUnwrap(URL(string: "mactool-plugin://com.example.tools/\(path)"))
            let resolution = PluginSchemePathResolver.resolve(url: url, roots: roots)
            guard case .found(_, let mimeType) = resolution else {
                XCTFail("期望命中 \(path)，实际 \(resolution)")
                return ""
            }
            return mimeType
        }
        XCTAssertTrue(try mime("index.html").hasPrefix("text/html"))
        XCTAssertTrue(try mime("assets/app.js").hasPrefix("text/javascript"))
        XCTAssertTrue(try mime("assets/style.css").hasPrefix("text/css"))
        XCTAssertEqual(try mime("assets/data.json"), "application/json")
        XCTAssertEqual(try mime("assets/icon.svg"), "image/svg+xml")
        XCTAssertEqual(try mime("assets/logo.png"), "image/png")
        XCTAssertEqual(try mime("assets/font.woff2"), "font/woff2")
        XCTAssertEqual(try mime("assets/blob.bin"), "application/octet-stream")

        // 空路径回退 index.html；扩展名大小写不敏感。
        let emptyURL = try XCTUnwrap(URL(string: "mactool-plugin://com.example.tools/"))
        guard case .found = PluginSchemePathResolver.resolve(url: emptyURL, roots: roots) else {
            XCTFail("空路径应回退 index.html")
            return
        }
        XCTAssertEqual(
            PluginSchemePathResolver.mimeType(forPathExtension: "HTML"),
            PluginSchemePathResolver.mimeType(forPathExtension: "html")
        )
        XCTAssertEqual(
            PluginSchemePathResolver.mimeType(forPathExtension: "MJS"),
            PluginSchemePathResolver.mimeType(forPathExtension: "js")
        )

        // 缺文件 404、未知插件、错误 scheme。
        let missing = try XCTUnwrap(URL(string: "mactool-plugin://com.example.tools/nope.js"))
        XCTAssertEqual(
            PluginSchemePathResolver.resolve(url: missing, roots: roots), .notFound
        )
        let unknown = try XCTUnwrap(URL(string: "mactool-plugin://com.unknown.app/index.html"))
        XCTAssertEqual(
            PluginSchemePathResolver.resolve(url: unknown, roots: roots), .unknownPlugin
        )
        let wrongScheme = try XCTUnwrap(URL(string: "https://com.example.tools/index.html"))
        XCTAssertEqual(
            PluginSchemePathResolver.resolve(url: wrongScheme, roots: roots), .invalidRequest
        )
        // 目录路径不可当文件命中。
        XCTAssertEqual(
            PluginSchemePathResolver.resolve(
                pluginID: "com.example.tools", relativePath: "assets", roots: roots
            ),
            .notFound
        )
    }

    /// 路径穿越拒绝：.. 段、编码后穿越、绝对路径、符号链接逃逸均 403。
    func testPluginSchemeResolverRejectsTraversal() throws {
        let root = try hostUITempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try hostUIWrite(root, "index.html", "<html></html>")
        let outside = root.deletingLastPathComponent()
            .appendingPathComponent("secret-\(UUID().uuidString).txt")
        try Data("secret".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        // 根内链接指向根外文件（符号链接逃逸）。
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape.txt"),
            withDestinationURL: outside
        )

        let roots = ["com.example.tools": root]
        func resolution(_ relativePath: String) -> PluginSchemeResolution {
            PluginSchemePathResolver.resolve(
                pluginID: "com.example.tools", relativePath: relativePath, roots: roots
            )
        }
        XCTAssertEqual(resolution("../secret.txt"), .forbidden)
        XCTAssertEqual(resolution("assets/../../secret.txt"), .forbidden)
        XCTAssertEqual(resolution("/etc/passwd"), .forbidden)
        XCTAssertEqual(resolution("escape.txt"), .forbidden)
        // 编码穿越经 URL 路径解码后仍被拦。
        let encoded = try XCTUnwrap(
            URL(string: "mactool-plugin://com.example.tools/%2e%2e/secret.txt")
        )
        XCTAssertEqual(
            PluginSchemePathResolver.resolve(url: encoded, roots: roots), .forbidden
        )
        // 根内正常文件不受影响。
        guard case .found = resolution("index.html") else {
            XCTFail("根内 index.html 应命中")
            return
        }
    }

    // MARK: WindowPinningGeometry

    /// 8 槽位贴边帧（1000×800 屏、margin 10、窗 200×100，坐标系原点左下）。
    func testWindowPinningSlotFrames() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let size = CGSize(width: 200, height: 100)
        func origin(_ slot: WindowPinSlot) -> CGPoint {
            WindowPinningGeometry.frame(for: slot, size: size, in: screen, margin: 10).origin
        }
        XCTAssertEqual(origin(.topRight), CGPoint(x: 790, y: 690))
        XCTAssertEqual(origin(.topLeft), CGPoint(x: 10, y: 690))
        XCTAssertEqual(origin(.bottomRight), CGPoint(x: 790, y: 10))
        XCTAssertEqual(origin(.bottomLeft), CGPoint(x: 10, y: 10))
        XCTAssertEqual(origin(.middleRight), CGPoint(x: 790, y: 350))
        XCTAssertEqual(origin(.middleLeft), CGPoint(x: 10, y: 350))
        XCTAssertEqual(origin(.topCenter), CGPoint(x: 400, y: 690))
        XCTAssertEqual(origin(.bottomCenter), CGPoint(x: 400, y: 10))

        // JS slot 字符串与枚举一一对应。
        XCTAssertEqual(WindowPinSlot.topRight.rawValue, "top-right")
        XCTAssertEqual(WindowPinSlot.allCases.count, 8)
        XCTAssertEqual(WindowPinSlot(rawValue: "middle-left"), .middleLeft)

        // 紧凑/展开：展开用 expandedSize，紧凑用 compactSize（高差异）。
        let expanded = WindowPinningGeometry.frame(
            for: .bottomRight, expandedSize: CGSize(width: 400, height: 300),
            compactSize: CGSize(width: 400, height: 160),
            isExpanded: false, in: screen, margin: 10
        )
        XCTAssertEqual(expanded, CGRect(x: 590, y: 10, width: 400, height: 160))
        XCTAssertEqual(
            WindowPinningGeometry.resolvedSize(
                expandedSize: CGSize(width: 1, height: 2),
                compactSize: CGSize(width: 3, height: 4),
                isExpanded: true
            ),
            CGSize(width: 1, height: 2)
        )
    }

    /// 吸附：距槽位原点阈值内吸入、超阈值不吸；钳制把越界窗拉回屏内。
    func testWindowPinningSnapAndClamp() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let nearTopRight = CGRect(x: 770, y: 670, width: 200, height: 100)
        XCTAssertEqual(
            WindowPinningGeometry.nearestSlot(proposedFrame: nearTopRight, in: screen, margin: 10),
            .topRight
        )
        XCTAssertEqual(
            WindowPinningGeometry.snappedFrame(
                proposedFrame: nearTopRight, in: screen, margin: 10
            ),
            CGRect(x: 790, y: 690, width: 200, height: 100)
        )

        let center = CGRect(x: 400, y: 350, width: 200, height: 100)
        XCTAssertNil(
            WindowPinningGeometry.nearestSlot(proposedFrame: center, in: screen, margin: 10)
        )

        // 越界钳制：右溢出与负坐标拉回屏内，尺寸不变。
        let overflow = WindowPinningGeometry.clamped(
            CGRect(x: 900, y: -30, width: 200, height: 100), to: screen
        )
        XCTAssertEqual(overflow, CGRect(x: 800, y: 0, width: 200, height: 100))
        // 屏内帧原样。
        XCTAssertEqual(
            WindowPinningGeometry.clamped(center, to: screen), center
        )
        // snappedFrame 超阈值时退化为钳制结果。
        let far = CGRect(x: 950, y: 400, width: 200, height: 100)
        XCTAssertEqual(
            WindowPinningGeometry.snappedFrame(proposedFrame: far, in: screen, margin: 10),
            WindowPinningGeometry.clamped(far, to: screen)
        )
    }

    // MARK: ApprovalQueueState

    /// 审批规格夹具。
    private func hostUIApprovalSpec(timeout: Int = 120) -> ApprovalRequestSpec {
        ApprovalRequestSpec(
            title: "写入文件",
            reason: "插件请求写入 ~/notes.txt",
            fields: [ApprovalField(label: "路径", value: "~/notes.txt")],
            timeoutSeconds: timeout,
            approveLabel: "允许",
            rejectLabel: "拒绝"
        )
    }

    /// FIFO 队列、批准/拒绝决议簿与出队推进。
    func testApprovalQueueFIFOAndDecisions() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var state = ApprovalQueueState()
        XCTAssertNil(state.currentVisible)

        XCTAssertTrue(state.enqueue(id: "a", spec: hostUIApprovalSpec(), at: t0))
        XCTAssertTrue(state.enqueue(id: "b", spec: hostUIApprovalSpec(), at: t0))
        // 同 ID 在队去重。
        XCTAssertFalse(state.enqueue(id: "a", spec: hostUIApprovalSpec(), at: t0))
        XCTAssertEqual(state.currentVisible?.id, "a")

        let approved = state.resolveVisible(approved: true)
        XCTAssertEqual(approved?.id, "a")
        XCTAssertEqual(state.decision(for: "a"), ApprovalDecision(approved: true))
        XCTAssertEqual(state.currentVisible?.id, "b")

        let rejected = state.resolveVisible(approved: false, reason: "不信任")
        XCTAssertEqual(rejected?.id, "b")
        XCTAssertEqual(
            state.decision(for: "b"),
            ApprovalDecision(approved: false, reason: "不信任")
        )
        XCTAssertNil(state.currentVisible)
        XCTAssertNil(state.resolveVisible(approved: true))
        XCTAssertEqual(state.queue.count, 0)
    }

    /// 点击外部抑制（不决议）→ 同 ID 重弹；抑制项不算当前可见，
    /// 后续项可被展示（队列序跳过被抑制项）。
    func testApprovalSuppressionAndReenqueue() {
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        var state = ApprovalQueueState()
        _ = state.enqueue(id: "a", spec: hostUIApprovalSpec(), at: t0)
        _ = state.enqueue(id: "b", spec: hostUIApprovalSpec(), at: t0)

        // id 不符或无参：只点走可见项。
        XCTAssertFalse(state.dismissVisibleByOutsideClick(id: "b"))
        XCTAssertTrue(state.dismissVisibleByOutsideClick(id: "a"))
        XCTAssertTrue(state.isSuppressed("a"))
        XCTAssertNil(state.decision(for: "a"))
        XCTAssertEqual(state.currentVisible?.id, "b")

        // 点走 b 后无可见项，但队列仍在。
        XCTAssertTrue(state.dismissVisibleByOutsideClick())
        XCTAssertNil(state.currentVisible)
        XCTAssertEqual(state.queue.map(\.id), ["a", "b"])

        // 决议被抑制项可按 id 完成（宿主回调路径）。
        var state3 = state
        XCTAssertEqual(state3.resolve(id: "a", approved: false)?.id, "a")
        XCTAssertFalse(state3.isSuppressed("a"))
        XCTAssertEqual(state3.decision(for: "a"), ApprovalDecision(approved: false))

        // 同 ID 重新入队：先决议出队再入队，清抑制并清旧决议。
        XCTAssertTrue(state3.enqueue(id: "a", spec: hostUIApprovalSpec(), at: t0))
        XCTAssertNil(state3.decision(for: "a"))
        XCTAssertEqual(state3.queue.last?.id, "a")

        // 未出队时的同 ID 再请求：清抑制自动重弹，队列不重复。
        var state4 = state
        XCTAssertTrue(state4.enqueue(id: "a", spec: hostUIApprovalSpec(), at: t0))
        XCTAssertFalse(state4.isSuppressed("a"))
        XCTAssertEqual(state4.queue.map(\.id), ["a", "b"])
        XCTAssertEqual(state4.currentVisible?.id, "a")
        // 未被抑制时同 ID 再入队去重拒绝。
        XCTAssertFalse(state4.enqueue(id: "a", spec: hostUIApprovalSpec(), at: t0))
    }

    /// 超时过期：未到期不动、到期以拒绝决议出队并推进队首。
    func testApprovalTimeoutExpiresAsRejection() {
        let t0 = Date(timeIntervalSince1970: 3_000_000)
        var state = ApprovalQueueState()
        _ = state.enqueue(id: "short", spec: hostUIApprovalSpec(timeout: 30), at: t0)
        _ = state.enqueue(id: "long", spec: hostUIApprovalSpec(timeout: 600), at: t0)

        XCTAssertEqual(state.tick(now: t0.addingTimeInterval(29)), [])
        XCTAssertEqual(state.currentVisible?.id, "short")
        XCTAssertEqual(state.currentVisible?.remainingSeconds(at: t0), 30)

        XCTAssertEqual(state.tick(now: t0.addingTimeInterval(30)), ["short"])
        XCTAssertEqual(
            state.decision(for: "short"),
            ApprovalDecision(approved: false, reason: ApprovalQueueState.timeoutReason)
        )
        XCTAssertEqual(state.currentVisible?.id, "long")
        XCTAssertEqual(state.queue.map(\.id), ["long"])
        // 剩余秒数按入队基准线性递减。
        XCTAssertEqual(
            state.currentVisible?.remainingSeconds(at: t0.addingTimeInterval(599)), 1
        )
        XCTAssertEqual(state.tick(now: t0.addingTimeInterval(600)), ["long"])
        XCTAssertTrue(state.queue.isEmpty)
    }

    /// 控制器决议回调与外部点击抑制的接线（不建窗：presentsPanel 语义在
    /// 状态层验证，控制器 submit/hidePanel 改状态并回调）。
    func testApprovalControllerDecisionCallback() {
        let t0 = Date(timeIntervalSince1970: 4_000_000)
        let controller = HostApprovalPanelController(presentsPanel: false)
        var decisions: [String: ApprovalDecision] = [:]
        controller.onDecision = { id, decision in decisions[id] = decision }

        XCTAssertTrue(controller.submit(id: "x1", spec: hostUIApprovalSpec(), at: t0))
        XCTAssertFalse(controller.submit(id: "x1", spec: hostUIApprovalSpec(), at: t0))
        XCTAssertTrue(controller.dismissCurrentForOutsideClick())
        XCTAssertNil(controller.currentVisible)
        XCTAssertTrue(decisions.isEmpty)

        // 同 ID 再次请求：清抑制自动重弹（队列不重复）。
        XCTAssertTrue(controller.submit(id: "x1", spec: hostUIApprovalSpec(), at: t0))
        XCTAssertEqual(controller.currentVisible?.id, "x1")
        XCTAssertEqual(controller.state.queue.map(\.id), ["x1"])

        _ = controller.approveCurrent()
        XCTAssertEqual(decisions["x1"], ApprovalDecision(approved: true))
        XCTAssertNil(controller.currentVisible)
    }

    // MARK: InteractiveUI 事件分发与表单提交

    /// 宿主模型：三类子视图事件统一经 dispatch 发出，update 整视图替换。
    func testInteractiveUIHostDispatchesEvents() {
        var events: [InteractiveUIEvent] = []
        let listView = InteractiveUIView.list(InteractiveListView(
            id: "l1",
            sections: [InteractiveListSection(id: "s", items: [
                InteractiveListItem(id: "i1", title: "一")
            ])]
        ))
        let model = InteractiveUIHostModel(view: listView) { events.append($0) }

        model.dispatch(.searchChanged(query: "abc"))
        model.dispatch(.actionTriggered(actionID: "copy", itemID: "i1", values: nil))
        model.dispatch(.formSubmitted(values: ["name": .string("x")]))
        model.close()

        XCTAssertEqual(events.count, 4)
        XCTAssertTrue(hostUIEventsEqual(events[0], .searchChanged(query: "abc")))
        XCTAssertTrue(hostUIEventsEqual(
            events[1],
            .actionTriggered(actionID: "copy", itemID: "i1", values: nil
            )
        ))
        XCTAssertTrue(hostUIEventsEqual(
            events[2], .formSubmitted(values: ["name": .string("x")])
        ))
        XCTAssertTrue(hostUIEventsEqual(events[3], .viewClosed))

        let detailView = InteractiveUIView.detail(InteractiveDetailView(
            id: "d1", markdown: "正文"
        ))
        model.update(view: detailView)
        XCTAssertEqual(model.view.id, "d1")
    }

    /// 表单归一化与校验纯逻辑（控制器顶替/超时拒绝之外的提交构建路径）。
    func testInteractiveFormSubmissionBuildAndValidation() {
        let fields: [InteractiveFormField] = [
            InteractiveFormField(id: "name", kind: .text, title: "名称", required: true),
            InteractiveFormField(id: "secret", kind: .password, title: "密钥"),
            InteractiveFormField(id: "note", kind: .textArea, title: "备注"),
            InteractiveFormField(id: "enabled", kind: .toggle, title: "启用"),
            InteractiveFormField(
                id: "mode", kind: .dropdown, title: "模式", required: true,
                options: [
                    InteractiveFormOption(label: "快速", value: "fast"),
                    InteractiveFormOption(label: "慢速", value: "slow")
                ]
            ),
            InteractiveFormField(id: "file", kind: .filePicker, title: "文件")
        ]

        // 归一化：缺失 toggle 补 false、缺失 dropdown 补首选项、文本补空串。
        var normalized = InteractiveFormLogic.normalizedValues(fields: fields, values: [:])
        XCTAssertEqual(normalized["name"], .string(""))
        XCTAssertEqual(normalized["enabled"], .bool(false))
        XCTAssertEqual(normalized["mode"], .string("fast"))
        XCTAssertEqual(normalized["file"], .string(""))

        // 类型统一：数字转字符串、布尔字符串转布尔。
        normalized = InteractiveFormLogic.normalizedValues(fields: fields, values: [
            "name": .number(.int(42)),
            "enabled": .string("TRUE"),
            "mode": .string("slow"),
            "file": .string("/tmp/a.txt")
        ])
        XCTAssertEqual(normalized["name"], .string("42"))
        XCTAssertEqual(normalized["enabled"], .bool(true))
        XCTAssertEqual(normalized["mode"], .string("slow"))
        XCTAssertEqual(normalized["file"], .string("/tmp/a.txt"))

        // 校验：必填空文本、无效下拉选项分别报错；合格值全过。
        XCTAssertEqual(
            InteractiveFormLogic.validationErrors(fields: fields, values: ["name": .string("")]),
            ["name": InteractiveFormLogic.requiredError]
        )
        XCTAssertEqual(
            InteractiveFormLogic.validationErrors(fields: fields, values: [
                "name": .string("工具"),
                "mode": .string("bogus")
            ]),
            ["mode": InteractiveFormLogic.invalidOptionError]
        )
        XCTAssertTrue(InteractiveFormLogic.validationErrors(fields: fields, values: [
            "name": .string("工具"),
            "mode": .string("slow"),
            "enabled": .bool(true)
        ]).isEmpty)
    }

    // MARK: 桥与 HUD

    /// 桥消息解码：invoke/pin/unpin/expand/close/dialog 与畸形丢弃。
    func testManagedWebViewBridgeDecode() {
        typealias BridgeMessage = ManagedWebViewBridgeMessage
        XCTAssertEqual(
            BridgeMessage.decode(body: [
                "type": "invoke", "id": "inv-1",
                "command": "com.example.tools.search", "args": ["q": "x"]
            ]),
            .invoke(id: "inv-1", commandID: "com.example.tools.search", argsJSON: "{\"q\":\"x\"}")
        )
        XCTAssertEqual(
            BridgeMessage.decode(body: ["type": "pin", "slot": "bottom-right"]),
            .pin(slot: .bottomRight)
        )
        XCTAssertEqual(
            BridgeMessage.decode(body: ["type": "pin", "slot": "bogus-slot"]),
            .pin(slot: nil)
        )
        XCTAssertEqual(BridgeMessage.decode(body: ["type": "unpin"]), .unpin)
        XCTAssertEqual(
            BridgeMessage.decode(body: ["type": "expand", "expanded": true]),
            .expand(expanded: true)
        )
        XCTAssertEqual(
            BridgeMessage.decode(body: ["type": "expand"]),
            .expand(expanded: nil)
        )
        XCTAssertEqual(BridgeMessage.decode(body: ["type": "close"]), .close)
        XCTAssertEqual(
            BridgeMessage.decode(body: [
                "type": "dialog", "id": "d1", "action": "save",
                "options": ["defaultName": "a.txt"]
            ]),
            .dialogSave(id: "d1", optionsJSON: "{\"defaultName\":\"a.txt\"}")
        )
        // 畸形：非字典、缺 type、invoke 缺命令均丢弃。
        XCTAssertNil(BridgeMessage.decode(body: "hello"))
        XCTAssertNil(BridgeMessage.decode(body: ["command": "x"]))
        XCTAssertNil(BridgeMessage.decode(body: ["type": "invoke", "args": [:]]))
        XCTAssertNil(BridgeMessage.decode(body: ["type": "unknown-kind"]))

        // 注入脚本包含桥契约关键面。
        let source = ManagedWebViewBridge.scriptSource()
        XCTAssertTrue(source.contains("window.mactool"))
        XCTAssertTrue(source.contains("mactoolBridge"))
        XCTAssertTrue(source.contains("invoke"))
        XCTAssertTrue(ManagedWebViewBridge.pushEventScript(
            event: "ready", payloadJSON: "{\"ok\":true}"
        ).contains("mactool:event"))
        XCTAssertTrue(ManagedWebViewBridge.invokeResultScript(
            id: "inv-1", resultJSON: "{}"
        ).contains("mactool:invokeResult"))
    }

    /// HUD 状态机（不建窗）：展示/顶替/收起与时长规格保留。
    func testHUDPresenterStateMachine() {
        let presenter = HUDPresenter(position: .topCenter, presentsPanel: false)
        XCTAssertNil(presenter.current)
        XCTAssertFalse(presenter.isVisible)

        presenter.show(message: "已复制", icon: "doc.on.doc", durationMs: 1200)
        XCTAssertEqual(presenter.current?.message, "已复制")
        XCTAssertEqual(presenter.current?.icon, "doc.on.doc")
        XCTAssertEqual(presenter.current?.durationMs, 1200)
        XCTAssertTrue(presenter.isVisible)
        XCTAssertEqual(presenter.position, .topCenter)

        // 新提示顶替旧提示。
        presenter.show(HUDMessageSpec(message: "完成", durationMs: 800))
        XCTAssertEqual(presenter.current?.message, "完成")

        presenter.hide()
        XCTAssertNil(presenter.current)
        XCTAssertFalse(presenter.isVisible)
    }

    /// 托管 WebView 标准窗与浮窗均禁用 isReleasedWhenClosed，
    /// 关窗触发 onClose 立即释放控制器后再经 RunLoop drain 绝不双重释放崩溃。
    func testManagedWebViewWindowDisablesReleaseWhenClosedAndSurvivesCloseDrop() throws {
        for style in [ViewWindowStyle.standard, ViewWindowStyle.floatingPanel] {
            var controller: ManagedWebViewPanelController? = ManagedWebViewPanelController(
                spec: ManagedWebViewOpenSpec(
                    viewID: "main", title: "测试窗口", entry: "index.html",
                    width: 480, height: 320, style: style, pinnable: false
                ),
                pluginID: "com.example.webview-close",
                schemeRoots: [:]
            )
            let window = try XCTUnwrap(controller?.managedWindow)
            XCTAssertFalse(window.isReleasedWhenClosed, "style=\(style) 不得开启 isReleasedWhenClosed")
            var closeCount = 0
            controller?.onClose = {
                closeCount += 1
                controller = nil
            }
            window.close()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(closeCount, 1)
            XCTAssertNil(controller)
        }
    }

    /// Vite module 脚本在自定义 scheme 下经 CORS 头放行后实际执行。
    func testPluginSchemeHandlerLoadsViteModuleScriptWithCORS() throws {
        let root = try hostUITempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try hostUIWrite(
            root, "index.html",
            "<!doctype html><html><head><title>BOOT</title>"
                + "<script type=\"module\" crossorigin src=\"./assets/app.js\"></script>"
                + "</head><body></body></html>"
        )
        try hostUIWrite(root, "assets/app.js", "document.title = \"MODULE_OK\";")
        let controller = ManagedWebViewPanelController(
            spec: ManagedWebViewOpenSpec(
                viewID: "cors-main", title: "CORS 测试", entry: "index.html",
                width: 480, height: 320, style: .standard, pinnable: false
            ),
            pluginID: "com.example.webview-cors",
            schemeRoots: ["com.example.webview-cors": root]
        )
        controller.load()
        let deadline = Date().addingTimeInterval(5)
        var title: String?
        while Date() < deadline {
            var evaluated: String?
            controller.webView.evaluateJavaScript("document.title") { result, _ in
                evaluated = result as? String
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if evaluated == "MODULE_OK" {
                title = evaluated
                break
            }
        }
        XCTAssertEqual(title, "MODULE_OK")
    }

    /// WebView 具备 UI 委托且桥错误信封使页面 Promise 以错误消息 reject。
    func testManagedWebViewHasUIDelegateAndRejectsBridgeError() throws {
        XCTAssertEqual(ManagedWebViewBridge.bridgeErrorKey, "__mactoolBridgeError")
        let encoded = ManagedWebViewBridge.encodedBridgeError(message: "钥匙串未授权")
        XCTAssertEqual(
            ManagedWebViewBridge.extractBridgeError(from: encoded), "钥匙串未授权"
        )
        XCTAssertNil(ManagedWebViewBridge.extractBridgeError(from: ""))
        XCTAssertNil(ManagedWebViewBridge.extractBridgeError(from: "{}"))
        XCTAssertNil(
            ManagedWebViewBridge.extractBridgeError(
                from: "{\"__mactoolBridgeError\":\"\"}"
            )
        )
        let errorScript = ManagedWebViewBridge.invokeErrorScript(
            id: "inv-9", errorMessage: "钥匙串未授权"
        )
        XCTAssertTrue(errorScript.contains("mactool:invokeResult"))
        XCTAssertTrue(errorScript.contains("error"))
        XCTAssertTrue(errorScript.contains("inv-9"))
        XCTAssertTrue(errorScript.contains("钥匙串未授权"))

        let root = try hostUITempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try hostUIWrite(
            root, "index.html",
            "<!doctype html><html><head><title>BOOT</title></head><body><script>"
                + "window.__bridgeError = \"\";"
                + "window.mactool.invoke(\"fail-cmd\")"
                + ".then(function () { window.__bridgeError = \"RESOLVED\"; })"
                + ".catch(function (e) {"
                + "window.__bridgeError = e && e.message ? e.message : String(e);"
                + "});</script></body></html>"
        )
        let controller = ManagedWebViewPanelController(
            spec: ManagedWebViewOpenSpec(
                viewID: "bridge-error-main", title: "Bridge 错误测试", entry: "index.html",
                width: 480, height: 320, style: .standard, pinnable: false
            ),
            pluginID: "com.example.webview-bridge-error",
            schemeRoots: ["com.example.webview-bridge-error": root]
        )
        XCTAssertNotNil(controller.webView.uiDelegate)
        controller.onInvoke = { commandID, _ in
            commandID == "fail-cmd"
                ? ManagedWebViewBridge.encodedBridgeError(message: "钥匙串未授权")
                : "{}"
        }
        controller.load()
        let deadline = Date().addingTimeInterval(5)
        var captured: String?
        while Date() < deadline {
            var evaluated: String?
            controller.webView.evaluateJavaScript("window.__bridgeError") { result, _ in
                evaluated = result as? String
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if evaluated == "钥匙串未授权" {
                captured = evaluated
                break
            }
        }
        XCTAssertEqual(captured, "钥匙串未授权")
    }

    /// 推送视图在栈上时窗口层放行导航键，仅 Esc 退栈被消费。
    func testCommandPaletteHandleKeyPassesThroughWhenPushedViewActive() {
        let model = CommandPaletteModel(entries: hostUIEntries())
        let controller = CommandPalettePanelController(model: model)
        model.pushView(InteractiveUIView.list(InteractiveListView(
            id: "pushed-list",
            sections: [InteractiveListSection(id: "s1", items: [
                InteractiveListItem(id: "i1", title: "条目一")
            ])]
        )))
        XCTAssertTrue(model.isShowingPushedView)
        XCTAssertFalse(controller.handleKey(.up))
        XCTAssertFalse(controller.handleKey(.down))
        XCTAssertFalse(controller.handleKey(.confirm))
        XCTAssertFalse(controller.handleKey(.commandK))
        XCTAssertTrue(model.isShowingPushedView)
        XCTAssertTrue(controller.handleKey(.escape))
        XCTAssertFalse(model.isShowingPushedView)
        XCTAssertTrue(controller.handleKey(.up))
    }
}
