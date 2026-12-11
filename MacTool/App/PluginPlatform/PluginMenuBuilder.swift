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
//   快照模型不认识 AppKit 类型。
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
        keyEquivalents: [CommandID: PluginMenuKeyEquivalent] = [:]
    ) {
        self.host = host
        self.catalog = catalog
        self.managementStore = managementStore
        self.reservedCommandIDs = reservedCommandIDs
        self.keyEquivalents = keyEquivalents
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

        var items: [NSMenuItem] = []
        for (index, section) in snapshot.sections.enumerated() {
            if index > 0 {
                items.append(.separator())
            }
            // 区段标题稳定：标题行禁用，仅作分区标识（不响应点击）。
            let owners = Set(section.entries.map(\.pluginID))
            let title = owners.count == 1 ? owners.first.flatMap { catalog.manifest(for: $0)?.name } : nil
            let header = NSMenuItem(title: title ?? "插件工具", action: nil, keyEquivalent: "")
            header.isEnabled = false
            items.append(header)
            for entry in section.entries {
                items.append(menuItem(for: entry))
            }
        }
        return items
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
    @objc private func pluginMenuItemClicked(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
            let commandID = try? CommandID(rawValue)
        else {
            NSLog("MacTool plugin menu: invalid represented command")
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
