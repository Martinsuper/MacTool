//
// HostApprovalPanelController.swift
// MacTool 插件平台 · PluginUI 模块 · Approval
//
// 非激活审批浮窗（第 4 节 ui.approval.request）：
// - 纯状态层 `ApprovalQueueState`：FIFO 待批队列、点击外部的已点走
//   抑制集（同 ID 再次入队自动重弹）、倒计时到点以拒绝决议过期；
// - 呈现层 `HostApprovalPanelController`：右下非激活浮动卡片展示队首
//   可见项（标题/原因/字段/批准·拒绝按钮/剩余秒数），全局点击外部时
//   抑制队首不决议，倒计时由控制器 1s 节拍推进过期。
//

import AppKit
import Foundation
import PluginSDK
import SwiftUI

// MARK: - 纯状态层

/// 待批项：审批 ID + 规格 + 入队时刻（纯值）。
public struct ApprovalQueueItem: Sendable, Equatable, Identifiable {
    /// 审批稳定标识（队列去重与抑制记账键）。
    public let id: String
    /// 审批规格（标题/原因/字段/超时/按钮文案）。
    public let spec: ApprovalRequestSpec
    /// 入队时刻（倒计时与过期判定基准）。
    public let enqueuedAt: Date

    public init(id: String, spec: ApprovalRequestSpec, enqueuedAt: Date) {
        self.id = id
        self.spec = spec
        self.enqueuedAt = enqueuedAt
    }

    /// 到期时刻（入队 + 超时秒数）。
    public var expiresAt: Date {
        enqueuedAt.addingTimeInterval(TimeInterval(spec.timeoutSeconds))
    }

    /// 是否已在 now 到期（含等于到期时刻）。
    public func isExpired(at now: Date) -> Bool {
        now >= expiresAt
    }

    /// now 时刻的剩余秒数（不为负）。
    public func remainingSeconds(at now: Date) -> Int {
        max(0, Int(expiresAt.timeIntervalSince(now).rounded(.up)))
    }
}

/// 审批队列纯状态：队列 + 抑制集 + 决议簿（全部纯函数式变更）。
public struct ApprovalQueueState: Sendable, Equatable {
    /// 超时过期决议的原因令牌（写入 ApprovalDecision.reason）。
    public static let timeoutReason = "approval-timeout"

    /// 待批队列（FIFO，含被抑制项）。
    public private(set) var queue: [ApprovalQueueItem] = []
    /// 已点走抑制集：外部点击后同 ID 不再自动展示，直至同 ID 重新入队。
    public private(set) var suppressedIDs: Set<String> = []
    /// 决议簿（id → 最近决议；重入队后覆盖）。
    public private(set) var decisions: [String: ApprovalDecision] = [:]

    public init() {}

    /// 当前应展示项：队列中首个未被抑制项（全抑制时为 nil）。
    public var currentVisible: ApprovalQueueItem? {
        queue.first { !suppressedIDs.contains($0.id) }
    }

    /// 指定 ID 的最近决议（未决议为 nil）。
    public func decision(for id: String) -> ApprovalDecision? {
        decisions[id]
    }

    /// ID 是否正被抑制。
    public func isSuppressed(_ id: String) -> Bool {
        suppressedIDs.contains(id)
    }

    /// 入队：同 ID 已在队列且未被抑制时去重返回 false；被抑制的同 ID
    /// 再次请求则清抑制自动重弹（队列不重复、入队时刻不变）返回 true；
    /// 全新 ID 正常入队并清除决议簿旧决议。
    @discardableResult
    public mutating func enqueue(
        id: String,
        spec: ApprovalRequestSpec,
        at enqueuedAt: Date
    ) -> Bool {
        if queue.contains(where: { $0.id == id }) {
            guard suppressedIDs.contains(id) else { return false }
            suppressedIDs.remove(id)
            return true
        }
        decisions.removeValue(forKey: id)
        queue.append(ApprovalQueueItem(id: id, spec: spec, enqueuedAt: enqueuedAt))
        return true
    }

    /// 外部点击点走当前可见项：仅加入抑制集（不决议、不出队）。
    /// 无可见项或 id 与可见项不符时无操作。
    @discardableResult
    public mutating func dismissVisibleByOutsideClick(id: String? = nil) -> Bool {
        guard let current = currentVisible,
            id == nil || id == current.id else {
            return false
        }
        return suppressedIDs.insert(current.id).inserted
    }

    /// 决议并移除当前可见项；返回被决议项（无可见项为 nil）。
    @discardableResult
    public mutating func resolveVisible(
        approved: Bool,
        reason: String? = nil
    ) -> ApprovalQueueItem? {
        guard let current = currentVisible else { return nil }
        return resolve(id: current.id, approved: approved, reason: reason)
    }

    /// 按 ID 决议（抑制项亦可决议）：出队并写入决议簿，返回被决议项。
    @discardableResult
    public mutating func resolve(
        id: String,
        approved: Bool,
        reason: String? = nil
    ) -> ApprovalQueueItem? {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = queue.remove(at: index)
        suppressedIDs.remove(id)
        decisions[id] = ApprovalDecision(approved: approved, reason: reason)
        return removed
    }

    /// 推进时钟：到期项全部以拒绝（timeoutReason）决议并出队，
    /// 返回过期项 ID（按队列序）。
    @discardableResult
    public mutating func tick(now: Date) -> [String] {
        var expired: [String] = []
        for item in queue where item.isExpired(at: now) {
            expired.append(item.id)
        }
        for id in expired {
            _ = resolve(id: id, approved: false, reason: Self.timeoutReason)
        }
        return expired
    }

    /// 清空全部状态（队列/抑制/决议簿）。
    public mutating func reset() {
        queue.removeAll()
        suppressedIDs.removeAll()
        decisions.removeAll()
    }
}

// MARK: - 卡片视图

/// 审批卡片：标题、原因、结构化字段、剩余秒数与批准/拒绝按钮。
public struct HostApprovalCardView: View {
    private let item: ApprovalQueueItem
    private let remainingSeconds: Int
    private let onApprove: () -> Void
    private let onReject: () -> Void

    public init(
        item: ApprovalQueueItem,
        remainingSeconds: Int,
        onApprove: @escaping () -> Void,
        onReject: @escaping () -> Void
    ) {
        self.item = item
        self.remainingSeconds = remainingSeconds
        self.onApprove = onApprove
        self.onReject = onReject
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(Color.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.spec.title)
                        .font(.headline)
                        .lineLimit(1)
                    Text(item.spec.reason)
                        .font(.callout)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(3)
                }
                Spacer()
                Text("\(remainingSeconds)s")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(remainingSeconds <= 10 ? Color.red : Color.secondary)
            }
            if !item.spec.fields.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(item.spec.fields) { field in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(field.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                            Text(field.value)
                                .font(.callout)
                                .lineLimit(2)
                            Spacer()
                        }
                    }
                }
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor))
                .cornerRadius(6)
            }
            HStack {
                Spacer()
                Button(item.spec.rejectLabel) {
                    onReject()
                }
                Button(item.spec.approveLabel) {
                    onApprove()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(width: 360)
        .background(Color(nsColor: .windowBackgroundColor))
        .cornerRadius(10)
        .shadow(color: Color.black.opacity(0.3), radius: 16, x: 0, y: 6)
    }
}

// MARK: - 面板子类

/// 可成为 key（按钮可点）、不可成为主窗的非激活面板。
private final class ApprovalPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - 控制器

/// 审批浮窗控制器：队列状态 + 卡片面板 + 点击外部抑制 + 倒计时节拍。
@MainActor
public final class HostApprovalPanelController: ObservableObject {
    /// 队列状态（视图订阅展示队首可见项）。
    @Published public private(set) var state: ApprovalQueueState = ApprovalQueueState()

    /// 剩余秒数展示值（1s 节拍刷新）。
    @Published public private(set) var remainingSeconds: Int = 0

    /// 决议回调（批准/拒绝/超时均经此发出，宿主续接原请求）。
    public var onDecision: (@MainActor (_ id: String, _ decision: ApprovalDecision) -> Void)?

    /// 是否真实建窗呈现（false 时仅状态机，供单测无窗口直测）。
    public let presentsPanel: Bool

    private var panel: NSPanel?
    private var hostingView: NSHostingView<HostApprovalCardView>?
    private var countdownTask: Task<Void, Never>?
    private var mouseMonitors: [Any] = []

    public init(presentsPanel: Bool = true) {
        self.presentsPanel = presentsPanel
    }

    /// 是否正展示卡片。
    public var isVisible: Bool { panel?.isVisible ?? false }

    /// 当前应展示项（转发状态机）。
    public var currentVisible: ApprovalQueueItem? { state.currentVisible }

    /// 提交一条审批：入队并刷新展示（同 ID 在队时去重无操作；
    /// 同 ID 被抑制时自动重弹）。
    @discardableResult
    public func submit(
        id: String,
        spec: ApprovalRequestSpec,
        at enqueuedAt: Date = Date()
    ) -> Bool {
        guard state.enqueue(id: id, spec: spec, at: enqueuedAt) else {
            return false
        }
        refreshPresentation()
        return true
    }

    /// 批准当前项。
    @discardableResult
    public func approveCurrent() -> ApprovalQueueItem? {
        resolveCurrent(approved: true, reason: nil)
    }

    /// 拒绝当前项（可附原因）。
    @discardableResult
    public func rejectCurrent(reason: String? = nil) -> ApprovalQueueItem? {
        resolveCurrent(approved: false, reason: reason)
    }

    /// 外部点击点走当前项（抑制不决议）；无可见项时无操作。
    @discardableResult
    public func dismissCurrentForOutsideClick() -> Bool {
        guard state.dismissVisibleByOutsideClick() else { return false }
        refreshPresentation()
        return true
    }

    /// 推进时钟（测试以注入时刻调用；内部节拍亦走此路径）。
    @discardableResult
    public func tick(now: Date) -> [String] {
        let expired = state.tick(now: now)
        for id in expired {
            if let decision = state.decision(for: id) {
                onDecision?(id, decision)
            }
        }
        refreshPresentation()
        return expired
    }

    /// 收起卡片（不改变队列状态，如界面收起动画期）。
    public func hidePanel() {
        stopCountdownAndMonitors()
        panel?.orderOut(nil)
    }

    /// 清空队列与展示。
    public func reset() {
        state.reset()
        refreshPresentation()
    }

    private func resolveCurrent(approved: Bool, reason: String?) -> ApprovalQueueItem? {
        guard let current = state.currentVisible else { return nil }
        let removed = state.resolve(id: current.id, approved: approved, reason: reason)
        if let decision = state.decision(for: current.id) {
            onDecision?(current.id, decision)
        }
        refreshPresentation()
        return removed
    }

    /// 按可见项刷新面板与节拍/监视器（状态变化的唯一汇聚点）。
    private func refreshPresentation() {
        guard let current = state.currentVisible else {
            hidePanel()
            remainingSeconds = 0
            return
        }
        remainingSeconds = current.remainingSeconds(at: Date())
        guard presentsPanel else { return }
        presentPanel(for: current)
        startCountdownIfNeeded()
        installMouseMonitorsIfNeeded()
    }

    private func presentPanel(for item: ApprovalQueueItem) {
        let panel = ensurePanel()
        let card = HostApprovalCardView(
            item: item,
            remainingSeconds: remainingSeconds,
            onApprove: { [weak self] in
                _ = self?.approveCurrent()
            },
            onReject: { [weak self] in
                _ = self?.rejectCurrent()
            }
        )
        if let hostingView {
            hostingView.rootView = card
        } else {
            let hosting = NSHostingView(rootView: card)
            hosting.frame = NSRect(x: 0, y: 0, width: 368, height: 220)
            panel.contentView = hosting
            hostingView = hosting
        }
        let targetHeight = hostingView?.frame.height ?? 220
        positionPanel(panel, height: targetHeight)
        panel.orderFrontRegardless()
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let newPanel = ApprovalPanel(
            contentRect: NSRect(x: 0, y: 0, width: 368, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.level = .floating
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel = newPanel
        return newPanel
    }

    /// 定位：主屏右下，距可视右/下边各 16pt。
    private func positionPanel(_ panel: NSPanel, height: CGFloat) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let width = panel.frame.width
        panel.setFrame(
            NSRect(
                x: visible.maxX - width - 16,
                y: visible.minY + 16,
                width: width,
                height: height
            ),
            display: true
        )
    }

    private func startCountdownIfNeeded() {
        guard presentsPanel, countdownTask == nil else { return }
        countdownTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                _ = self.tick(now: Date())
                // tick 刷新 presentation；无可见项时由 refreshPresentation 停表。
                if self.state.currentVisible != nil,
                    let current = self.state.currentVisible {
                    self.remainingSeconds = current.remainingSeconds(at: Date())
                    self.presentPanel(for: current)
                }
            }
        }
    }

    private func stopCountdownAndMonitors() {
        countdownTask?.cancel()
        countdownTask = nil
        for monitor in mouseMonitors {
            NSEvent.removeMonitor(monitor)
        }
        mouseMonitors.removeAll()
    }

    /// 点击外部抑制：全局 + 本地鼠标按下时，若点不在面板内则点走当前项。
    private func installMouseMonitorsIfNeeded() {
        guard mouseMonitors.isEmpty else { return }
        let panelRef = panel
        let handler: (NSEvent) -> Void = { [weak self] _ in
            guard let self, let panelRef else { return }
            let location = NSEvent.mouseLocation
            if panelRef.frame.contains(location) { return }
            MainActor.assumeIsolated {
                _ = self.dismissCurrentForOutsideClick()
            }
        }
        if let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: handler) {
            mouseMonitors.append(globalMonitor)
        }
        if let localMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown, handler: { event in
            handler(event)
            return event
        }) {
            mouseMonitors.append(localMonitor)
        }
    }
}
