//
// HUDPresenter.swift
// MacTool 插件平台 · PluginUI 模块 · InteractiveUI
//
// 轻提示（HUD）浮窗（第 4 节 ui.hud 契约）：
// - `HUDPresenter` 持有当前 `HUDMessageSpec` 与自动淡出计时（token
//   防串话：新提示顶替旧提示时旧计时不误杀新提示）；
// - 呈现为非激活、忽略鼠标的浮动面板，顶部或底部居中，不抢焦点；
// - `presentsPanel == false` 时仅维护状态机（供单测无窗口直测）。
//

import AppKit
import Foundation
import PluginSDK
import SwiftUI

// MARK: - 呈现位置

/// HUD 浮窗位置（屏幕区域内居中）。
public enum HUDPosition: String, Sendable, Hashable, CaseIterable {
    /// 屏幕顶部居中。
    case topCenter
    /// 屏幕底部居中。
    case bottomCenter
}

// MARK: - 视图

/// HUD 内容视图：图标 + 文案的胶囊条。
public struct HUDView: View {
    private let spec: HUDMessageSpec

    public init(spec: HUDMessageSpec) {
        self.spec = spec
    }

    public var body: some View {
        HStack(spacing: 8) {
            if let icon = spec.icon, !icon.isEmpty {
                Image(systemName: icon)
            }
            Text(spec.message)
                .lineLimit(2)
        }
        .font(.callout.weight(.medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.95))
        .cornerRadius(10)
        .shadow(color: Color.black.opacity(0.25), radius: 12, x: 0, y: 4)
    }
}

// MARK: - 浮窗

/// 不可成为 key、忽略一切鼠标事件的 HUD 面板。
private final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - 呈现器

/// HUD 呈现器：状态机（当前提示 + 淡出计时）与浮窗同体。
@MainActor
public final class HUDPresenter: ObservableObject {
    /// 当前提示（nil 时无浮窗）。
    @Published public private(set) var current: HUDMessageSpec?

    /// 浮窗位置（每次 show 时可覆盖）。
    public private(set) var position: HUDPosition

    /// 是否真实创建面板（false 时仅状态机，供测试）。
    public let presentsPanel: Bool

    private var panel: NSPanel?
    private var hostingView: NSHostingView<HUDView>?
    private var dismissTask: Task<Void, Never>?
    /// 单调递增的呈现序号，用于废弃过期淡出计时。
    private var generation = 0

    public init(position: HUDPosition = .bottomCenter, presentsPanel: Bool = true) {
        self.position = position
        self.presentsPanel = presentsPanel
    }

    /// 是否正展示。
    public var isVisible: Bool { current != nil }

    /// 展示一条提示（顶替当前提示并重置淡出计时）。
    public func show(_ spec: HUDMessageSpec, position: HUDPosition? = nil) {
        if let position { self.position = position }
        current = spec
        generation += 1
        let token = generation
        scheduleDismiss(token: token, durationMs: spec.durationMs)
        if presentsPanel {
            presentPanel(with: spec)
        }
    }

    /// 便捷重载：文案 + 可选图标与时长。
    public func show(message: String, icon: String? = nil, durationMs: Int = 1800) {
        show(HUDMessageSpec(message: message, icon: icon, durationMs: durationMs))
    }

    /// 立即收起（取消淡出计时）。
    public func hide() {
        generation += 1
        dismissTask?.cancel()
        dismissTask = nil
        current = nil
        panel?.orderOut(nil)
    }

    private func scheduleDismiss(token: Int, durationMs: Int) {
        dismissTask?.cancel()
        let clamped = max(durationMs, 1)
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(clamped) * 1_000_000)
            guard let self, !Task.isCancelled, self.generation == token else { return }
            self.current = nil
            self.panel?.orderOut(nil)
        }
    }

    private func presentPanel(with spec: HUDMessageSpec) {
        let panel = ensurePanel()
        let view = HUDView(spec: spec)
        let hosting: NSHostingView<HUDView>
        if let existing = hostingView {
            existing.rootView = view
            hosting = existing
        } else {
            let created = NSHostingView(rootView: view)
            created.frame = NSRect(x: 0, y: 0, width: 360, height: 44)
            panel.contentView = created
            hostingView = created
            hosting = created
        }
        positionPanel(panel, hostingSize: hosting.frame.size)
        panel.orderFrontRegardless()
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let newPanel = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.level = .statusBar
        newPanel.ignoresMouseEvents = true
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel = newPanel
        return newPanel
    }

    /// 按当前 position 把面板放到主屏顶部/底部居中（距边 24pt）。
    private func positionPanel(_ panel: NSPanel, hostingSize: NSSize) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let width = min(hostingSize.width, visible.width)
        let height = hostingSize.height
        let x = visible.midX - width / 2
        let y: CGFloat
        switch position {
        case .topCenter:
            y = visible.maxY - height - 24
        case .bottomCenter:
            y = visible.minY + 24
        }
        panel.setFrame(
            NSRect(x: x, y: y, width: width, height: height),
            display: true
        )
    }
}
