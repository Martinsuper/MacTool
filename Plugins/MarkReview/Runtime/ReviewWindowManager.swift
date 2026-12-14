import AppKit
import Darwin
import Foundation
import WebKit

// 单窗元数据与窗口条目（文件级类型，避免嵌套深度告警）。
/// 单窗元数据（持久化形态与旧版 window-state.json 对等，键名 snake_case）。
struct WindowMetaState: Codable {
    var requestId: String?
    var pinned = false
    var slot: String?
    var expanded = false
    var degraded = false
    var savedGeometry: [Double]?
    var createdAt: Int = 0
    var overLimit = false
    var programmaticMoveUntil: Int64 = 0

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case pinned
        case slot
        case expanded
        case degraded
        case savedGeometry = "saved_geometry"
        case createdAt = "created_at"
        case overLimit = "over_limit"
        case programmaticMoveUntil = "programmatic_move_until"
    }
}

/// 一个已打开窗口的全部句柄（强引用保活至关闭）。
struct WindowEntry {
    let label: String
    let panel: ReviewPanel
    let webView: WKWebView
    let bridge: WebBridgeHandler
}

/// 审阅窗口管理器：多窗口/文档/pending 通道/钉位槽位/层级降级/状态持久化。
/// 语义与旧版 bridge.rs 逐项对等（设计 §3.6）：
/// 每评审一窗（label review-N）、上限 6、槽位几何抄录旧版常量、
/// 程序化移动后 800ms 抑制吸附、拖动停止 320ms 后距槽位 <48 吸附、
/// 点击外部降级未钉窗口、主窗口关闭只隐藏、Dock 徽标为 pending 数。
@MainActor
final class ReviewWindowManager: NSObject, ReviewPresenting, NSWindowDelegate {
    // MARK: - 常量（抄录 bridge.rs）

    // 槽位常量与标签见 ReviewSlots（独立文件，控制类体长度）。

    // MARK: - 状态

    /// 已打开窗口（按 label）。
    var windows: [String: WindowEntry] = [:]
    /// 每窗文档（前端按 label 拉取）。
    var documents: [String: MarkReviewDocument] = [:]
    /// 每窗元数据（镜像旧版 window_meta 表）。
    var metas: [String: WindowMetaState] = [:]
    /// 待裁决通道（requestId → 续体）。
    private var pending: [String: CheckedContinuation<MarkReviewResult, Error>] = [:]
    /// 评审窗口计数器（label/id 生成）。
    private var counter = 0
    /// HTTP 桥服务（与管理器同生命周期）。
    private var httpServer: ReviewHTTPServer?
    /// 桥是否已启动（statusSnapshot.running 口径）。
    private(set) var bridgeRunning = false
    /// 桥所有权锁 fd（flock 选主；-1 表示未持有）。
    private var lockFD: Int32 = -1
    /// 是否为桥所有者（server.json 的写方）；非所有者走远程转发。
    private var isBridgeOwner = false
    /// 远程模式下缓存的主实例端口。
    private var remotePortCache: Int?
    /// 已停机标记（teardown 后 present 直接以 channelClosed 拒绝）。
    private var tornDown = false
    /// 全局点击监听句柄（保活到 stopBridge）。
    private var outsideClickMonitor: Any?
    /// 拖动吸附防抖任务（按 label）。
    private var snapWorkItems: [String: DispatchWorkItem] = [:]
    /// 程序化 become-key 抑制集：建窗时主动 makeKey 只为解除 WebKit 绘制节流，
    /// 不应连带把应用激活到前台（与旧版不抢焦点的唤起一致）。
    private var suppressActivationOnNextKey: Set<String> = []
    /// 启动时读到的持久化主窗 meta（首次建主窗时恢复）。
    private var persistedMainMeta: WindowMetaState?

    override init() {
        persistedMainMeta = Self.loadPersistedState()["main"]
        super.init()
    }

    // MARK: - 桥生命周期

    /// 启动 HTTP 桥（幂等）：清理注册表残留后 flock 选主——抢到锁的一方
    /// 起服务并写 server.json，未抢到者进远程模式（经 HTTP 转发到主实例）。
    func startBridgeIfNeeded() {
        guard !bridgeRunning else { return }
        tornDown = false
        MarkReviewMCPRegistry.pruneStale()
        _ = tryClaimBridgeOwnership()
        bridgeRunning = true
    }

    /// 尝试取得桥所有权（flock 非阻塞）：成功则起本机服务、装外部点击监听。
    @discardableResult
    private func tryClaimBridgeOwnership() -> Bool {
        if isBridgeOwner { return true }
        try? FileManager.default.createDirectory(at: MarkReviewPaths.markReviewDirectory, withIntermediateDirectories: true)
        let lockURL = MarkReviewPaths.markReviewDirectory.appendingPathComponent("server.lock")
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return false }
        if Darwin.lockf(fd, F_TLOCK, 0) != 0 {
            Darwin.close(fd)
            return false
        }
        lockFD = fd
        isBridgeOwner = true
        remotePortCache = nil
        let server = ReviewHTTPServer(manager: self)
        httpServer = server
        server.start()
        installOutsideClickMonitor()
        return true
    }

    /// 远程模式解析主实例端口：读 server.json 并探活；发现主实例已死则接管。
    /// 全部失败返回 nil（调用方回退本地呈现）。
    private func resolveRemotePort() async -> Int? {
        if isBridgeOwner { return nil }
        if let remotePortCache {
            // 缓存命中先探活：所有者重启换端口后死端口不再被误用（M1）。
            if await ReviewHTTPClient.health(port: remotePortCache, timeout: 0.5) {
                return remotePortCache
            }
            self.remotePortCache = nil
        }
        for _ in 0..<50 {
            if let info = ReviewServerInfo.read(), info.pid != Darwin.getpid(),
                MarkReviewMCPRegistry.isAlive(info.pid),
                await ReviewHTTPClient.health(port: info.port, timeout: 0.5) {
                remotePortCache = info.port
                return info.port
            }
            if tryClaimBridgeOwnership() { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    /// 远程状态（非所有者时取主实例状态；是所有者或不可达返回 nil）。
    func remoteStatus() async -> MarkReviewStatus? {
        guard !isBridgeOwner, let port = await resolveRemotePort() else { return nil }
        return try? await ReviewHTTPClient.getStatus(port: port)
    }

    /// 停桥：关本机服务（所有者时）、释放所有权锁、移除外部点击监听（pending 不在此处理）。
    func stopBridge() {
        httpServer?.stop()
        httpServer = nil
        bridgeRunning = false
        if lockFD >= 0 {
            Darwin.lockf(lockFD, F_ULOCK, 0)
            Darwin.close(lockFD)
            lockFD = -1
        }
        isBridgeOwner = false
        remotePortCache = nil
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    /// 整体停机：以 cancelled 兑现全部 pending、停桥、终止注册表内 MCP 进程。
    func teardown() {
        tornDown = true
        cancelAllPending(comment: "审阅提交前窗口已关闭。")
        stopBridge()
        MarkReviewMCPRegistry.terminateAll()
    }

    // MARK: - ReviewPresenting

    /// 从模式呈现：经 HTTP 转发到主实例（等待路径取裁决结果，非等待取窗口标签）。
    private func presentRemotely(document: MarkReviewDocument, waitForReview: Bool, port: Int) async throws -> (label: String, result: MarkReviewResult?) {
        let request = MarkReviewReviewRequest(
            content: document.content,
            filePath: document.filePath,
            title: document.title,
            waitForReview: waitForReview
        )
        do {
            if waitForReview {
                let response = try await ReviewHTTPClient.postReview(port: port, request: request)
                if response.status >= 400 {
                    throw MarkReviewBridgeFailure(message: "Mark Review 返回 HTTP \(response.status)：\(response.body)")
                }
                let result = try JSONDecoder().decode(MarkReviewResult.self, from: Data(response.body.utf8))
                return ("remote", result)
            }
            let opened = try await ReviewHTTPClient.postOpen(port: port, request: request)
            return (opened.label, nil)
        } catch let error as MarkReviewBridgeFailure {
            throw error
        } catch {
            throw ReviewBridgeError.channelClosed
        }
    }

    func present(document: MarkReviewDocument, waitForReview: Bool) async throws -> (label: String, result: MarkReviewResult?) {
        if tornDown {
            throw ReviewBridgeError.channelClosed
        }
        if !isBridgeOwner {
            if let port = await resolveRemotePort() {
                return try await presentRemotely(document: document, waitForReview: waitForReview, port: port)
            }
            guard isBridgeOwner else {
                // 有主但不可达：报错而非本地建窗（避免双实例 split-brain，M2）。
                throw MarkReviewBridgeFailure(message: "无法连接 Mark Review 主实例")
            }
            // resolve 期间已接管所有权：落到下方本地呈现。
        }
        counter += 1
        let label = "review-\(counter)"
        var doc = document
        var meta = WindowMetaState()
        meta.createdAt = Self.nowSecs()
        // 与旧版一致：上限内第 6 窗（含本窗）即置 over_limit（文档插入前计数 +1 等价于插入后计数）。
        meta.overLimit = (reviewWindowCount() + 1) >= ReviewSlots.maxReviewWindows
        documents[label] = doc
        if waitForReview {
            let requestId = Self.nextRequestId()
            doc.requestId = requestId
            documents[label] = doc
            meta.requestId = requestId
            metas[label] = meta
            let entry = makeWindow(label: label, title: Self.windowTitle(for: doc), size: NSSize(width: 1040, height: 760))
            entry.panel.orderFrontRegardless()
            refreshDockBadge()
            let result = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MarkReviewResult, Error>) in
                    MainActor.assumeIsolated {
                        if Task.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            pending[requestId] = continuation
                        }
                    }
                }
            } onCancel: {
                // 宿主期限/客户端断开取消时摘除 pending 并以取消兑现，防永久泄漏（M3）。
                Task { @MainActor in
                    if let continuation = pending.removeValue(forKey: requestId) {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            }
            return (label, result)
        }
        metas[label] = meta
        // 非等待路径异步建窗并立即返回（与旧版 create_review_window 一致：
        // 首次 WKWebView 初始化可能耗时数秒，不得阻塞 HTTP 响应）。
        let windowTitle = Self.windowTitle(for: doc)
        Task { @MainActor [weak self] in
            guard let self, !tornDown else { return }
            let entry = makeWindow(label: label, title: windowTitle, size: NSSize(width: 1040, height: 760))
            entry.panel.orderFrontRegardless()
            refreshDockBadge()
        }
        return (label, nil)
    }

    func openInbox() {
        if !isBridgeOwner {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let port = await self.resolveRemotePort() {
                    try? await ReviewHTTPClient.postOpenInbox(port: port)
                } else if self.isBridgeOwner {
                    self.openInboxLocal()
                }
            }
            return
        }
        openInboxLocal()
    }

    private func openInboxLocal() {
        if windows["inbox"] != nil {
            focusWindow(label: "inbox")
            return
        }
        var meta = WindowMetaState()
        meta.pinned = true
        meta.createdAt = Self.nowSecs()
        metas["inbox"] = meta
        let entry = makeWindow(label: "inbox", title: "评审列表", size: NSSize(width: 380, height: 520))
        entry.panel.orderFrontRegardless()
    }

    func focusWindow(label: String) {
        if !isBridgeOwner {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let port = await self.resolveRemotePort() {
                    try? await ReviewHTTPClient.postFocus(port: port, label: label)
                } else if self.isBridgeOwner {
                    self.focusWindowLocal(label: label)
                }
            }
            return
        }
        focusWindowLocal(label: label)
    }

    private func focusWindowLocal(label: String) {
        guard let entry = windows[label] else { return }
        if entry.panel.isMiniaturized {
            entry.panel.deminiaturize(nil)
        }
        var meta = meta(for: label)
        if !meta.pinned && meta.degraded {
            applyLevel(front: true, entry: entry)
            meta.degraded = false
            metas[label] = meta
        }
        entry.panel.makeKeyAndOrderFront(nil)
        NSApp.setActivationPolicy(.regular)
    }

    func reviewList() -> [ReviewListItemData] {
        let now = Self.nowSecs()
        let items = windows.keys
            .filter { $0.hasPrefix("review-") }
            .map { label -> ReviewListItemData in
                let meta = meta(for: label)
                let waiting = meta.requestId.map { pending[$0] != nil } ?? false
                return ReviewListItemData(
                    label: label,
                    title: documents[label]?.title,
                    pinned: meta.pinned,
                    slot: meta.slot,
                    degraded: meta.degraded,
                    waitingSecs: meta.createdAt > 0 ? max(now - meta.createdAt, 0) : 0,
                    state: waiting ? "待审阅" : "预览中"
                )
            }
        return items.sorted { lhs, rhs in
            (metas[lhs.label]?.createdAt ?? 0) < (metas[rhs.label]?.createdAt ?? 0)
        }
    }

    func statusSnapshot() -> MarkReviewStatus {
        MarkReviewStatus(
            running: bridgeRunning,
            windows: windows.keys.sorted(),
            pending: pending.count
        )
    }

    // MARK: - 主窗口

    /// 确保主窗口存在（已存在仅前置/去最小化）；initialDocument 非 nil 时为其文档。
    func ensureMainWindow(initialDocument: MarkReviewDocument? = nil) {
        if let entry = windows["main"] {
            if let initialDocument {
                // 主窗已存在时不丢弃新文档：更新存储并经 open-document 事件投递（m6）。
                documents["main"] = initialDocument
                emitDocument(initialDocument, to: entry)
            }
            if entry.panel.isMiniaturized {
                entry.panel.deminiaturize(nil)
            }
            entry.panel.orderFrontRegardless()
            entry.panel.makeKey()
            return
        }
        if let initialDocument {
            documents["main"] = initialDocument
        }
        var meta = metas["main"] ?? WindowMetaState()
        if let persistedMainMeta {
            meta = persistedMainMeta
            metas["main"] = meta
        }
        let title = initialDocument.flatMap { Self.windowTitle(for: $0) } ?? "Mark Review"
        let entry = makeWindow(label: "main", title: title, size: NSSize(width: 1040, height: 760))
        // 新窗默认前置层级：恢复的 degraded 标志须清零，否则之后永不降级（m7）。
        if meta.degraded {
            meta.degraded = false
            metas["main"] = meta
        }
        // 启动恢复：主窗口上次钉位重新生效（持久化口径与旧版一致）。
        if meta.pinned, let slot = meta.slot, let rect = screenRect(for: entry.panel) {
            applyFrame(entry.panel, Self.slotCompactFrame(slot, rect))
            applyLevel(front: true, entry: entry)
        }
        entry.panel.orderFrontRegardless()
    }

    /// 向已存在窗口投递新文档（前端 open-document 监听；页面未就绪时由
    /// get_document_for_window 兜底，故此处失败无害）。
    private func emitDocument(_ document: MarkReviewDocument, to entry: WindowEntry) {
        guard let data = try? JSONEncoder().encode(document),
            let payload = String(data: data, encoding: .utf8)
        else { return }
        entry.webView.evaluateJavaScript(
            "window.__MR_emit && window.__MR_emit('open-document', \(payload))",
            completionHandler: nil
        )
    }

    // MARK: - 文档与裁决通道（WebBridge 用）

    func document(for label: String) -> MarkReviewDocument? {
        documents[label]
    }

    func panel(for label: String) -> ReviewPanel? {
        windows[label]?.panel
    }

    /// 兑现一次待裁决请求（批准/修改均走此路；重复或未知 id 返回 false）。
    /// 兑现后清除窗口的请求关联，非主窗口 1.2 秒后自动关闭（与旧版一致）。
    func resolve(requestId: String, result: MarkReviewResult) -> Bool {
        guard let continuation = pending.removeValue(forKey: requestId) else { return false }
        let label = metas.first { $0.value.requestId == requestId }?.key
        if let label {
            metas[label]?.requestId = nil
            if var doc = documents[label], doc.requestId == requestId {
                doc.requestId = nil
                documents[label] = doc
            }
        }
        continuation.resume(returning: result)
        refreshDockBadge()
        if let label, label != "main" {
            scheduleAutoClose(label: label)
        }
        return true
    }

    /// 窗口在裁决前被关闭：以 cancelled 结果兑现其请求。
    private func cancelForLabel(_ label: String) {
        guard let requestId = metas[label]?.requestId,
            let continuation = pending.removeValue(forKey: requestId)
        else { return }
        continuation.resume(returning: MarkReviewResult(
            status: "cancelled",
            content: "",
            comment: "审阅窗口已关闭，该评审已取消。",
            filePath: nil
        ))
        refreshDockBadge()
    }

    /// 全部未决请求统一兑现（停机路径，批注为停机文案）。
    private func cancelAllPending(comment: String) {
        let all = pending
        pending.removeAll()
        for (requestId, continuation) in all {
            if let label = metas.first(where: { $0.value.requestId == requestId })?.key {
                metas[label]?.requestId = nil
            }
            continuation.resume(returning: MarkReviewResult(
                status: "cancelled",
                content: "",
                comment: comment,
                filePath: nil
            ))
        }
        refreshDockBadge()
    }

    private func scheduleAutoClose(label: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard let self, windows[label] != nil, metas[label]?.requestId == nil else { return }
            windows[label]?.panel.performClose(nil)
        }
    }

    // MARK: - 窗口创建

    @discardableResult
    private func makeWindow(label: String, title: String, size: NSSize) -> WindowEntry {
        let panel = ReviewPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = title
        panel.level = NSWindow.Level(rawValue: 25)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let bridge = WebBridgeHandler(label: label, manager: self)
        let webView = ReviewWebViewFactory.makeWebView(label: label, bridge: bridge)
        panel.contentView = webView
        panel.center()
        let entry = WindowEntry(label: label, panel: panel, webView: webView, bridge: bridge)
        windows[label] = entry
        suppressActivationOnNextKey.insert(label)
        panel.orderFrontRegardless()
        panel.makeKey()
        return entry
    }

    /// 按文档表计数（非等待路径异步建窗，窗口表会滞后于文档表）。
    private func reviewWindowCount() -> Int {
        documents.keys.filter { $0.hasPrefix("review-") }.count
    }

    func meta(for label: String) -> WindowMetaState {
        if let existing = metas[label] { return existing }
        let created = WindowMetaState()
        metas[label] = created
        return created
    }

    private func label(for window: NSWindow) -> String? {
        windows.first { $0.value.panel === window }?.key
    }

    // MARK: - 层级与降级

    /// 置顶层级切换：front 时浮于所有 Space，降级时回普通层级并退出全 Space 集合。
    func applyLevel(front: Bool, entry: WindowEntry) {
        if front {
            entry.panel.level = NSWindow.Level(rawValue: 25)
            entry.panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        } else {
            entry.panel.level = .normal
            entry.panel.collectionBehavior = [.managed]
        }
    }

    private func degrade(_ label: String) {
        guard let entry = windows[label] else { return }
        var meta = meta(for: label)
        guard !meta.pinned, !meta.degraded else { return }
        applyLevel(front: false, entry: entry)
        meta.degraded = true
        metas[label] = meta
    }

    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            let point = event.locationInWindow
            Task { @MainActor in
                self?.degradeOutside(point)
            }
        }
    }

    /// 点击落在窗口外时降级未钉窗口（与旧版 degrade_unpinned_outside 对等）。
    private func degradeOutside(_ point: NSPoint) {
        for (label, entry) in windows {
            let meta = meta(for: label)
            guard !meta.pinned, !meta.degraded else { continue }
            if !entry.panel.frame.contains(point) {
                degrade(label)
            }
        }
    }

    private func refreshDockBadge() {
        let count = pending.count
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    // MARK: - 拖动吸附（停止移动 320ms 后距槽位 <48 判定）

    private func scheduleSnapCheck(label: String) {
        snapWorkItems[label]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.snapCheck(label: label)
            }
        }
        snapWorkItems[label] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: work)
    }

    private func snapCheck(label: String) {
        guard let entry = windows[label] else { return }
        let meta = meta(for: label)
        if Self.nowMillis() < meta.programmaticMoveUntil { return }
        if meta.pinned { return }
        guard let rect = screenRect(for: entry.panel) else { return }
        var bestSlot: String?
        var bestDistance = Double.greatestFiniteMagnitude
        for slot in ReviewSlots.order {
            let target = Self.slotCompactFrame(slot, rect)
            let distance = abs(entry.panel.frame.minX - target.minX) + abs(entry.panel.frame.minY - target.minY)
            if distance < bestDistance {
                bestDistance = distance
                bestSlot = slot
            }
        }
        if let bestSlot, bestDistance < ReviewSlots.snapDistance {
            _ = try? setPin(label: label, slot: bestSlot)
        }
    }

    // MARK: - NSWindowDelegate（回调均在主线程，assumeIsolated 同步进入）

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        MainActor.assumeIsolated {
            guard let label = label(for: sender) else { return true }
            if label == "main" {
                // 主窗口关闭即隐藏到后台：进程与桥接保留，下次唤起再现。
                sender.orderOut(nil)
                return false
            }
            cancelForLabel(label)
            refreshDockBadge()
            return true
        }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        MainActor.assumeIsolated {
            guard let label = label(for: window) else { return }
            handleWindowClosed(label)
        }
    }

    nonisolated func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        MainActor.assumeIsolated {
            handleDidBecomeKey(window)
        }
    }

    nonisolated func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        MainActor.assumeIsolated {
            guard let label = label(for: window) else { return }
            if !meta(for: label).pinned {
                degrade(label)
            }
        }
    }

    nonisolated func windowDidMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        MainActor.assumeIsolated {
            guard let label = label(for: window) else { return }
            scheduleSnapCheck(label: label)
        }
    }

    nonisolated func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        MainActor.assumeIsolated {
            guard let label = label(for: window) else { return }
            scheduleSnapCheck(label: label)
        }
    }

    private func handleDidBecomeKey(_ window: NSWindow) {
        guard let label = label(for: window), let entry = windows[label] else { return }
        if suppressActivationOnNextKey.remove(label) != nil {
            // 程序化 makeKey（建窗时）：只解除绘制节流，不激活应用、不切策略。
            return
        }
        // 用户点击进入编辑：恢复 Regular 并激活；降级窗口恢复临时置前。
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        var meta = meta(for: label)
        if !meta.pinned && meta.degraded {
            applyLevel(front: true, entry: entry)
            meta.degraded = false
            metas[label] = meta
        }
        refreshDockBadge()
    }

    private func handleWindowClosed(_ label: String) {
        snapWorkItems[label]?.cancel()
        snapWorkItems.removeValue(forKey: label)
        windows.removeValue(forKey: label)
        documents.removeValue(forKey: label)
        if label != "main" {
            metas.removeValue(forKey: label)
        }
        saveWindowState()
        refreshDockBadge()
    }

    // MARK: - 工具

    static func pinData(_ meta: WindowMetaState) -> WindowPinStateData {
        WindowPinStateData(
            requestId: meta.requestId,
            pinned: meta.pinned,
            slot: meta.slot,
            expanded: meta.expanded,
            degraded: meta.degraded,
            createdAt: meta.createdAt,
            overLimit: meta.overLimit
        )
    }

    private static func windowTitle(for document: MarkReviewDocument) -> String {
        if let title = document.title, !title.isEmpty {
            return title
        }
        return "Mark Review"
    }

    private static func nextRequestId() -> String {
        let nanos = UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
        return "rev-\(Darwin.getpid())-\(nanos)"
    }

    private static func nowSecs() -> Int {
        Int(Date().timeIntervalSince1970)
    }

    static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}
