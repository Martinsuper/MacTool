//
// PluginMenuBuilder.swift
// MacTool App · PluginPlatform（应用组装面，不引用业务 Controller）
//
// 动态菜单接线（T40）：由已装配的宿主/目录公开面构建菜单快照并生成
// NSMenu 区段：
// - 快照构建只读目录清单与宿主已激活集合副本（缓存自宿主公开访问器，
//   在 bootstrap 完成与命令调用成功后刷新），构建期间不激活插件、
//   不弹授权；快照为空时生成零条目（AppDelegate 据此零行插入）；
// - 条目目标由本构建器持有（AppDelegate 持有本对象引用，菜单构建与
//   点击处理期间对象存活）；点击条目异步调用宿主命令入口，失败仅以
//   脱敏 NSLog 记录（只含插件/命令 ID 与错误类别，不弹窗、不崩溃）；
// - 快捷键值类型仅在接线层转换为 NSMenuItem 键等价物与掩码；保留命令
//   ID 集合与快捷键映射由装配侧注入（缺省为空集/空映射），PluginUI
//   快照模型不认识 AppKit 类型；
// - 顶级菜单按插件折叠：多命令插件收进以插件名命名的子菜单，单命令
//   插件直接平铺。平铺全部命令时顶级行数随「插件数 × 每插件命令数」
//   膨胀并超出屏幕高度，折叠后只随插件数量增长；
// - 折叠与否、每插件/每命令展示与否、插件顺序与组内菜单顺序由宿主
//   设置页自定义（StatusMenuCustomizationStore），每次构建实时读取，
//   下一次打开菜单即生效；可用条目不足 2 时恒平铺（无可折叠内容）；
// - 「设置…」按类型分流：声明了设置贡献的插件跳宿主统一设置页对应
//   tab（openPluginSettings 回调），其余富 UI 插件保持命令直达。
//

import AppKit
import Foundation
import PluginKernel
import PluginSDK
import PluginUI

/// 插件菜单构建器：持有宿主引用与快照缓存，负责生成菜单区段条目并
/// 处理条目点击（异步调用宿主命令入口）。
@MainActor
final class PluginMenuBuilder {
    private let host: PluginPlatformHost
    private let catalog: PluginCatalog
    private let managementStore: PluginManagementStore?
    private let reservedCommandIDs: Set<CommandID>
    private let keyEquivalents: [CommandID: PluginMenuKeyEquivalent]
    /// 菜单自定义缝隙（默认标准 UserDefaults；设置页与本构建器共用同一键）。
    private let customizationStore: StatusMenuCustomizationStore
    /// 声明式插件「设置…」分流回调（由 AppDelegate 装配到统一设置页 tab）；nil 时全走命令直达。
    private let openPluginSettings: ((PluginID) -> Void)?
    /// 状态明细提供者（由 AppDelegate 装配到标题槽缓存快照）：命中插件时其菜单组
    /// 追加只读明细行（带 fractions 的状态行逐层数值），无缓存则不渲染。
    private let statusDetailProvider: ((PluginID) -> PluginManagementDescriptor?)?

    /// 已激活插件 ID 缓存（宿主公开访问器快照；构建菜单时只读使用）。
    private(set) var activatedPluginIDs: Set<PluginID> = []
    /// 最近构建的快照（供诊断与后续检查，只读保留）。
    private(set) var lastSnapshot: PluginMenuSnapshot?

    /// 构造（保留集合与快捷键映射由宿主装配侧提供，缺省为空）。
    init(
        host: PluginPlatformHost,
        catalog: PluginCatalog,
        managementStore: PluginManagementStore? = nil,
        reservedCommandIDs: Set<CommandID> = [],
        keyEquivalents: [CommandID: PluginMenuKeyEquivalent] = [:],
        customizationStore: StatusMenuCustomizationStore = StatusMenuCustomizationStore(),
        openPluginSettings: ((PluginID) -> Void)? = nil,
        statusDetailProvider: ((PluginID) -> PluginManagementDescriptor?)? = nil
    ) {
        self.host = host
        self.catalog = catalog
        self.managementStore = managementStore
        self.reservedCommandIDs = reservedCommandIDs
        self.keyEquivalents = keyEquivalents
        self.customizationStore = customizationStore
        self.openPluginSettings = openPluginSettings
        self.statusDetailProvider = statusDetailProvider
    }

    /// 从宿主刷新已激活集合缓存（bootstrap 完成与命令调用成功后调用；
    /// 返回刷新后的集合副本）。
    @discardableResult
    func refreshActivatedPluginIDs() async -> Set<PluginID> {
        activatedPluginIDs = Set(await host.activatedPluginIDs())
        return activatedPluginIDs
    }

    /// 构建插件菜单区段条目（同步只读）：快照为空时返回空数组，调用方
    /// 据此零行插入。每次构建顺带触发一次异步刷新，使下一次构建的
    /// 激活集合保持新鲜（本次构建结果不受刷新影响，保证确定性）。
    func makeItems() -> [NSMenuItem] {
        let enabled = (try? managementStore?.allRecords()).map {
            Set($0.filter(\.enabledIntent).map(\.pluginID))
        }
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: catalog.allManifests,
            reservedCommandIDs: reservedCommandIDs,
            activatedPluginIDs: activatedPluginIDs,
            enabledPluginIDs: enabled,
            keyEquivalents: keyEquivalents
        )
        lastSnapshot = snapshot
        Task { _ = await self.refreshActivatedPluginIDs() }
        guard !snapshot.isEmpty else { return [] }

        // 顶级菜单按插件折叠（见文件头）：先按用户自定义过滤（插件级、
        // 命令级隐藏）并重排，再逐组决定折叠/平铺——可用条目不足 2 时
        // 恒平铺，平铺组之间以分隔线分区（子菜单行自带箭头、无需分区）。
        // 子菜单父条目保持可用，即使其下条目全部因未激活被禁用，也能
        // 展开查看原因；禁用标题行不再占用顶级行数。
        let customization = customizationStore.load()
        let groups = Self.groupedEntries(in: snapshot)
        let groupsByPluginID = Dictionary(
            groups.map { ($0.pluginID, $0.entries) }, uniquingKeysWith: { first, _ in first }
        )
        var items: [NSMenuItem] = []
        for pluginID in customization.orderedPluginIDs(groups.map(\.pluginID)) {
            guard customization.isPluginVisible(pluginID),
                  let entries = groupsByPluginID[pluginID]
            else { continue }
            let visibleEntries = entries.filter { customization.isCommandVisible($0.commandID) }
            guard !visibleEntries.isEmpty else { continue }
            // 组内顺序：用户命令顺序优先，未列入者按快照原序（orderedCommandIDs）。
            let entriesByCommandID = Dictionary(
                visibleEntries.map { ($0.commandID, $0) }, uniquingKeysWith: { first, _ in first }
            )
            let orderedEntries = customization
                .orderedCommandIDs(visibleEntries.map(\.commandID), pluginID: pluginID)
                .compactMap { entriesByCommandID[$0] }
            let detailItems = Self.makeStatusDetailItems(
                displayName: catalog.manifest(for: pluginID)?.name ?? "插件工具",
                descriptor: statusDetailProvider?(pluginID)
            )
            if customization.isCollapsed(pluginID), orderedEntries.count > 1 {
                let title = catalog.manifest(for: pluginID)?.name ?? "插件工具"
                let submenu = NSMenu(title: title)
                for entry in orderedEntries {
                    submenu.addItem(menuItem(for: entry))
                }
                if !detailItems.isEmpty {
                    submenu.addItem(.separator())
                    detailItems.forEach { submenu.addItem($0) }
                }
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.submenu = submenu
                items.append(item)
            } else {
                if !items.isEmpty { items.append(.separator()) }
                for entry in orderedEntries {
                    items.append(menuItem(for: entry))
                }
                if !detailItems.isEmpty {
                    items.append(.separator())
                    items.append(contentsOf: detailItems)
                }
            }
        }
        return items
    }

    /// 按插件分组的快照条目（折叠口径）：沿用快照分区序与区内条目序，
    /// 同一插件跨区段出现时合并为一组（状态栏只按插件折叠，不按区段
    /// 重复成行）。纯函数面，不触碰宿主对象，供菜单构建与单测共用。
    static func groupedEntries(
        in snapshot: PluginMenuSnapshot
    ) -> [(pluginID: PluginID, entries: [PluginMenuEntry])] {
        var order: [PluginID] = []
        var entriesByPlugin: [PluginID: [PluginMenuEntry]] = [:]
        for section in snapshot.sections {
            for entry in section.entries {
                if entriesByPlugin[entry.pluginID] == nil {
                    order.append(entry.pluginID)
                }
                entriesByPlugin[entry.pluginID, default: []].append(entry)
            }
        }
        return order.map { (pluginID: $0, entries: entriesByPlugin[$0] ?? []) }
    }

    /// 状态明细项（纯函数面，供单测）：描述中携带 fractions 现存层的状态行汇总为
    /// 一条自定义视图菜单项（组标题 + 每行行名 + 每层标签/到期文案/百分比一行、进度条在下，
    /// 标签取 fractionLabels，缺失兜底「第 N 层」；到期文案取 fractionResetTexts，
    /// 缺失或空串表示该层无到期时间）。无此类行或无描述时为空（菜单不渲染明细段）。
    static func makeStatusDetailItems(
        displayName: String, descriptor: PluginManagementDescriptor?
    ) -> [NSMenuItem] {
        guard let descriptor else { return [] }
        let rows = descriptor.status.filter { ($0.fractions ?? []).contains(where: { $0 >= 0 }) }
        guard !rows.isEmpty else { return [] }
        let sections = rows.map { row in
            StatusDetailMenuView.Section(
                title: row.label,
                layers: (row.fractions ?? []).enumerated().compactMap { index, fraction in
                    guard fraction >= 0 else { return nil }
                    let label = row.fractionLabels.flatMap {
                        index < $0.count && !$0[index].isEmpty ? $0[index] : nil
                    } ?? "第\(index + 1)层"
                    var resetText = ""
                    if let texts = row.fractionResetTexts, index < texts.count {
                        resetText = texts[index]
                    }
                    return StatusDetailMenuView.Layer(label: label, fraction: fraction, resetText: resetText)
                }
            )
        }
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.view = StatusDetailMenuView(displayName: displayName, sections: sections)
        item.isEnabled = false
        return [item]
    }

    /// 菜单设置分流判定（纯函数）：命令为归属插件的「<id>.settings」且该插件
    /// 声明了设置贡献（count > 0）时返回插件 ID（跳宿主统一页 tab），否则 nil
    /// （富 UI 插件保持命令直达自己的设置窗口）。
    static func declarativeSettingsPluginID(
        for commandID: CommandID, pluginID: PluginID, declarativeSettingsCount: Int
    ) -> PluginID? {
        guard commandID.rawValue == pluginID.rawValue + ".settings",
              declarativeSettingsCount > 0
        else { return nil }
        return pluginID
    }

    /// 单条快照条目 → 菜单条目：标题与键等价物取自快照，失效条目禁用
    /// 并以工具提示携带失效原因；目标为本构建器（点击异步执行命令）。
    private func menuItem(for entry: PluginMenuEntry) -> NSMenuItem {
        let (keyEquivalent, modifierMask) = Self.keyEquivalentMapping(
            for: entry.keyEquivalent
        )
        let item = NSMenuItem(
            title: entry.title,
            action: #selector(pluginMenuItemClicked(_:)),
            keyEquivalent: keyEquivalent
        )
        item.keyEquivalentModifierMask = modifierMask
        item.target = self
        item.isEnabled = entry.isEnabled
        item.toolTip = entry.invalidReason?.rawValue
        // 命令 ID 原始字符串随条目自带（不依赖构建器内索引状态）。
        item.representedObject = entry.commandID.rawValue
        return item
    }

    /// 插件条目点击：解析命令 ID 后异步调用宿主命令入口（休眠激活在
    /// 宿主内部完成）；成功后刷新激活集合缓存；失败仅脱敏日志一行。
    /// 例外：声明了设置贡献的插件的「设置…」命令不走命令入口，改跳宿主
    /// 统一设置页对应 tab（分流判定见 declarativeSettingsPluginID）。
    @objc private func pluginMenuItemClicked(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
            let commandID = try? CommandID(rawValue)
        else {
            NSLog("MacTool plugin menu: invalid represented command")
            return
        }
        if let openPluginSettings,
           let ownerID = catalog.command(for: commandID)?.pluginID,
           let pluginID = Self.declarativeSettingsPluginID(
               for: commandID, pluginID: ownerID,
               declarativeSettingsCount: catalog.manifest(for: ownerID)?.contributions.settings.count ?? 0
           ) {
            openPluginSettings(pluginID)
            return
        }
        let host = self.host
        Task {
            do {
                try await host.invokeCommand(commandID: commandID)
                _ = await self.refreshActivatedPluginIDs()
            } catch let error as PluginError {
                NSLog(
                    "MacTool plugin menu command failed: command=%@ kind=%@",
                    commandID.rawValue, error.kind?.rawValue ?? "application"
                )
            } catch {
                NSLog(
                    "MacTool plugin menu command failed: command=%@ kind=unknown",
                    commandID.rawValue
                )
            }
        }
    }

    /// 快捷键值 → AppKit 键等价物与掩码：单字符口径方生效，其余值
    /// 不设置键等价物（条目仍展示、仍可点击）。
    private static func keyEquivalentMapping(
        for keyEquivalent: PluginMenuKeyEquivalent?
    ) -> (keyEquivalent: String, modifierMask: NSEvent.ModifierFlags) {
        guard let keyEquivalent, keyEquivalent.isWellFormed else {
            return ("", [])
        }
        var mask: NSEvent.ModifierFlags = []
        let modifiers = keyEquivalent.modifiers
        if modifiers.contains(.command) { mask.insert(.command) }
        if modifiers.contains(.option) { mask.insert(.option) }
        if modifiers.contains(.control) { mask.insert(.control) }
        if modifiers.contains(.shift) { mask.insert(.shift) }
        if modifiers.contains(.function) { mask.insert(.function) }
        return (keyEquivalent.key, mask)
    }
}

// MARK: - 状态明细自定义视图

/// 状态明细菜单项的自定义视图：组标题 + 每行行名 + 每层（标签 + 到期文案 + 百分比一行、进度条在下）。
/// 纯绘制快照数据（菜单打开时按标题槽缓存渲染，不再请求插件）；条色与圆环同口径
/// （多层固定色、低于 20% 改红）。坐标系 y 向上，自顶向下逐行排布。
final class StatusDetailMenuView: NSView {
    struct Layer: Equatable {
        let label: String
        let fraction: Double
        /// 该层到期文案（插件已格式化）；空串表示无到期时间，不绘制。
        let resetText: String
    }

    struct Section: Equatable {
        let title: String
        let layers: [Layer]
    }

    let displayName: String
    let sections: [Section]

    private static let menuWidth: CGFloat = 300
    private static let horizontalPadding: CGFloat = 14
    private static let verticalPadding: CGFloat = 10
    private static let headerHeight: CGFloat = 18
    private static let sectionTitleHeight: CGFloat = 17
    /// 每层两行：文本行（标签/到期文案/百分比）+ 整行进度条。
    private static let layerRowHeight: CGFloat = 27
    private static let sectionSpacing: CGFloat = 8

    init(displayName: String, sections: [Section]) {
        self.displayName = displayName
        self.sections = sections
        let contentHeight = sections.reduce(CGFloat(0)) {
            $0 + Self.sectionTitleHeight + CGFloat($1.layers.count) * Self.layerRowHeight + Self.sectionSpacing
        }
        let height = Self.verticalPadding * 2 + Self.headerHeight + contentHeight
        super.init(frame: NSRect(x: 0, y: 0, width: Self.menuWidth, height: height))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        var topY = bounds.height - Self.verticalPadding
        drawText(
            "\(displayName) · 状态明细",
            font: .systemFont(ofSize: 11, weight: .semibold),
            color: .secondaryLabelColor,
            x: Self.horizontalPadding, topY: topY
        )
        topY -= Self.headerHeight
        for section in sections {
            drawText(
                section.title,
                font: .systemFont(ofSize: 12, weight: .semibold),
                color: .labelColor,
                x: Self.horizontalPadding, topY: topY
            )
            topY -= Self.sectionTitleHeight
            for (index, layer) in section.layers.enumerated() {
                drawText(
                    layer.label,
                    font: .systemFont(ofSize: 11),
                    color: .labelColor,
                    x: Self.horizontalPadding, topY: topY - 2
                )
                let valueText = "\(Int((layer.fraction * 100).rounded()))%"
                let valueFont = NSFont.systemFont(ofSize: 11, weight: .medium)
                let valueSize = (valueText as NSString).size(withAttributes: [.font: valueFont])
                let valueX = bounds.width - Self.horizontalPadding - valueSize.width
                drawText(
                    valueText,
                    font: valueFont,
                    color: .labelColor,
                    x: valueX, topY: topY - 2
                )
                if !layer.resetText.isEmpty {
                    let resetFont = NSFont.systemFont(ofSize: 9.5)
                    let resetSize = (layer.resetText as NSString).size(withAttributes: [.font: resetFont])
                    drawText(
                        layer.resetText,
                        font: resetFont,
                        color: .secondaryLabelColor,
                        x: valueX - 8 - resetSize.width, topY: topY - 2
                    )
                }
                // 进度条整行在文本行下方（高度 5pt 圆角），与设置页 windowRow 同结构。
                let barCenterY = topY - 20
                let barX = Self.horizontalPadding
                let barWidth = bounds.width - Self.horizontalPadding * 2
                let barRect = NSRect(x: barX, y: barCenterY - 2.5, width: barWidth, height: 5)
                NSColor.separatorColor.withAlphaComponent(0.35).setFill()
                NSBezierPath(roundedRect: barRect, xRadius: 2.5, yRadius: 2.5).fill()
                if layer.fraction > 0 {
                    let fillWidth = max(barWidth * CGFloat(min(max(layer.fraction, 0), 1)), 5)
                    let fillRect = NSRect(x: barX, y: barCenterY - 2.5, width: fillWidth, height: 5)
                    StatusBarRingRenderer.layerColor(
                        layerIndex: index, layerCount: section.layers.count, fraction: layer.fraction
                    ).setFill()
                    NSBezierPath(roundedRect: fillRect, xRadius: 2.5, yRadius: 2.5).fill()
                }
                topY -= Self.layerRowHeight
            }
            topY -= Self.sectionSpacing
        }
    }

    private func drawText(_ text: String, font: NSFont, color: NSColor, x: CGFloat, topY: CGFloat) {
        let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let size = attributed.size()
        attributed.draw(at: NSPoint(x: x, y: topY - size.height))
    }
}
