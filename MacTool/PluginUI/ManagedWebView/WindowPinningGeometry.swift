//
// WindowPinningGeometry.swift
// MacTool 插件平台 · PluginUI 模块 · ManagedWebView
//
// 8 槽位钉位几何模型（第 5.2 节）：槽位帧计算（紧凑/展开尺寸由调用方
// 作为 size 传入）、拖拽就近吸附与屏内钳制，纯数值计算可单测。
// 坐标系与 AppKit 一致：原点在屏幕左下，y 向上（visibleFrame）。
//

import Foundation

// MARK: - 槽位

/// 钉位槽位（8 槽位，与 JS 桥 `window.pin(slot)` 的 slot 字符串一一对应）。
public enum WindowPinSlot: String, Sendable, Hashable, CaseIterable {
    /// 右上。
    case topRight = "top-right"
    /// 左上。
    case topLeft = "top-left"
    /// 右下。
    case bottomRight = "bottom-right"
    /// 左下。
    case bottomLeft = "bottom-left"
    /// 右中。
    case middleRight = "middle-right"
    /// 左中。
    case middleLeft = "middle-left"
    /// 顶部居中。
    case topCenter = "top-center"
    /// 底部居中。
    case bottomCenter = "bottom-center"
}

// MARK: - 几何

/// 钉位几何：槽位帧、吸附与钳制（纯函数）。
public enum WindowPinningGeometry {
    /// 缺省距屏边间距（pt）。
    public static let defaultMargin: CGFloat = 12

    /// 缺省拖拽吸附阈值（pt，槽位原点欧氏距离上限）。
    public static let defaultSnapThreshold: CGFloat = 48

    /// 槽位帧：给定窗口尺寸与槽位，返回贴边后的窗口帧。
    public static func frame(
        for slot: WindowPinSlot,
        size: CGSize,
        in screenFrame: CGRect,
        margin: CGFloat = defaultMargin
    ) -> CGRect {
        let x: CGFloat
        let y: CGFloat
        switch slot {
        case .topRight, .bottomRight, .middleRight:
            x = screenFrame.maxX - margin - size.width
        case .topLeft, .bottomLeft, .middleLeft:
            x = screenFrame.minX + margin
        case .topCenter, .bottomCenter:
            x = screenFrame.midX - size.width / 2
        }
        switch slot {
        case .topRight, .topLeft, .topCenter:
            y = screenFrame.maxY - margin - size.height
        case .bottomRight, .bottomLeft, .bottomCenter:
            y = screenFrame.minY + margin
        case .middleRight, .middleLeft:
            y = screenFrame.midY - size.height / 2
        }
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// 紧凑/展开尺寸选择：展开用 expandedSize，紧凑用 compactSize。
    public static func resolvedSize(
        expandedSize: CGSize,
        compactSize: CGSize,
        isExpanded: Bool
    ) -> CGSize {
        isExpanded ? expandedSize : compactSize
    }

    /// 槽位帧（紧凑或展开二选一后计算）。
    public static func frame(
        for slot: WindowPinSlot,
        expandedSize: CGSize,
        compactSize: CGSize,
        isExpanded: Bool,
        in screenFrame: CGRect,
        margin: CGFloat = defaultMargin
    ) -> CGRect {
        frame(
            for: slot,
            size: resolvedSize(
                expandedSize: expandedSize,
                compactSize: compactSize,
                isExpanded: isExpanded
            ),
            in: screenFrame,
            margin: margin
        )
    }

    /// 就近槽位：拖拽松手时按原点距离取最近槽位，超过阈值返回 nil。
    /// 距离为 proposed 原点与各槽位原点的欧氏距离（同尺寸口径）。
    public static func nearestSlot(
        proposedFrame: CGRect,
        in screenFrame: CGRect,
        margin: CGFloat = defaultMargin,
        threshold: CGFloat = defaultSnapThreshold
    ) -> WindowPinSlot? {
        var bestSlot: WindowPinSlot?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for slot in WindowPinSlot.allCases {
            let target = frame(
                for: slot, size: proposedFrame.size,
                in: screenFrame, margin: margin
            )
            let distance = hypot(
                proposedFrame.origin.x - target.origin.x,
                proposedFrame.origin.y - target.origin.y
            )
            if distance < bestDistance {
                bestDistance = distance
                bestSlot = slot
            }
        }
        return bestDistance <= threshold ? bestSlot : nil
    }

    /// 吸附后帧：命中槽位时返回槽位帧，否则返回钳制到屏内的原帧。
    public static func snappedFrame(
        proposedFrame: CGRect,
        in screenFrame: CGRect,
        margin: CGFloat = defaultMargin,
        threshold: CGFloat = defaultSnapThreshold
    ) -> CGRect {
        if let slot = nearestSlot(
            proposedFrame: proposedFrame,
            in: screenFrame,
            margin: margin,
            threshold: threshold
        ) {
            return frame(
                for: slot, size: proposedFrame.size,
                in: screenFrame, margin: margin
            )
        }
        return clamped(proposedFrame, to: screenFrame)
    }

    /// 屏内钳制：窗口完全留在 screenFrame 内（尺寸大于屏幕时贴左下并保留原尺寸）。
    public static func clamped(_ frame: CGRect, to screenFrame: CGRect) -> CGRect {
        let x = min(
            max(frame.origin.x, screenFrame.minX),
            max(screenFrame.minX, screenFrame.maxX - frame.width)
        )
        let y = min(
            max(frame.origin.y, screenFrame.minY),
            max(screenFrame.minY, screenFrame.maxY - frame.height)
        )
        return CGRect(x: x, y: y, width: frame.width, height: frame.height)
    }
}
