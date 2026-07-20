//  ToastContentView.swift
//  MacTool → MacTool
//  Toast 内容视图:AppKit 外壳承载 SwiftUI 内容(经 NSHostingView)。
//  面板生命周期/定位/计时/拖拽仍由 AppKit 侧负责;内部渲染改为 SwiftUI。

import Cocoa
import SwiftUI

/// Toast 内容视图 (模块内部使用)
///
/// 外壳保留为 NSView 子类(类型被 ToastEntry 存储、驱动 fittingSize 定位、承载拖拽),
/// 内部视觉由 SwiftUI(ToastContentSwiftUIView)经 NSHostingView 渲染。
class ToastContentView: NSView {

    // MARK: - SwiftUI hosting

    private let model: ToastContentModel
    private let hostingView: NSHostingView<ToastContentSwiftUIView>

    // MARK: - State (拖拽)

    private var dragStartScreenLocation: NSPoint?
    private var dragStartWindowOrigin: NSPoint?

    private static let fallbackSingleLineMaxWidth: CGFloat = 350

    // MARK: - Initialization

    init(
        message: String,
        icon: NSImage?,
        accentColor: NSColor?,
        showsAccentIndicator: Bool,
        wrapWidth: CGFloat? = nil,
        singleLineMaxWidth: CGFloat = ToastContentView.fallbackSingleLineMaxWidth
    ) {
        model = ToastContentModel(
            message: message,
            icon: icon,
            accentColor: accentColor.map { Color(nsColor: $0) },
            showsAccentIndicator: showsAccentIndicator,
            wrapWidth: (wrapWidth ?? 0) > 0 ? wrapWidth : nil,
            singleLineMaxWidth: singleLineMaxWidth
        )
        hostingView = NSHostingView(rootView: ToastContentSwiftUIView(model: model))

        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("ToastContentView does not support Interface Builder")
    }

    // MARK: - Update Content

    func update(message: String, icon: NSImage?, accentColor: NSColor?, showsAccentIndicator: Bool) {
        model.message = message
        model.icon = icon
        model.accentColor = accentColor.map { Color(nsColor: $0) }
        model.showsAccentIndicator = showsAccentIndicator
    }

    func setShowsAccentIndicator(_ showsAccentIndicator: Bool) {
        model.showsAccentIndicator = showsAccentIndicator
    }

    // MARK: - Style Helpers

    /// 根据样式返回默认图标
    static func defaultIcon(for style: Toast.Style) -> NSImage? {
        if #available(macOS 11.0, *) {
            let symbolName: String
            switch style {
            case .info:    symbolName = "info.circle.fill"
            case .success: symbolName = "checkmark.circle.fill"
            case .warning: symbolName = "exclamationmark.triangle.fill"
            case .error:   symbolName = "xmark.circle.fill"
            }
            return NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        }
        switch style {
        case .info:    return NSImage(named: NSImage.infoName)
        case .success: return NSImage(named: NSImage.statusAvailableName)
        case .warning: return NSImage(named: NSImage.cautionName)
        case .error:   return NSImage(named: NSImage.stopProgressFreestandingTemplateName)
        }
    }

    /// 根据样式返回强调色
    static func accentColor(for style: Toast.Style) -> NSColor? {
        switch style {
        case .info:    return NSColor(calibratedRed: 0.34, green: 0.66, blue: 0.96, alpha: 1.0)
        case .success: return NSColor(calibratedRed: 0.30, green: 0.78, blue: 0.40, alpha: 1.0)
        case .warning: return NSColor(calibratedRed: 1.00, green: 0.70, blue: 0.20, alpha: 1.0)
        case .error:   return NSColor(calibratedRed: 1.00, green: 0.35, blue: 0.30, alpha: 1.0)
        }
    }

    // MARK: - Dragging

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    override func mouseDown(with event: NSEvent) {
        guard let window = window else { return }
        dragStartScreenLocation = NSEvent.mouseLocation
        dragStartWindowOrigin = window.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window = window,
              let dragStartScreenLocation = dragStartScreenLocation,
              let dragStartWindowOrigin = dragStartWindowOrigin else {
            return
        }

        let currentLocation = NSEvent.mouseLocation
        let deltaX = currentLocation.x - dragStartScreenLocation.x
        let deltaY = currentLocation.y - dragStartScreenLocation.y
        let targetOrigin = NSPoint(
            x: dragStartWindowOrigin.x + deltaX,
            y: dragStartWindowOrigin.y + deltaY
        )

        if let panel = window as? NSPanel {
            window.setFrameOrigin(
                ToastManager.shared.snappedOrigin(for: panel, proposedOrigin: targetOrigin)
            )
        } else {
            window.setFrameOrigin(targetOrigin)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let panel = window as? NSPanel {
            ToastManager.shared.saveAnchor(for: panel)
        }
        clearDragState()
    }

    private func clearDragState() {
        dragStartScreenLocation = nil
        dragStartWindowOrigin = nil
    }
}
