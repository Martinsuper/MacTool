//
// StaticContributionIndex.swift
// MacTool 插件平台 · PluginKernel 模块 · Catalog
//
// 静态贡献索引（T08，docs/plugin-implementation-tasks.md T08、
// docs/plugin-architecture.md 第 4 节）：
// - 只索引已通过校验的清单描述（CommandContribution/MenuContribution/
//   SettingsContribution/WorkflowContribution/ServiceProviding/
//   ServiceRequirement/ActivationEvent），不持有任何运行实例或处理器；
// - 跨插件全局唯一性：CommandID、设置路由（SettingsRoute 原始字符串）、
//   ProviderID 在全部插件间必须唯一；同一插件内的重复声明同样拒绝；
// - 原子插入：先完成全部冲突校验，再一次性写入；校验失败不改变索引
//   （本类型为值类型，调用方副本丢弃即可原子回滚）。
//

import Foundation
import PluginSDK

// MARK: - 带归属的索引条目

/// 命令索引条目：命令宣言 + 归属插件。
public struct IndexedCommandContribution: Sendable, Hashable {
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 命令宣言。
    public let contribution: CommandContribution

    public init(pluginID: PluginID, contribution: CommandContribution) {
        self.pluginID = pluginID
        self.contribution = contribution
    }

    /// 命令 ID（转发贡献字段）。
    public var commandID: CommandID { contribution.id }
}

/// 菜单索引条目：菜单贡献 + 归属插件。
public struct IndexedMenuContribution: Sendable, Hashable {
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 菜单贡献。
    public let contribution: MenuContribution

    public init(pluginID: PluginID, contribution: MenuContribution) {
        self.pluginID = pluginID
        self.contribution = contribution
    }
}

/// 设置索引条目：设置贡献 + 归属插件。
public struct IndexedSettingsContribution: Sendable, Hashable {
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 设置贡献。
    public let contribution: SettingsContribution

    public init(pluginID: PluginID, contribution: SettingsContribution) {
        self.pluginID = pluginID
        self.contribution = contribution
    }

    /// 设置路由原始字符串（已通过命名空间格式校验）。
    public var route: String { contribution.route }

    /// 类型化设置路由；清单路由恒合法，此处失败返回 nil。
    public var settingsRoute: SettingsRoute? {
        try? SettingsRoute(contribution.route)
    }
}

/// 工作流索引条目：工作流贡献 + 归属插件。
public struct IndexedWorkflowContribution: Sendable, Hashable {
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 工作流贡献。
    public let contribution: WorkflowContribution

    public init(pluginID: PluginID, contribution: WorkflowContribution) {
        self.pluginID = pluginID
        self.contribution = contribution
    }
}

/// 服务提供索引条目：服务提供声明 + 归属插件。
public struct IndexedServiceProviding: Sendable, Hashable {
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 服务提供声明。
    public let contribution: ServiceProviding

    public init(pluginID: PluginID, contribution: ServiceProviding) {
        self.pluginID = pluginID
        self.contribution = contribution
    }

    /// Provider ID（转发贡献字段）。
    public var providerID: ProviderID { contribution.providerID }

    /// 服务契约 ID（转发贡献字段）。
    public var contractID: ServiceContractID { contribution.contract }
}

/// 服务依赖索引条目：服务依赖声明 + 声明依赖的插件。
public struct IndexedServiceRequirement: Sendable, Hashable {
    /// 声明依赖的插件 ID。
    public let pluginID: PluginID
    /// 服务依赖声明。
    public let requirement: ServiceRequirement

    public init(pluginID: PluginID, requirement: ServiceRequirement) {
        self.pluginID = pluginID
        self.requirement = requirement
    }
}

/// 激活事件索引条目：激活触发器 + 归属插件。
public struct IndexedActivationEvent: Sendable, Hashable {
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 激活事件。
    public let event: ActivationEvent

    public init(pluginID: PluginID, event: ActivationEvent) {
        self.pluginID = pluginID
        self.event = event
    }
}

// MARK: - 静态贡献索引

/// 跨插件静态贡献索引（值类型，Sendable）。
/// 查询结果顺序确定：按插件 ID、再按条目键排序；按插件查询时保留
/// 清单声明顺序。索引只描述声明，不创建运行实例。
public struct StaticContributionIndex: Sendable {
    /// 单个插件的全部静态条目（保持清单声明顺序）。
    private struct PluginStaticEntries: Sendable {
        var commands: [IndexedCommandContribution] = []
        var menus: [IndexedMenuContribution] = []
        var settings: [IndexedSettingsContribution] = []
        var workflows: [IndexedWorkflowContribution] = []
        var serviceProvidings: [IndexedServiceProviding] = []
        var serviceRequirements: [IndexedServiceRequirement] = []
        var activationEvents: [IndexedActivationEvent] = []
    }

    private var entriesByPlugin: [PluginID: PluginStaticEntries] = [:]

    /// 空索引。
    public init() {}

    /// 索引中是否没有任何插件条目。
    public var isEmpty: Bool { entriesByPlugin.isEmpty }

    /// 已索引插件 ID（按原始字符串排序）。
    public var pluginIDs: [PluginID] {
        entriesByPlugin.keys.sorted { $0.rawValue < $1.rawValue }
    }

    // MARK: 原子插入与移除（模块内部，供 PluginCatalog 使用）

    /// 插入一份清单的全部静态贡献，原子生效：
    /// 先校验 CommandID、设置路由、ProviderID 的插件内与跨插件冲突，
    /// 任一冲突即抛 `PluginError`（kind: invalidState）且不写入任何条目。
    mutating func insert(manifest: PluginManifest) throws {
        let pluginID = manifest.id
        guard entriesByPlugin[pluginID] == nil else {
            throw PluginError.invalidState(
                "PluginID 重复加入索引：\(pluginID.rawValue)"
            )
        }
        try validateCommandConflicts(manifest)
        try validateSettingsConflicts(manifest)
        try validateProviderConflicts(manifest)

        var entries = PluginStaticEntries()
        entries.commands = manifest.contributions.commands.map {
            IndexedCommandContribution(pluginID: pluginID, contribution: $0)
        }
        entries.menus = manifest.contributions.menus.map {
            IndexedMenuContribution(pluginID: pluginID, contribution: $0)
        }
        entries.settings = manifest.contributions.settings.map {
            IndexedSettingsContribution(pluginID: pluginID, contribution: $0)
        }
        entries.workflows = manifest.contributions.workflows.map {
            IndexedWorkflowContribution(pluginID: pluginID, contribution: $0)
        }
        entries.serviceProvidings = manifest.provides.map {
            IndexedServiceProviding(pluginID: pluginID, contribution: $0)
        }
        entries.serviceRequirements = manifest.requires.map {
            IndexedServiceRequirement(pluginID: pluginID, requirement: $0)
        }
        entries.activationEvents = manifest.activation.map {
            IndexedActivationEvent(pluginID: pluginID, event: $0)
        }
        entriesByPlugin[pluginID] = entries
    }

    /// 返回移除指定插件全部条目后的索引副本（值语义，不改原索引）。
    func removing(pluginID: PluginID) -> StaticContributionIndex {
        var copy = self
        copy.entriesByPlugin.removeValue(forKey: pluginID)
        return copy
    }

    private func validateCommandConflicts(_ manifest: PluginManifest) throws {
        var seen = Set<CommandID>()
        for command in manifest.contributions.commands {
            guard seen.insert(command.id).inserted else {
                throw Self.conflictError(
                    "清单内 CommandID 重复：\(command.id.rawValue)",
                    details: [
                        "pluginID": .string(manifest.id.rawValue),
                        "commandID": .string(command.id.rawValue)
                    ]
                )
            }
            if let owner = ownerOfCommand(command.id) {
                throw Self.conflictError(
                    "CommandID 跨插件冲突：\(command.id.rawValue) 已由 "
                        + "\(owner.rawValue) 声明",
                    details: [
                        "pluginID": .string(manifest.id.rawValue),
                        "ownerPluginID": .string(owner.rawValue),
                        "commandID": .string(command.id.rawValue)
                    ]
                )
            }
        }
    }

    private func validateSettingsConflicts(_ manifest: PluginManifest) throws {
        var seen = Set<String>()
        for setting in manifest.contributions.settings {
            guard seen.insert(setting.route).inserted else {
                throw Self.conflictError(
                    "清单内设置路由重复：\(setting.route)",
                    details: [
                        "pluginID": .string(manifest.id.rawValue),
                        "route": .string(setting.route)
                    ]
                )
            }
            if let owner = ownerOfSettingsRoute(setting.route) {
                throw Self.conflictError(
                    "设置路由跨插件冲突：\(setting.route) 已由 "
                        + "\(owner.rawValue) 声明",
                    details: [
                        "pluginID": .string(manifest.id.rawValue),
                        "ownerPluginID": .string(owner.rawValue),
                        "route": .string(setting.route)
                    ]
                )
            }
        }
    }

    private func validateProviderConflicts(_ manifest: PluginManifest) throws {
        var seen = Set<ProviderID>()
        for providing in manifest.provides {
            guard seen.insert(providing.providerID).inserted else {
                throw Self.conflictError(
                    "清单内 ProviderID 重复：\(providing.providerID.rawValue)",
                    details: [
                        "pluginID": .string(manifest.id.rawValue),
                        "providerID": .string(providing.providerID.rawValue)
                    ]
                )
            }
            if let owner = ownerOfProvider(providing.providerID) {
                throw Self.conflictError(
                    "ProviderID 跨插件冲突：\(providing.providerID.rawValue) 已由 "
                        + "\(owner.rawValue) 声明",
                    details: [
                        "pluginID": .string(manifest.id.rawValue),
                        "ownerPluginID": .string(owner.rawValue),
                        "providerID": .string(providing.providerID.rawValue)
                    ]
                )
            }
        }
    }

    private static func conflictError(
        _ message: String, details: [String: JSONValue]
    ) -> PluginError {
        PluginError(kind: .invalidState, message: message, details: .object(details))
    }

    private func ownerOfCommand(_ commandID: CommandID) -> PluginID? {
        for (pluginID, entries) in entriesByPlugin
        where entries.commands.contains(where: { $0.commandID == commandID }) {
            return pluginID
        }
        return nil
    }

    private func ownerOfSettingsRoute(_ route: String) -> PluginID? {
        for (pluginID, entries) in entriesByPlugin
        where entries.settings.contains(where: { $0.route == route }) {
            return pluginID
        }
        return nil
    }

    private func ownerOfProvider(_ providerID: ProviderID) -> PluginID? {
        for (pluginID, entries) in entriesByPlugin
        where entries.serviceProvidings.contains(where: { $0.providerID == providerID }) {
            return pluginID
        }
        return nil
    }

    private func flattened<T>(
        _ extract: (PluginStaticEntries) -> [T],
        sortKey: (T) -> String
    ) -> [T] {
        var result: [T] = []
        for pluginID in pluginIDs {
            guard let entries = entriesByPlugin[pluginID] else { continue }
            result.append(contentsOf: extract(entries))
        }
        return result.sorted { sortKey($0) < sortKey($1) }
    }

    // MARK: 命令查询

    /// 按命令 ID 查询全局命令条目（含归属插件）。
    public func command(for commandID: CommandID) -> IndexedCommandContribution? {
        for entries in entriesByPlugin.values {
            if let found = entries.commands.first(where: { $0.commandID == commandID }) {
                return found
            }
        }
        return nil
    }

    /// 指定插件声明的全部命令（清单声明顺序）。
    public func commands(for pluginID: PluginID) -> [IndexedCommandContribution] {
        entriesByPlugin[pluginID]?.commands ?? []
    }

    /// 全部命令条目（按命令 ID 排序）。
    public var allCommands: [IndexedCommandContribution] {
        flattened({ $0.commands }, sortKey: { $0.commandID.rawValue })
    }

    // MARK: 菜单查询

    /// 指定插件声明的全部菜单贡献（清单声明顺序）。
    public func menus(for pluginID: PluginID) -> [IndexedMenuContribution] {
        entriesByPlugin[pluginID]?.menus ?? []
    }

    /// 全部菜单条目（按归属插件、位置排序）。
    public var allMenus: [IndexedMenuContribution] {
        flattened({ $0.menus }, sortKey: { "\($0.pluginID.rawValue)|\($0.contribution.location)" })
    }

    /// 引用指定命令的全部菜单条目。
    public func menus(forCommand commandID: CommandID) -> [IndexedMenuContribution] {
        allMenus.filter { $0.contribution.command == commandID }
    }

    // MARK: 设置查询

    /// 指定插件声明的全部设置贡献（清单声明顺序）。
    public func settings(for pluginID: PluginID) -> [IndexedSettingsContribution] {
        entriesByPlugin[pluginID]?.settings ?? []
    }

    /// 按类型化设置路由查询全局设置条目（含归属插件）。
    public func settings(for route: SettingsRoute) -> IndexedSettingsContribution? {
        for entries in entriesByPlugin.values {
            if let found = entries.settings.first(where: { $0.route == route.rawValue }) {
                return found
            }
        }
        return nil
    }

    /// 全部设置条目（按路由排序）。
    public var allSettings: [IndexedSettingsContribution] {
        flattened({ $0.settings }, sortKey: { $0.route })
    }

    // MARK: 工作流查询

    /// 指定插件声明的全部工作流贡献（清单声明顺序）。
    public func workflows(for pluginID: PluginID) -> [IndexedWorkflowContribution] {
        entriesByPlugin[pluginID]?.workflows ?? []
    }

    /// 全部工作流条目（按路径排序）。
    public var allWorkflows: [IndexedWorkflowContribution] {
        flattened({ $0.workflows }, sortKey: { $0.contribution.path })
    }

    // MARK: 服务提供查询

    /// 按 ProviderID 查询全局服务提供条目（含归属插件）。
    public func serviceProviding(
        for providerID: ProviderID
    ) -> IndexedServiceProviding? {
        for entries in entriesByPlugin.values {
            if let found = entries.serviceProvidings
                .first(where: { $0.providerID == providerID }) {
                return found
            }
        }
        return nil
    }

    /// 指定插件声明的全部服务提供（清单声明顺序）。
    public func serviceProvidings(
        for pluginID: PluginID
    ) -> [IndexedServiceProviding] {
        entriesByPlugin[pluginID]?.serviceProvidings ?? []
    }

    /// 全部服务提供条目（按 ProviderID 排序）。
    public var allServiceProvidings: [IndexedServiceProviding] {
        flattened({ $0.serviceProvidings }, sortKey: { $0.providerID.rawValue })
    }

    // MARK: 服务依赖查询

    /// 指定插件声明的全部服务依赖（清单声明顺序）。
    public func serviceRequirements(
        for pluginID: PluginID
    ) -> [IndexedServiceRequirement] {
        entriesByPlugin[pluginID]?.serviceRequirements ?? []
    }

    /// 全部服务依赖条目（按归属插件、契约 ID 排序）。
    public var allServiceRequirements: [IndexedServiceRequirement] {
        flattened({ $0.serviceRequirements }, sortKey: {
            "\($0.pluginID.rawValue)|\($0.requirement.contract.rawValue)"
        })
    }

    // MARK: 激活触发器查询

    /// 指定插件声明的全部激活事件（清单声明顺序）。
    public func activationEvents(for pluginID: PluginID) -> [IndexedActivationEvent] {
        entriesByPlugin[pluginID]?.activationEvents ?? []
    }

    /// 全部激活事件条目（按归属插件排序，同插件段内保留声明顺序辅助排序键）。
    public var allActivationEvents: [IndexedActivationEvent] {
        var result: [IndexedActivationEvent] = []
        for pluginID in pluginIDs {
            result.append(contentsOf: entriesByPlugin[pluginID]?.activationEvents ?? [])
        }
        return result
    }

    /// 以指定命令为触发器的全部激活事件条目。
    public func activationEvents(
        forCommand commandID: CommandID
    ) -> [IndexedActivationEvent] {
        allActivationEvents.filter {
            if case .onCommand(let id) = $0.event { return id == commandID }
            return false
        }
    }

    /// 以指定服务契约为触发器的全部激活事件条目。
    public func activationEvents(
        forContract contractID: ServiceContractID
    ) -> [IndexedActivationEvent] {
        allActivationEvents.filter {
            if case .onService(let id) = $0.event { return id == contractID }
            return false
        }
    }
}
