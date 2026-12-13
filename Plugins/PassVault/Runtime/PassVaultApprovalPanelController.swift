import AppKit
import SwiftUI

/// 已点走审批抑制集（主窗与独立审批面板共享同一份）：用户失焦收起/关窗/
/// 快捷键收起时仍待批的请求记入本集，轮询不再为这些 ID 自动唤出，
/// 直到请求消失被剪除（ID 由守护进程时间戳+计数生成、不复用）、
/// 出现新 ID 或手动唤窗清空。120 秒未答复的请求由守护进程注册表自清理。
@MainActor
final class PassVaultApprovalDismissalTracker {
    private var dismissedIDs: Set<String> = []

    func isSuppressed(_ id: String) -> Bool {
        dismissedIDs.contains(id)
    }

    /// 轮询每轮剪除已应答/已过期的 ID（请求消失即从抑制集移除，防止残留）。
    func prune(pendingIDs: [String]) {
        dismissedIDs.formIntersection(pendingIDs)
    }

    /// 记录此刻全部待批审批为「已点走」；走静态 C API 取新鲜列表
    /// （主窗 ViewModel 缓存可能滞后一轮轮询），便宜的本地锁查询。
    func noteCurrentPendingDismissed() {
        dismissedIDs.formUnion(PassVaultBridge.listApprovals().map(\.id))
    }

    func clear() {
        dismissedIDs.removeAll()
    }
}

/// 独立审批面板控制器：主窗不可见时 agent 披露审批的唤出面（小尺寸、
/// nonactivating、不激活应用），与 VoiceInput 面板同款——floating 于当前
/// Space 显示，makeKeyAndOrderFront 成为 key 窗；「点走」收起不能只靠
/// resignKey——nonactivating 面板所属应用不激活时点击其他应用不会让面板
/// resignKey（实测），故另用全局鼠标监听 + 前台应用切换监听判定点走，
/// 把仍待批请求记入共享 tracker，
/// 使实例轮询不再为同一请求重弹抢焦点。主窗可见时改走主窗横幅（合并面），
/// 本面板被实例在唤出主窗时主动收起。
/// 内容按注册表结构化下发字段（条目/字段/投递目标/调用方/清除时限/剩余秒数）
/// 渲染确认卡，缺字段时回退 reason 原文；应答走静态 C API，与阻塞中的
/// resolve 并发安全。
@MainActor
final class PassVaultApprovalPanelController: NSObject, ObservableObject, NSWindowDelegate {
    private let dismissalTracker: PassVaultApprovalDismissalTracker
    private var panel: NSPanel?
    /// 点走检测（面板为 nonactivating 且本应用不激活，resignKey 在点击其他
    /// 应用时不会触发）：全局鼠标按下监听（只收其他应用的事件）+
    /// 前台应用切换监听（⌘Tab 无点击路径），任一命中即收起并记账。
    private var clickAwayMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var frontmostApplicationAtShow: NSRunningApplication?

    @Published private(set) var approvals: [PopupApprovalInfo] = []

    init(dismissalTracker: PassVaultApprovalDismissalTracker) {
        self.dismissalTracker = dismissalTracker
        super.init()
    }

    /// 唤出面板：先刷新列表（空则不弹），就位后成为 key 窗（nonactivating
    /// 面板不激活应用）。轮询每秒重复调用时若面板已在显示，仅刷新列表——
    /// 不重新定位（用户拖动过的位置保留）、不重复前置。
    func show() {
        refreshApprovals()
        guard !approvals.isEmpty else { return }
        let panel = panel ?? makePanel()
        self.panel = panel
        guard !panel.isVisible else { return }
        positionPanel(panel)
        panel.makeKeyAndOrderFront(nil)
        startClickAwayMonitoring()
    }

    /// 同步注册表列表到面板（实例轮询每秒调用）；列表空时收起面板
    /// （本面板应答完、主窗横幅应答或请求过期三种路径都会走到这里）。
    func refreshApprovals() {
        approvals = PassVaultBridge.listApprovals()
        if approvals.isEmpty {
            stopClickAwayMonitoring()
            panel?.orderOut(nil)
        } else if let panel, panel.isVisible {
            resizePanelKeepingTop(panel)
        }
    }

    /// 应答一条审批（批准后守护进程继续投放对应口令）；同步刷新列表，空则收起。
    func complete(_ approval: PopupApprovalInfo, approved: Bool) {
        _ = PassVaultBridge.completeApproval(id: approval.id, approved: approved)
        refreshApprovals()
    }

    /// 无记账收起：主窗被唤出时调用（用户改走主窗横幅处理同一批请求，
    /// 不记「已点走」；手动唤窗清 tracker 后横幅照常显示）。
    func hide() {
        stopClickAwayMonitoring()
        panel?.orderOut(nil)
    }

    /// 关停并释放面板（插件停用路径）：先摘代理与监听，避免收窗走点走记账。
    func close() {
        stopClickAwayMonitoring()
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
        approvals = []
    }

    var isVisible: Bool { panel?.isVisible == true }

    // MARK: - NSWindowDelegate：失焦收起 / 关窗记账

    /// 失焦收起（与主窗同一口径）：记账后隐藏；面板本身保留，
    /// 新请求到达时经 show 复用（审批 ID 抑制在 tracker 层，不在此）。
    func windowDidResignKey(_ notification: Notification) {
        guard let panel, notification.object as? NSWindow === panel, panel.isVisible else { return }
        dismissByClickAway()
    }

    /// 点红色关闭同样视为点走：记账后轮询不再为同一请求重弹面板。
    func windowWillClose(_ notification: Notification) {
        dismissalTracker.noteCurrentPendingDismissed()
        stopClickAwayMonitoring()
    }

    /// 「点走」统一收起：记账（轮询不再为同一请求重弹）+ 停监听 + 隐藏。
    private func dismissByClickAway() {
        guard panel?.isVisible == true else { return }
        dismissalTracker.noteCurrentPendingDismissed()
        stopClickAwayMonitoring()
        panel?.orderOut(nil)
    }

    /// 启动点走监听（面板每次由不可见转可见时调用，重复调用先停旧监听）：
    /// 全局鼠标按下只投递其他应用的事件（点击面板本身不触发，不误收）；
    /// 前台应用切换覆盖 ⌘Tab 等无点击路径——面板展示期间激活的应用与
    /// 展示时基线不同即视为点走（点击面板不激活本应用，也不会触发该通知）。
    private func startClickAwayMonitoring() {
        stopClickAwayMonitoring()
        frontmostApplicationAtShow = NSWorkspace.shared.frontmostApplication
        clickAwayMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.dismissByClickAway()
            }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            // 先在回调内提取 pid（Sendable 值）再切主队列：NSNotification 本身不可跨域发送。
            let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            DispatchQueue.main.async { [weak self] in
                guard let self, let activatedPID,
                      activatedPID != self.frontmostApplicationAtShow?.processIdentifier
                else { return }
                self.dismissByClickAway()
            }
        }
    }

    private func stopClickAwayMonitoring() {
        if let clickAwayMonitor {
            NSEvent.removeMonitor(clickAwayMonitor)
            self.clickAwayMonitor = nil
        }
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        frontmostApplicationAtShow = nil
    }

    // MARK: - 面板创建与布局

    private func makePanel() -> NSPanel {
        let hosting = NSHostingController(rootView: PassVaultApprovalPanelView(controller: self))
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 170),
            styleMask: [.nonactivatingPanel, .titled, .closable],
            backing: .buffered, defer: false)
        panel.title = "密码库审批"
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        panel.contentViewController = hosting
        return panel
    }

    /// 定位到鼠标所在屏幕可见区的顶部中央（多屏下跟随用户当前注意力面，
    /// 与剪贴板面板的屏幕选择口径一致）。
    private func positionPanel(_ panel: NSPanel) {
        resizePanelKeepingTop(panel, atTopOfScreen: true)
    }

    /// 按 SwiftUI 内容拟合高度调整面板并保持顶边不动（多条审批增删时不跳位）。
    /// 首次布局 fittingSize 可能为零，回退创建时的 460×170。
    private func resizePanelKeepingTop(_ panel: NSPanel, atTopOfScreen: Bool = false) {
        guard let hosting = panel.contentViewController as? NSHostingController<PassVaultApprovalPanelView> else { return }
        var size = hosting.view.fittingSize
        if size.width <= 0 || size.height <= 0 {
            size = panel.frame.size
        }
        size.width = max(size.width, 460)
        if atTopOfScreen {
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main else { return }
            let visible = screen.visibleFrame
            panel.setFrame(
                NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 10,
                       width: size.width, height: size.height),
                display: true)
        } else {
            let top = panel.frame.maxY
            panel.setFrame(
                NSRect(x: panel.frame.origin.x, y: top - size.height,
                       width: size.width, height: size.height),
                display: true)
        }
    }
}

/// 独立审批面板内容（「谨慎确认风」）：面板级头（盾图标 + 标题 + 剩余倒计时
/// 徽标）+ 逐条结构化明细（请求方/凭据/投递到，字段由注册表结构化下发，
/// 缺失时回退 reason 原文）+ 琥珀风险提示框 + 拒绝/批准投放双按钮；
/// 底部审计提示。多条审批纵向堆叠（超高时内部滚动封顶）。
struct PassVaultApprovalPanelView: View {
    @ObservedObject var controller: PassVaultApprovalPanelController

    /// 琥珀色（盾图标/倒计时徽标/提示框强调色）。
    private var amber: Color { Color(red: 0.72, green: 0.48, blue: 0.08) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            countdownBar
            if controller.approvals.count > 1 {
                ScrollView(.vertical, showsIndicators: false) {
                    approvalList
                }
                .frame(maxHeight: 360)
            } else {
                approvalList
            }
            Text("本次操作将记入审计日志 · 超时未确认将自动拒绝")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 10)
        }
        .padding(.horizontal, 20)
        // 顶部留出标题栏红绿灯高度（面板 titlebar 透明，按钮浮在内容之上）。
        .padding(.top, 30)
        .padding(.bottom, 14)
        .frame(width: 420, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 11) {
            ZStack {
                Circle().fill(Color.orange.opacity(0.16)).frame(width: 40, height: 40)
                Image(systemName: "exclamationmark.shield")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(amber)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("确认披露口令？").font(.headline)
                Text("Agent 正在请求读取以下凭据").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let remaining = controller.approvals.compactMap(\.remainingSecs).min() {
                HStack(spacing: 5) {
                    Image(systemName: "clock").font(.system(size: 11, weight: .semibold))
                    Text(Self.formatRemaining(remaining)).font(.caption.weight(.semibold)).monospacedDigit()
                }
                .foregroundStyle(amber)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.orange.opacity(0.15)))
            }
        }
        .padding(.bottom, 8)
    }

    /// 全宽倒计时进度条（A 式）：以最早到期审批的剩余比例为准，数字徽标看
    /// 精确秒数、进度条看剩余比例；低于 15% 转红提示即将超时。轮询每秒
    /// 刷新剩余秒数，线性动画平滑收缩。
    private var countdownBar: some View {
        let fraction = countdownFraction
        let urgent = fraction < 0.15
        return ZStack(alignment: .leading) {
            Capsule().fill(Color.secondary.opacity(0.18)).frame(height: 4)
            Capsule()
                .fill(LinearGradient(
                    colors: urgent ? [Color.red, Color.orange] : [amber, Color.orange],
                    startPoint: .leading, endPoint: .trailing))
                .frame(height: 4)
                .scaleEffect(x: fraction, y: 1, anchor: .leading)
        }
        .clipShape(Capsule())
        .animation(.linear(duration: 1.0), value: fraction)
        .padding(.bottom, 14)
    }

    private var countdownFraction: Double {
        guard let earliest = controller.approvals.min(by: {
            ($0.remainingSecs ?? .max) < ($1.remainingSecs ?? .max)
        }), let remaining = earliest.remainingSecs else { return 1 }
        let total = Double(earliest.timeoutSecs ?? 120)
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(remaining) / total))
    }

    private var approvalList: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(controller.approvals.enumerated()), id: \.element.id) { index, approval in
                if index > 0 {
                    Divider()
                }
                approvalBlock(approval)
            }
        }
    }

    @ViewBuilder
    private func approvalBlock(_ approval: PopupApprovalInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let rows = structuredRows(approval) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 {
                            Divider().opacity(0.6)
                        }
                        HStack(spacing: 8) {
                            Image(systemName: row.icon)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .frame(width: 18)
                            Text(row.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 52, alignment: .leading)
                            Text(row.value)
                                .font(.callout.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 6)
                    }
                }
            } else {
                Text(approval.reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 13))
                    .foregroundStyle(amber)
                    .padding(.top, 1)
                Text(noticeText(approval))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.orange.opacity(0.30), lineWidth: 0.5))
            .padding(.top, 10)
            HStack(spacing: 10) {
                Button("拒绝") {
                    controller.complete(approval, approved: false)
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)
                Button {
                    controller.complete(approval, approved: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill").font(.system(size: 11))
                        Text("批准投放")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.top, 12)
        }
    }

    private struct RowData {
        let icon: String
        let label: String
        let value: String
    }

    /// 注册表结构化字段齐全时组装三行明细（请求方/凭据/投递到）；缺失回退 reason。
    private func structuredRows(_ approval: PopupApprovalInfo) -> [RowData]? {
        guard let field = approval.fieldName, let title = approval.itemTitle,
              let destination = approval.destination, let caller = approval.caller
        else { return nil }
        return [
            RowData(icon: "terminal", label: "请求方", value: callerText(caller)),
            RowData(icon: "doc.text", label: "凭据", value: "\(title) · \(field)"),
            RowData(icon: "doc.on.clipboard", label: "投递到",
                    value: destinationText(destination, ttl: approval.clearAfterSecs)),
        ]
    }

    private func callerText(_ caller: String) -> String {
        if caller == "cli" { return "cli（终端命令）" }
        if caller.hasPrefix("mcp/") { return "Agent（\(caller.dropFirst(4))）" }
        if caller.contains("ui") { return "密码库界面" }
        return caller
    }

    private func destinationText(_ destination: String, ttl: Int64?) -> String {
        let suffix = ttl.map { "，\($0) 秒后自动\(destination == "file" ? "删除" : "清除")" } ?? ""
        switch destination {
        case "clipboard": return "剪贴板" + suffix
        case "file": return "临时文件（仅本机可读）" + suffix
        case "screen": return "屏幕显示"
        default: return destination + suffix
        }
    }

    private func noticeText(_ approval: PopupApprovalInfo) -> String {
        let confirm = "请确认这是你刚才发起的操作；如非本人发起，请点拒绝。"
        switch approval.destination {
        case "clipboard":
            let ttl = approval.clearAfterSecs.map { "并于 \($0) 秒后自动清除" } ?? "并在时限后自动清除"
            return "批准后，口令将立即进入剪贴板\(ttl)。\(confirm)"
        case "file":
            let ttl = approval.clearAfterSecs.map { "并于 \($0) 秒后自动删除" } ?? "并在时限后自动删除"
            return "批准后，口令将写入仅你可读的临时文件\(ttl)。\(confirm)"
        default:
            return "批准后，口令将按请求方指定的方式投放。\(confirm)"
        }
    }

    private static func formatRemaining(_ secs: Int64) -> String {
        String(format: "%02d:%02d", secs / 60, secs % 60)
    }
}
