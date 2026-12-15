//
// CommandPalettePanelController.swift
// MacTool 插件平台 · PluginUI 模块 · CommandPalette
//
// 命令面板浮动面板控制器：
// - 非激活 NSPanel（可成为 key 但不激活应用），居中上方展示
//   （屏幕顶部下移 96pt）；
// - 窗口层截获导航键（↑/↓/回车/Esc/Cmd+K）直达模型，避免与搜索框
//   编辑键双重处理；其余按键回落给第一响应者（搜索框输入）；
// - 失焦（resign key）自动收起；Esc 先退栈/关动作面板再收窗
//   （裁决由 CommandPaletteModel.handleEscape 给出）。
//

import AppKit
import Foundation
import PluginSDK
import SwiftUI

// MARK: - 导航键

/// 面板层截获的导航按键（由窗口子类从 keyDown 翻译）。
public enum CommandPaletteKey: Sendable, Equatable {
    /// ↑ 上移。
    case up
    /// ↓ 下移。
    case down
    /// 回车确认。
    case confirm
    /// Esc（逐层退回语义由模型裁决）。
    case escape
    /// Cmd+K 动作面板开关。
    case commandK
}

/// 导航键翻译：keyCode/修饰键/字符 → 逻辑键（纯函数，供面板子类与测试）。
public enum CommandPaletteKeyTranslator {
    /// keyCode 常量（硬件虚拟键码，非字符码）。
    public enum KeyCode {
        /// ↑。
        public static let upArrow: UInt16 = 126
        /// ↓。
        public static let downArrow: UInt16 = 125
        /// 回车（主键盘）。
        public static let returnKey: UInt16 = 36
        /// 回车（小键盘）。
        public static let keypadEnter: UInt16 = 76
        /// Esc。
        public static let escape: UInt16 = 53
    }

    /// 翻译一次 keyDown（非导航键返回 nil，事件应回落控件处理）。
    public static func translate(
        keyCode: UInt16,
        commandPressed: Bool,
        characters: String?
    ) -> CommandPaletteKey? {
        if commandPressed, let characters,
            characters.lowercased() == "k" {
            return .commandK
        }
        switch keyCode {
        case KeyCode.upArrow:
            return .up
        case KeyCode.downArrow:
            return .down
        case KeyCode.returnKey, KeyCode.keypadEnter:
            return .confirm
        case KeyCode.escape:
            return .escape
        default:
            return nil
        }
    }
}

// MARK: - 面板子类

/// 命令面板窗口：可成为 key（搜索框可输入），不可成为主窗口，
/// 导航键在窗口层截获后转交注入处理器。
final class CommandPalettePanel: NSPanel {
    /// 导航键处理器（controller 注入；返回是否已消费）。
    var navigationKeyHandler: (@MainActor (CommandPaletteKey) -> Bool)?

    /// 失焦回调（controller 注入收起动作）。
    var onResignKey: (@MainActor () -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        if let onResignKey {
            MainActor.assumeIsolated { onResignKey() }
        }
    }

    override func keyDown(with event: NSEvent) {
        let translated = CommandPaletteKeyTranslator.translate(
            keyCode: event.keyCode,
            commandPressed: event.modifierFlags.contains(.command),
            characters: event.charactersIgnoringModifiers
        )
        if let translated, let handler = navigationKeyHandler {
            let consumed = MainActor.assumeIsolated { handler(translated) }
            if consumed { return }
        }
        super.keyDown(with: event)
    }
}

// MARK: - 控制器

/// 命令面板控制器：面板生命周期 + 展示定位 + 失焦收起。
@MainActor
public final class CommandPalettePanelController {
    /// 面板内容模型（外部注入或内部新建）。
    public let model: CommandPaletteModel

    private var panel: CommandPalettePanel?

    /// 面宽高（pt，与 CommandPaletteView 固定尺寸一致）。
    public static let panelSize = NSSize(width: 680, height: 440)

    /// 顶部安全边距（pt，屏幕顶边到面板上沿）。
    public static let topMargin: CGFloat = 96

    public init(model: CommandPaletteModel) {
        self.model = model
    }

    /// 是否正在展示。
    public var isVisible: Bool { panel?.isVisible ?? false }

    /// 展示面板（已可见时仅前置）。
    public func show() {
        let panel = ensurePanel()
        positionPanel(panel)
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    /// 收起面板。
    public func hide() {
        panel?.orderOut(nil)
    }

    /// 切换展示。
    public func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    /// 处理一个导航键（面板层与视图层共用同一裁决路径）。
    /// 返回是否已消费：Esc 收窗、回车确认（含异步执行触发）均算消费。
    @discardableResult
    public func handleKey(_ key: CommandPaletteKey) -> Bool {
        if model.isShowingPushedView, key != .escape { return false }
        switch key {
        case .up:
            model.moveSelectionUp()
        case .down:
            model.moveSelectionDown()
        case .confirm:
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.model.confirmSelection()
            }
        case .escape:
            switch model.handleEscape() {
            case .dismissedActionPanel, .poppedView:
                break
            case .shouldClose:
                hide()
            }
        case .commandK:
            model.toggleActionPanel()
        }
        return true
    }

    // MARK: 面板装配

    private func ensurePanel() -> CommandPalettePanel {
        if let panel { return panel }
        let newPanel = CommandPalettePanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .floating
        newPanel.isFloatingPanel = true
        newPanel.hasShadow = true
        newPanel.backgroundColor = .clear
        newPanel.isMovableByWindowBackground = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.navigationKeyHandler = { [weak self] key in
            guard let self else { return false }
            return self.handleKey(key)
        }
        newPanel.onResignKey = { [weak self] in
            self?.hide()
        }
        let rootView = CommandPaletteView(model: model) { [weak self] in
            self?.hide()
        }
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: Self.panelSize)
        hostingView.wantsLayer = true
        hostingView.layer?.cornerRadius = 14
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true
        newPanel.contentView = hostingView
        panel = newPanel
        return newPanel
    }

    /// 定位：主屏水平居中、上沿距可见顶边 topMargin。
    private func positionPanel(_ panel: NSPanel) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let size = Self.panelSize
        let x = visible.midX - size.width / 2
        let y = visible.maxY - size.height - Self.topMargin
        panel.setFrame(
            NSRect(x: x, y: y, width: size.width, height: size.height),
            display: true
        )
    }
}
