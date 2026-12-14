//
// ReviewWindowManager+Geometry.swift
// MacTool 插件平台 · MarkReview 插件 · Runtime
//
// 窗口几何（自 ReviewWindowManager 拆出）：屏幕定位与槽位紧凑框计算，
// 常量见 ReviewSlots。AppKit 坐标为左下原点。
//
import AppKit
import Foundation

extension ReviewWindowManager {
    // MARK: - 几何（AppKit 坐标：左下原点，与旧版逻辑坐标仅朝向差异）

    func screenRect(for window: NSWindow) -> NSRect? {
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
        return screen?.frame
    }

    func applyFrame(_ window: NSWindow, _ frame: NSRect) {
        window.setFrame(frame, display: true)
    }

    static func slotCompactFrame(_ slot: String, _ rect: NSRect) -> NSRect {
        let width = min(ReviewSlots.compactWidth, max(rect.width - ReviewSlots.slotMargin * 2, 280))
        let height = min(ReviewSlots.compactHeight, max(rect.height - ReviewSlots.slotMargin * 2, 320))
        let x: Double
        switch slot {
        case "top-left", "middle-left", "bottom-left":
            x = rect.minX + ReviewSlots.slotMargin
        case "top-center", "bottom-center":
            x = rect.midX - width / 2
        default:
            x = rect.maxX - width - ReviewSlots.slotMargin
        }
        let y: Double
        switch slot {
        case "top-left", "top-center", "top-right":
            y = rect.maxY - height - ReviewSlots.slotMargin
        case "middle-left", "middle-right":
            y = rect.midY - height / 2
        default:
            y = rect.minY + ReviewSlots.slotMargin
        }
        return NSRect(x: x, y: y, width: width, height: height)
    }

    static func geometry(of window: NSWindow) -> [Double] {
        let frame = window.frame
        return [frame.minX, frame.minY, frame.width, frame.height]
    }

    static func frame(from geometry: [Double]) -> NSRect {
        guard geometry.count == 4 else { return .zero }
        return NSRect(x: geometry[0], y: geometry[1], width: geometry[2], height: geometry[3])
    }
}
