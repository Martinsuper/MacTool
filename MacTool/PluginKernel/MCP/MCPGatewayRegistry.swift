//
// MCPGatewayRegistry.swift
// MacTool 插件平台 · PluginKernel 模块 · MCP
//
// 统一 MCP 网关注册表（docs/unified-ts-plugin-platform-design.md 第 6 节）：
// - 依据 PluginCatalog 与注入的启用判定，汇总所有已启用插件的
//   contributions.mcpTools（目录清单按 PluginID 排序、插件内保持声明
//   顺序，结果确定性稳定）；
// - 跨插件工具名冲突先到保留：排序在先的插件条目胜出，后到条目不进
//   tools/list 且不静默覆盖，逐条记入 conflicts 诊断表供宿主展示；
// - resolveTool 按名解析出 (pluginID, commandID, inputSchema)，调用前
//   可用 validateInput 校验参数完全符合该工具的 inputSchema（受限
//   JSON Schema 子集，与命令输入校验同口径，绝不改写输入）。
//
// 本文件仅依赖 Foundation 与 PluginSDK（经其转出 CoreTypes），不引入
// AppKit/SwiftUI/ExtensionTransport；注册表只读目录快照，无内部可变
// 状态，任意执行域可安全同步查询。
//

import Foundation
import PluginSDK

// MARK: - MCP 工具条目与冲突诊断

/// 网关工具条目：一条已启用插件的 MCP 工具声明（含归属插件）。
public struct MCPToolEntry: Sendable, Equatable {
    /// 工具名（插件内声明，网关内唯一）。
    public let name: String
    /// 工具说明。
    public let description: String
    /// 归属插件 ID。
    public let pluginID: PluginID
    /// 路由到的命令 ID（同清单已声明命令）。
    public let commandID: CommandID
    /// 输入 JSON Schema（受限子集）。
    public let inputSchema: JSONSchema

    public init(
        name: String,
        description: String,
        pluginID: PluginID,
        commandID: CommandID,
        inputSchema: JSONSchema
    ) {
        self.name = name
        self.description = description
        self.pluginID = pluginID
        self.commandID = commandID
        self.inputSchema = inputSchema
    }
}

/// 工具名冲突诊断：后到条目被拒绝（不覆盖先到条目），信息完整保留。
public struct MCPToolConflict: Sendable, Equatable {
    /// 冲突的工具名。
    public let toolName: String
    /// 胜出条目的归属插件（先到保留）。
    public let keptPluginID: PluginID
    /// 胜出条目的命令 ID。
    public let keptCommandID: CommandID
    /// 被拒绝条目的归属插件。
    public let conflictingPluginID: PluginID
    /// 被拒绝条目的命令 ID。
    public let conflictingCommandID: CommandID

    public init(
        toolName: String,
        keptPluginID: PluginID,
        keptCommandID: CommandID,
        conflictingPluginID: PluginID,
        conflictingCommandID: CommandID
    ) {
        self.toolName = toolName
        self.keptPluginID = keptPluginID
        self.keptCommandID = keptCommandID
        self.conflictingPluginID = conflictingPluginID
        self.conflictingCommandID = conflictingCommandID
    }
}

/// 网关注册表错误：类别稳定，载荷仅含工具名与校验定位（无参数正文）。
public enum MCPGatewayError: Error, Sendable, Equatable, CustomStringConvertible {
    /// 工具名不存在于已启用插件集合。
    case toolNotFound(String)
    /// 参数不符合工具的 inputSchema（载荷为失败定位文案列表）。
    case inputValidationFailed(toolName: String, failures: [String])

    public var description: String {
        switch self {
        case .toolNotFound(let name):
            return "MCP 工具不存在：\(name)"
        case .inputValidationFailed(let toolName, let failures):
            return "MCP 工具 \(toolName) 参数校验失败：\(failures.joined(separator: "；"))"
        }
    }
}

// MARK: - 注册表

/// MCP 网关注册表：从 PluginCatalog 实时汇总已启用插件的 MCP 工具，
/// 同名冲突先到保留并记录诊断，绝不静默覆盖。
public struct MCPGatewayRegistry: Sendable {
    /// 插件描述目录（清单来源）。
    public let catalog: PluginCatalog
    /// 启用判定（由宿主注入，按 PluginID 查询启用意图）。
    public let isPluginEnabled: @Sendable (PluginID) -> Bool

    public init(
        catalog: PluginCatalog,
        isPluginEnabled: @escaping @Sendable (PluginID) -> Bool
    ) {
        self.catalog = catalog
        self.isPluginEnabled = isPluginEnabled
    }

    /// 一次汇总的完整结果：保留工具与冲突诊断（内部单次扫描共用）。
    private struct Summary {
        var tools: [MCPToolEntry] = []
        var conflicts: [MCPToolConflict] = []
    }

    /// 汇总全部已启用插件的 MCP 工具（确定性顺序；冲突后到条目被排除）。
    public func listTools() -> [MCPToolEntry] {
        summarize().tools
    }

    /// 跨插件（或同插件内）工具名冲突诊断表（按扫描顺序）。
    public var conflicts: [MCPToolConflict] {
        summarize().conflicts
    }

    /// 按工具名解析胜出条目；未找到返回 nil。
    public func resolveTool(
        name: String
    ) -> (pluginID: PluginID, commandID: CommandID, inputSchema: JSONSchema)? {
        guard let entry = summarize().tools.first(where: { $0.name == name }) else {
            return nil
        }
        return (pluginID: entry.pluginID, commandID: entry.commandID, inputSchema: entry.inputSchema)
    }

    /// 查询胜出条目的完整信息（含说明）；未找到返回 nil。
    public func entry(forTool name: String) -> MCPToolEntry? {
        summarize().tools.first(where: { $0.name == name })
    }

    /// 校验参数是否符合指定工具的 inputSchema；工具不存在或任一子项
    /// 不符合均抛 MCPGatewayError（不改写输入、不注入缺省值）。
    public func validateInput(_ input: JSONValue, forTool name: String) throws {
        guard let entry = entry(forTool: name) else {
            throw MCPGatewayError.toolNotFound(name)
        }
        try validateInput(input, against: entry)
    }

    /// 校验参数是否符合给定条目的 inputSchema。
    public func validateInput(_ input: JSONValue, against entry: MCPToolEntry) throws {
        let failures = entry.inputSchema.validate(input)
        guard failures.isEmpty else {
            throw MCPGatewayError.inputValidationFailed(
                toolName: entry.name,
                failures: failures.map(\.description)
            )
        }
    }

    /// 单次扫描：目录清单已按 PluginID 排序；逐个启用插件按声明顺序
    /// 摄入 mcpTools，同名后到者记入冲突诊断并排除（绝不覆盖）。
    private func summarize() -> Summary {
        var summary = Summary()
        var keptByName: [String: MCPToolEntry] = [:]
        for manifest in catalog.allManifests where isPluginEnabled(manifest.id) {
            for tool in manifest.contributions.mcpTools {
                let entry = MCPToolEntry(
                    name: tool.name,
                    description: tool.description,
                    pluginID: manifest.id,
                    commandID: tool.command,
                    inputSchema: tool.inputSchema
                )
                if let kept = keptByName[tool.name] {
                    summary.conflicts.append(MCPToolConflict(
                        toolName: tool.name,
                        keptPluginID: kept.pluginID,
                        keptCommandID: kept.commandID,
                        conflictingPluginID: manifest.id,
                        conflictingCommandID: tool.command
                    ))
                } else {
                    keptByName[tool.name] = entry
                    summary.tools.append(entry)
                }
            }
        }
        return summary
    }
}
