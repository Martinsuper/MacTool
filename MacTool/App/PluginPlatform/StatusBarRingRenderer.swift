//
// StatusBarRingRenderer.swift
// MacTool App · PluginPlatform（应用组装面）
//
// 菜单栏标题槽的圆环图标绘制：轨道圈 + 从顶部顺时针扫过的进度弧。支持
// 单圆环（数值行 fraction，按比例分级变色）与多圆环嵌套层（每行 fractions
// 外→内各层并排成组，多层时各层用苹果运动环式固定配色区分窗口：外粉/中绿/
// 内青，某层剩余 <20% 时该层改红警示）。非模板图：固定语义色在明暗两种
// 菜单栏外观下均可读。纯呈现，无状态。

import AppKit

@MainActor
enum StatusBarRingRenderer {
    /// 单圆环图 size 18pt（数值行 fraction 用）。
    static func image(fraction: Double) -> NSImage {
        let side: CGFloat = 18
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        defer { image.unlockFocus() }
        drawRingLayers([min(max(fraction, 0), 1)], in: NSRect(x: 0, y: 0, width: side, height: side))
        image.isTemplate = false
        return image
    }

    /// 多圆环合成图：内层数组每项是一枚圆环的层值（外→内，负值层跳过），空环不占位。
    /// percents 与 rings 同序（每环贴身数字，nil 项不绘制），labels 与 rings 同序
    /// （每环前方短标签如供应商名，nil/空项不绘制），供「多圆环+贴身数字」样式。
    static func compositeImage(rings: [[Double]], percents: [Int]? = nil, labels: [String?]? = nil) -> NSImage {
        let textFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        func makeText(_ string: String?) -> NSAttributedString? {
            guard let string, !string.isEmpty else { return nil }
            return NSAttributedString(
                string: string,
                attributes: [.font: textFont, .foregroundColor: NSColor.labelColor]
            )
        }
        let units: [(layers: [Double], labelText: NSAttributedString?, percentText: NSAttributedString?)] =
            rings.enumerated().map { index, layers in
                guard layers.contains(where: { $0 >= 0 }) else { return nil }
                let percentText = makeText(
                    percents != nil && index < percents!.count ? "\(percents![index])%" : nil
                )
                let labelText = makeText(labels != nil && index < labels!.count ? labels![index] : nil)
                return (layers: layers, labelText: labelText, percentText: percentText)
            }.compactMap { $0 }
        let side: CGFloat = 18
        let spacing: CGFloat = 6
        let textGap: CGFloat = 3
        var width: CGFloat = units.isEmpty ? side : 0
        for (index, unit) in units.enumerated() {
            width += (unit.labelText.map { $0.size().width + textGap } ?? 0)
            width += side + (unit.percentText.map { textGap + $0.size().width } ?? 0)
            if index > 0 { width += spacing }
        }
        let image = NSImage(size: NSSize(width: width, height: side))
        image.lockFocus()
        defer { image.unlockFocus() }
        var cursorX: CGFloat = 0
        for unit in units {
            if let text = unit.labelText {
                let textSize = text.size()
                text.draw(at: NSPoint(x: cursorX, y: (side - textSize.height) / 2))
                cursorX += textSize.width + textGap
            }
            drawRingLayers(unit.layers, in: NSRect(x: cursorX, y: 0, width: side, height: side))
            cursorX += side
            if let text = unit.percentText {
                let textSize = text.size()
                text.draw(at: NSPoint(x: cursorX + textGap, y: (side - textSize.height) / 2))
                cursorX += textGap + textSize.width
            }
            cursorX += spacing
        }
        image.isTemplate = false
        return image
    }

    /// 一枚圆环的嵌套层绘制：layers 索引即层位（0=最外层，如 5 小时；1=7 天；2=30 天），
    /// 半径恒按层序号内缩；负值层表示该窗口不存在，直接跳过不补位、不移位，
    /// 后续层仍落在自己语义的位置上。层数越多线宽越细。
    private static func drawRingLayers(_ layers: [Double], in box: NSRect) {
        guard layers.contains(where: { $0 >= 0 }) else { return }
        let center = NSPoint(x: box.midX, y: box.midY)
        let outerRadius = min(box.width, box.height) / 2 - 1.5
        let lineWidth: CGFloat = layers.count > 1 ? 1.8 : 2.5
        let step: CGFloat = layers.count > 1 ? 3.0 : 0
        for (index, fraction) in layers.enumerated() {
            guard fraction >= 0 else { continue }
            let radius = outerRadius - CGFloat(index) * step
            guard radius > lineWidth / 2 else { break }
            let clamped = min(max(fraction, 0), 1)
            // 轨道圈。
            let track = NSBezierPath(ovalIn: NSRect(
                x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2
            ))
            track.lineWidth = lineWidth
            NSColor.separatorColor.withAlphaComponent(0.4).setStroke()
            track.stroke()
            // 进度弧（AppKit 坐标 y 向上：顶部为 90°，顺时针即角度递减）。
            if clamped > 0 {
                let arc = NSBezierPath()
                arc.appendArc(
                    withCenter: center, radius: radius,
                    startAngle: 90, endAngle: 90 - 360 * clamped, clockwise: true
                )
                arc.lineWidth = lineWidth
                arc.lineCapStyle = .round
                layerColor(layerIndex: index, layerCount: layers.count, fraction: clamped).setStroke()
                arc.stroke()
            }
        }
    }

    /// 比例分级色（与 VoiceInput QuotaSeverity.forRemaining 同阈值；单层圆环用）。
    static func severityColor(for fraction: Double) -> NSColor {
        if fraction < 0.2 { return .systemRed }
        if fraction < 0.5 { return .systemOrange }
        return .systemGreen
    }

    /// 层配色：多层时按层序固定色（外粉/中绿/内青，苹果运动环式，微透叠色），
    /// 剩余 <20% 时该层改红警示；单层回退分级色。
    static func layerColor(layerIndex: Int, layerCount: Int, fraction: Double) -> NSColor {
        guard layerCount > 1 else { return severityColor(for: fraction) }
        if fraction < 0.2 { return .systemRed }
        let base: NSColor
        switch layerIndex {
        case 0: base = .systemPink
        case 1: base = .systemGreen
        default: base = .systemCyan
        }
        return base.withAlphaComponent(0.92)
    }
}
