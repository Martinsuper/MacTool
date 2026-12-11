//
// PluginMenuSnapshot.swift
// MacTool 插件平台 · PluginUI 模块 · MenuCommands
//
// 动态菜单快照模型与构建器（T40，docs/plugin-implementation-tasks.md T40、
// docs/plugin-development.md 静态热键/休眠激活相关行）：
// - 纯值类型、确定性：只依赖 PluginSDK 与 Foundation，不导入
//   AppKit/SwiftUI；构建菜单只读快照，不触发插件激活或系统授权；
// - 输入：清单集合、宿主保留命令 ID 集合、已激活插件集合、快捷键映射
//   （CommandID → 键等价物值类型，由宿主装配侧提供）；
// - 输出不可变快照：按菜单位置（location）分区、区内按（插件 ID,
//   命令 ID）排序的条目与诊断计数；构建结果与输入顺序无关。
//
// 裁决规则（优先级自上而下）：
// 1. 保留命令 ID 的条目绝不进入快照（宿主保留 ID 不可被插件覆盖），
//    记 reservedConflict 排除诊断；
// 2. 菜单引用本清单未声明命令的条目排除，记 commandMissing 排除诊断；
// 3. 其余条目保留展示：插件未激活 → pluginNotActivated 禁用；
// 4. 跨插件重复命令：仅排序后首个可用（已激活）条目可用，其余
//    duplicateCommand 禁用；无可用条目时不产生重复裁决（全部按未激活
//    记账），首个可用者胜出（未激活条目不占用胜出位）；
// 5. 快捷键重复：仅排序后首个可用条目可用，其余 shortcutConflict
//    禁用；已被前序规则禁用的条目不参与快捷键裁决、不消耗快捷键位。
//

import Foundation
import PluginSDK

// MARK: - 失效原因

/// 菜单条目失效原因（结构化枚举，原始值供诊断与日志使用）。
public enum PluginMenuInvalidReason: String, Sendable, Hashable, CaseIterable {
    /// 命令 ID 为宿主保留 ID（条目被排除，不进入快照）。
    case reservedConflict
    /// 跨插件重复命令（仅排序首个可用条目胜出）。
    case duplicateCommand
    /// 快捷键重复（仅排序首个可用条目胜出）。
    case shortcutConflict
    /// 插件未激活（条目保留展示并禁用）。
    case pluginNotActivated
    /// 菜单引用的命令未在本清单声明（条目被排除）。
    case commandMissing
}

// MARK: - 条目与区段

/// 菜单快照条目：不可变值类型，携带可用性与失效原因。
public struct PluginMenuEntry: Sendable, Hashable {
    /// 命令 ID。
    public let commandID: CommandID
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 展示标题（取自命令贡献声明）。
    public let title: String
    /// 菜单位置（分区键，取自菜单贡献声明）。
    public let location: String
    /// 快捷键（宿主装配侧映射提供；无映射时为 nil）。
    public let keyEquivalent: PluginMenuKeyEquivalent?
    /// 失效原因；nil 表示可用。
    public let invalidReason: PluginMenuInvalidReason?

    /// 公开构造。
    public init(
        commandID: CommandID,
        pluginID: PluginID,
        title: String,
        location: String,
        keyEquivalent: PluginMenuKeyEquivalent?,
        invalidReason: PluginMenuInvalidReason?
    ) {
        self.commandID = commandID
        self.pluginID = pluginID
        self.title = title
        self.location = location
        self.keyEquivalent = keyEquivalent
        self.invalidReason = invalidReason
    }

    /// 是否可用（可被点击执行）。
    public var isEnabled: Bool { invalidReason == nil }
}

/// 快照区段：同一菜单位置的条目集合（区内按插件 ID、命令 ID 排序）。
public struct PluginMenuSection: Sendable, Hashable {
    /// 菜单位置。
    public let location: String
    /// 区段条目（按插件 ID、命令 ID 升序）。
    public let entries: [PluginMenuEntry]

    /// 公开构造。
    public init(location: String, entries: [PluginMenuEntry]) {
        self.location = location
        self.entries = entries
    }
}

// MARK: - 诊断

/// 被排除条目的诊断记录（保留冲突与命令缺失两类不进入快照的条目）；
/// 按插件 ID、命令 ID、位置与原因排序，保证结果确定。
public struct PluginMenuExclusion: Sendable, Hashable {
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 命令 ID（菜单引用的命令）。
    public let commandID: CommandID
    /// 菜单位置。
    public let location: String
    /// 排除原因（reservedConflict 或 commandMissing）。
    public let reason: PluginMenuInvalidReason

    /// 公开构造。
    public init(
        pluginID: PluginID,
        commandID: CommandID,
        location: String,
        reason: PluginMenuInvalidReason
    ) {
        self.pluginID = pluginID
        self.commandID = commandID
        self.location = location
        self.reason = reason
    }
}

/// 快照诊断计数：每类失效原因的条目数量与排除明细。
/// duplicateCommand / shortcutConflict / pluginNotActivated 计数对应
/// 快照内被禁用的条目；reservedConflict / commandMissing 计数对应被
/// 排除的条目（明细见 exclusions）。
public struct PluginMenuDiagnostics: Sendable, Equatable, Hashable {
    /// 宿主保留冲突（被排除）条目数量。
    public let reservedConflictCount: Int
    /// 重复命令（被禁用）条目数量。
    public let duplicateCommandCount: Int
    /// 快捷键冲突（被禁用）条目数量。
    public let shortcutConflictCount: Int
    /// 插件未激活（被禁用）条目数量。
    public let pluginNotActivatedCount: Int
    /// 命令缺失（被排除）条目数量。
    public let commandMissingCount: Int
    /// 被排除条目明细（按插件 ID、命令 ID、位置、原因排序）。
    public let exclusions: [PluginMenuExclusion]

    /// 公开构造（缺省全零，供组装自定义诊断）。
    public init(
        reservedConflictCount: Int = 0,
        duplicateCommandCount: Int = 0,
        shortcutConflictCount: Int = 0,
        pluginNotActivatedCount: Int = 0,
        commandMissingCount: Int = 0,
        exclusions: [PluginMenuExclusion] = []
    ) {
        self.reservedConflictCount = reservedConflictCount
        self.duplicateCommandCount = duplicateCommandCount
        self.shortcutConflictCount = shortcutConflictCount
        self.pluginNotActivatedCount = pluginNotActivatedCount
        self.commandMissingCount = commandMissingCount
        self.exclusions = exclusions
    }

    /// 全部被禁用条目数量（重复命令 + 快捷键冲突 + 未激活）。
    public var disabledEntryCount: Int {
        duplicateCommandCount + shortcutConflictCount + pluginNotActivatedCount
    }

    /// 全部被排除条目数量（保留冲突 + 命令缺失）。
    public var excludedEntryCount: Int {
        reservedConflictCount + commandMissingCount
    }
}

// MARK: - 快照

/// 不可变菜单快照：分区有序、区内有序，构建结果与输入顺序无关，
/// 同集合两次构建全等（Equatable 断言面）。
public struct PluginMenuSnapshot: Sendable, Equatable, Hashable {
    /// 区段列表（按菜单位置升序；空区段不出现）。
    public let sections: [PluginMenuSection]
    /// 诊断计数与排除明细。
    public let diagnostics: PluginMenuDiagnostics

    /// 公开构造。
    public init(sections: [PluginMenuSection], diagnostics: PluginMenuDiagnostics) {
        self.sections = sections
        self.diagnostics = diagnostics
    }

    /// 全部条目（分区次序拼接）。
    public var entries: [PluginMenuEntry] {
        sections.flatMap(\.entries)
    }

    /// 快照是否无任何区段（清单无可用菜单贡献时为 true）。
    public var isEmpty: Bool { sections.isEmpty }

    /// 可用条目数量。
    public var enabledEntryCount: Int {
        entries.filter(\.isEnabled).count
    }
}

// MARK: - 构建器

/// 菜单快照构建器：纯函数式构建，无内部状态，结果确定性与输入顺序无关。
public enum PluginMenuSnapshotBuilder {
    private struct Candidate {
        var pluginID: PluginID
        var commandID: CommandID
        var location: String
        var title: String
        var invalidReason: PluginMenuInvalidReason?
    }

    /// 由清单集合与宿主侧输入构建不可变快照。
    /// - Parameters:
    ///   - manifests: 清单集合（顺序不影响结果；同插件可分多份清单出现，
    ///     命令标题按（命令 ID, 标题）排序后首个确定性胜出）。
    ///   - reservedCommandIDs: 宿主保留命令 ID 集合；命中条目绝不进入快照。
    ///   - activatedPluginIDs: 已激活插件集合；不在集合内的条目保留展示
    ///     并以 pluginNotActivated 禁用。
    ///   - keyEquivalents: 快捷键映射（CommandID → 键等价物值类型）。
    public static func build(
        manifests: [PluginManifest],
        reservedCommandIDs: Set<CommandID>,
        activatedPluginIDs: Set<PluginID>,
        enabledPluginIDs: Set<PluginID>? = nil,
        keyEquivalents: [CommandID: PluginMenuKeyEquivalent] = [:]
    ) -> PluginMenuSnapshot {
        let titlesByPluginAndCommand = commandTitles(for: manifests)

        let collected = collectCandidates(
            manifests: manifests,
            titlesByPluginAndCommand: titlesByPluginAndCommand,
            reservedCommandIDs: reservedCommandIDs
        )
        var candidates = collected.candidates
        let exclusions = collected.exclusions
        adjudicate(
            &candidates,
            activatedPluginIDs: enabledPluginIDs ?? activatedPluginIDs,
            keyEquivalents: keyEquivalents
        )

        // 分区：按位置升序，区内保持全局排序（插件 ID, 命令 ID 升序）。
        let entries = candidates.map { candidate in
            PluginMenuEntry(
                commandID: candidate.commandID,
                pluginID: candidate.pluginID,
                title: candidate.title,
                location: candidate.location,
                keyEquivalent: keyEquivalents[candidate.commandID],
                invalidReason: candidate.invalidReason
            )
        }
        var entriesByLocation: [String: [PluginMenuEntry]] = [:]
        for entry in entries {
            entriesByLocation[entry.location, default: []].append(entry)
        }
        let sections = entriesByLocation.keys.sorted().map { location in
            PluginMenuSection(
                location: location,
                entries: entriesByLocation[location] ?? []
            )
        }

        // 诊断计数：禁用类按最终原因计；排除类按排除明细计。
        let sortedExclusions = exclusions.sorted { left, right in
            if left.pluginID.rawValue != right.pluginID.rawValue {
                return left.pluginID.rawValue < right.pluginID.rawValue
            }
            if left.commandID.rawValue != right.commandID.rawValue {
                return left.commandID.rawValue < right.commandID.rawValue
            }
            if left.location != right.location {
                return left.location < right.location
            }
            return left.reason.rawValue < right.reason.rawValue
        }
        let diagnostics = PluginMenuDiagnostics(
            reservedConflictCount: sortedExclusions
                .filter { $0.reason == .reservedConflict }.count,
            duplicateCommandCount: entries
                .filter { $0.invalidReason == .duplicateCommand }.count,
            shortcutConflictCount: entries
                .filter { $0.invalidReason == .shortcutConflict }.count,
            pluginNotActivatedCount: entries
                .filter { $0.invalidReason == .pluginNotActivated }.count,
            commandMissingCount: sortedExclusions
                .filter { $0.reason == .commandMissing }.count,
            exclusions: sortedExclusions
        )
        return PluginMenuSnapshot(sections: sections, diagnostics: diagnostics)
    }

    /// 命令标题索引（构建辅助）：按（插件 ID, 命令 ID, 标题）排序后首个胜出，
    /// 保证输入顺序无关。
    private static func commandTitles(
        for manifests: [PluginManifest]
    ) -> [PluginID: [CommandID: String]] {
        // 命令标题索引：（插件 ID, 命令 ID）→ 标题。按（插件 ID, 命令 ID,
        // 标题）排序后首个胜出，保证输入顺序无关。
        var titlesByPluginAndCommand: [PluginID: [CommandID: String]] = [:]
        let sortedCommands: [(pluginID: PluginID, command: CommandContribution)] =
            manifests.flatMap { manifest in
                manifest.contributions.commands.map {
                    (pluginID: manifest.id, command: $0)
                }
            }.sorted { left, right in
                if left.pluginID.rawValue != right.pluginID.rawValue {
                    return left.pluginID.rawValue < right.pluginID.rawValue
                }
                if left.command.id.rawValue != right.command.id.rawValue {
                    return left.command.id.rawValue < right.command.id.rawValue
                }
                return left.command.title < right.command.title
            }
        for item in sortedCommands {
            var byCommand = titlesByPluginAndCommand[item.pluginID, default: [:]]
            if byCommand[item.command.id] == nil {
                byCommand[item.command.id] = item.command.title
                titlesByPluginAndCommand[item.pluginID] = byCommand
            }
        }

        return titlesByPluginAndCommand
    }

    /// 候选条目收集（构建辅助）：菜单贡献驱动，相同（插件, 位置, 命令）
    /// 三元组去重；保留命令与标题缺失者按排除明细记录。
    private static func collectCandidates(
        manifests: [PluginManifest],
        titlesByPluginAndCommand: [PluginID: [CommandID: String]],
        reservedCommandIDs: Set<CommandID>
    ) -> (candidates: [Candidate], exclusions: [PluginMenuExclusion]) {
        // 候选条目收集：菜单贡献驱动；相同（插件, 位置, 命令）三元组去重。
        var exclusions: [PluginMenuExclusion] = []
        var seenTriples: Set<String> = []
        var candidates: [Candidate] = []
        for manifest in manifests {
            for menu in manifest.contributions.menus {
                let triple = manifest.id.rawValue + "\u{1}"
                    + menu.location + "\u{1}" + menu.command.rawValue
                guard seenTriples.insert(triple).inserted else { continue }
                if reservedCommandIDs.contains(menu.command) {
                    exclusions.append(PluginMenuExclusion(
                        pluginID: manifest.id,
                        commandID: menu.command,
                        location: menu.location,
                        reason: .reservedConflict
                    ))
                    continue
                }
                guard let title = titlesByPluginAndCommand[manifest.id]?[menu.command]
                else {
                    exclusions.append(PluginMenuExclusion(
                        pluginID: manifest.id,
                        commandID: menu.command,
                        location: menu.location,
                        reason: .commandMissing
                    ))
                    continue
                }
                candidates.append(Candidate(
                    pluginID: manifest.id,
                    commandID: menu.command,
                    location: menu.location,
                    title: title,
                    invalidReason: nil
                ))
            }
        }

        return (candidates, exclusions)
    }

    /// 候选裁决（构建辅助）：全局排序后依次作未激活、重复命令与快捷键
    /// 冲突裁决；裁决次序即快照胜出次序。
    private static func adjudicate(
        _ candidates: inout [Candidate],
        activatedPluginIDs: Set<PluginID>,
        keyEquivalents: [CommandID: PluginMenuKeyEquivalent]
    ) {
        // 全局排序（插件 ID, 命令 ID, 位置, 标题）：裁决次序与分区排序的
        // 共同基准，保证相同集合任意输入次序构建结果全等。
        candidates.sort { left, right in
            if left.pluginID.rawValue != right.pluginID.rawValue {
                return left.pluginID.rawValue < right.pluginID.rawValue
            }
            if left.commandID.rawValue != right.commandID.rawValue {
                return left.commandID.rawValue < right.commandID.rawValue
            }
            if left.location != right.location {
                return left.location < right.location
            }
            return left.title < right.title
        }

        // 未激活裁决：保留展示但禁用。
        for index in candidates.indices
        where !activatedPluginIDs.contains(candidates[index].pluginID) {
            candidates[index].invalidReason = .pluginNotActivated
        }

        // 重复命令裁决：同一命令 ID 仅首个可用（已激活）条目胜出；
        // 已因未激活禁用的条目保持原原因且不占胜出位。
        var commandWinnersSeen: Set<CommandID> = []
        for index in candidates.indices where candidates[index].invalidReason == nil {
            let commandID = candidates[index].commandID
            if commandWinnersSeen.contains(commandID) {
                candidates[index].invalidReason = .duplicateCommand
            } else {
                commandWinnersSeen.insert(commandID)
            }
        }

        // 快捷键冲突裁决：同一非空快捷键仅首个可用条目胜出。
        var shortcutWinnersSeen: Set<PluginMenuKeyEquivalent> = []
        for index in candidates.indices where candidates[index].invalidReason == nil {
            guard let keyEquivalent = keyEquivalents[candidates[index].commandID]
            else { continue }
            if shortcutWinnersSeen.contains(keyEquivalent) {
                candidates[index].invalidReason = .shortcutConflict
            } else {
                shortcutWinnersSeen.insert(keyEquivalent)
            }
        }
    }
}
