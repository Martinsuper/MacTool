//
// ManifestValidator.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 插件清单校验器（docs/plugin-implementation-tasks.md T04）：
// 校验管线为三段——
//   1. StrictJSON 严格解析：拒绝重复键、非法 UTF-8、非有限数等；
//   2. 冻结清单 Schema（manifestVersion: 1）校验：未知必需字段与结构
//      缺失在 Schema 层即被拒绝并带 JSONPath 定位；
//   3. 强类型解码与语义校验：未知/不支持的 manifestVersion、插件内
//      CommandID/ProviderID/设置路由/菜单项冲突、无效跨字段引用
//      （激活 onCommand/onService、菜单命令、提供能力）、缺失必需入口
//      与包根路径约束；
// 全部问题以 ManifestValidationIssue 收集返回，绝不使用
// fatalError/precondition 处理插件输入。
//

import CoreTypes
import Foundation

/// 插件清单校验器。
public enum ManifestValidator {
    /// 校验清单 JSON 字节，返回全部问题；空数组即通过。
    public static func validateManifest(
        _ bytes: [UInt8], bounds: JSONDecodeBounds = .default
    ) -> [ManifestValidationIssue] {
        validate(with: { try StrictJSON.parse(bytes, bounds: bounds) })
    }

    /// 校验清单 JSON 文本，返回全部问题；空数组即通过。
    public static func validateManifest(
        _ text: String, bounds: JSONDecodeBounds = .default
    ) -> [ManifestValidationIssue] {
        validate(with: { try StrictJSON.parse(text, bounds: bounds) })
    }

    /// 校验已通过 StrictJSON 解析的清单 JSONValue。
    public static func validateManifest(json: JSONValue) -> [ManifestValidationIssue] {
        validate(with: { json })
    }

    /// 校验清单并连带校验其声明式工作流定义文件。
    /// `workflowFiles` 以包内相对路径为键，对应工作流 JSON 字节。
    public static func validateDeclarativeManifest(
        _ bytes: [UInt8],
        workflowFiles: [String: [UInt8]] = [:],
        bounds: JSONDecodeBounds = .default
    ) -> [ManifestValidationIssue] {
        var issues = validateManifest(bytes, bounds: bounds)
        guard let manifest = decodeManifest(
            with: { try StrictJSON.parse(bytes, bounds: bounds) }
        ) else {
            return issues
        }
        guard case .declarative(let execution) = manifest.execution else {
            return issues
        }
        if let inline = execution.workflowInline {
            issues.append(contentsOf: WorkflowValidator.validate(
                json: inline.jsonRepresentation,
                path: JSONPath([.key("execution"), .key("workflowInline")])
            ))
        }
        let declaredPaths = Set(manifest.contributions.workflows.map(\.path))
        for path in execution.workflowPath.map({ [$0] }) ?? [] {
            guard let bytes = workflowFiles[path] else {
                if !workflowFiles.isEmpty {
                    issues.append(ManifestValidationIssue(
                        path: JSONPath([.key("execution"), .key("workflowPath")]),
                        code: .missingField(path),
                        message: "缺少工作流定义文件 \(path) 的内容"
                    ))
                }
                continue
            }
            issues.append(contentsOf: WorkflowValidator.validate(bytes, bounds: bounds))
        }
        // 兜底校验清单声明但未与执行入口关联的工作流文件。
        for (path, bytes) in workflowFiles.sorted(by: { $0.key < $1.key })
        where declaredPaths.contains(path) {
            if execution.workflowPath != path {
                issues.append(contentsOf: WorkflowValidator.validate(bytes, bounds: bounds))
            }
        }
        return issues
    }

    // MARK: - 管线

    private static func decodeManifest(
        with parse: () throws -> JSONValue
    ) -> PluginManifest? {
        let json: JSONValue
        do {
            json = try parse()
        } catch {
            return nil
        }
        return try? PluginManifest(json: json, path: .root)
    }

    private static func validate(
        with parse: () throws -> JSONValue
    ) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        let json: JSONValue
        do {
            json = try parse()
        } catch let error as StrictJSONError {
            return [strictJSONIssue(error)]
        } catch {
            return [unknownFailure(error)]
        }
        issues.append(contentsOf: schemaIssues(json))
        guard issues.isEmpty else { return issues }
        let manifest: PluginManifest
        do {
            manifest = try PluginManifest(json: json, path: .root)
        } catch let issue as ManifestValidationIssue {
            issues.append(issue)
            return issues
        } catch {
            issues.append(unknownFailure(error))
            return issues
        }
        issues.append(contentsOf: semanticIssues(manifest))
        return issues
    }

    private static func strictJSONIssue(_ error: StrictJSONError) -> ManifestValidationIssue {
        let path: JSONPath
        switch error {
        case .duplicateKey(let keyPath), .unsafeInteger(let keyPath),
            .depthLimitExceeded(_, let keyPath), .stringLimitExceeded(_, let keyPath),
            .elementLimitExceeded(_, let keyPath):
            path = keyPath
        default:
            path = .root
        }
        return ManifestValidationIssue(
            path: path,
            code: .invalidJSON("\(error)"),
            message: "严格 JSON 解析失败：\(error)"
        )
    }

    private static func unknownFailure(_ error: Error) -> ManifestValidationIssue {
        ManifestValidationIssue(
            path: .root,
            code: .decodeFailure("\(error)"),
            message: "未预期的解码失败：\(error)"
        )
    }

    /// 冻结 Schema 校验段。
    private static func schemaIssues(_ json: JSONValue) -> [ManifestValidationIssue] {
        let schema: JSONSchema
        do {
            schema = try ManifestSchemas.manifestSchema()
        } catch {
            return [ManifestValidationIssue(
                path: .root,
                code: .schemaFailure("\(error)"),
                message: "冻结清单 Schema 构造失败：\(error)"
            )]
        }
        return schema.validate(json).map { failure in
            // additionalProperties 冲突在语义上就是"未知字段"，映射为专用类别。
            let code: ManifestValidationCode
            if case .additionalPropertyForbidden(let key) = failure.reason {
                code = .unknownField(key)
            } else {
                code = .schemaFailure("\(failure)")
            }
            return ManifestValidationIssue(
                path: failure.path,
                code: code,
                message: "冻结 Schema 校验失败：\(failure)"
            )
        }
    }

    // MARK: - 语义校验

    /// 语义校验：版本、冲突、引用、入口与路径。
    static func semanticIssues(_ manifest: PluginManifest) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        issues.append(contentsOf: versionIssues(manifest))
        issues.append(contentsOf: conflictIssues(manifest))
        issues.append(contentsOf: referenceIssues(manifest))
        issues.append(contentsOf: entrypointIssues(manifest))
        issues.append(contentsOf: workflowContributionIssues(manifest))
        return issues
    }

    private static func versionIssues(_ manifest: PluginManifest) -> [ManifestValidationIssue] {
        guard manifest.manifestVersion == ManifestSpecVersion.v1 else {
            return [ManifestValidationIssue(
                path: JSONPath([.key("manifestVersion")]),
                code: .unsupportedManifestVersion(manifest.manifestVersion),
                message: "不支持的 manifestVersion \(manifest.manifestVersion)，"
                    + "当前冻结版本为 \(ManifestSpecVersion.v1)"
            )]
        }
        return []
    }

    private static func conflictIssues(_ manifest: PluginManifest) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        var commandSeen: Set<String> = []
        var reported: Set<String> = []
        for (index, command) in manifest.contributions.commands.enumerated() {
            let path = JSONPath([.key("contributions"), .key("commands"), .index(index), .key("id")])
            if !commandSeen.insert(command.id.rawValue).inserted,
                reported.insert(command.id.rawValue).inserted {
                issues.append(ManifestValidationIssue(
                    path: path,
                    code: .idConflict("重复 commandID \(command.id.rawValue)"),
                    message: "commandID 重复：\(command.id.rawValue)"
                ))
            }
        }
        issues.append(contentsOf: providerConflicts(manifest))
        issues.append(contentsOf: routeConflicts(manifest))
        issues.append(contentsOf: menuConflicts(manifest))
        issues.append(contentsOf: extendedContributionConflicts(manifest))
        return issues
    }

    private static func extendedContributionConflicts(
        _ manifest: PluginManifest
    ) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        var seenHotkeyCommands: Set<String> = []
        for (index, hotkey) in manifest.contributions.hotkeys.enumerated()
        where !seenHotkeyCommands.insert(hotkey.command.rawValue).inserted {
            issues.append(ManifestValidationIssue(
                path: JSONPath([.key("contributions"), .key("hotkeys"), .index(index), .key("command")]),
                code: .idConflict("重复热键命令 \(hotkey.command.rawValue)"),
                message: "同一命令重复声明热键：\(hotkey.command.rawValue)"
            ))
        }
        var seenViewIDs: Set<String> = []
        for (index, view) in manifest.contributions.views.enumerated()
        where !seenViewIDs.insert(view.id).inserted {
            issues.append(ManifestValidationIssue(
                path: JSONPath([.key("contributions"), .key("views"), .index(index), .key("id")]),
                code: .idConflict("重复视图 ID \(view.id)"),
                message: "视图 ID 重复：\(view.id)"
            ))
        }
        var seenToolNames: Set<String> = []
        for (index, tool) in manifest.contributions.mcpTools.enumerated()
        where !seenToolNames.insert(tool.name).inserted {
            issues.append(ManifestValidationIssue(
                path: JSONPath([.key("contributions"), .key("mcpTools"), .index(index), .key("name")]),
                code: .idConflict("重复 MCP 工具名 \(tool.name)"),
                message: "MCP 工具名重复：\(tool.name)"
            ))
        }
        return issues
    }

    private static func providerConflicts(_ manifest: PluginManifest) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        var seenProviders: Set<String> = []
        var seenContracts: Set<String> = []
        for (index, providing) in manifest.provides.enumerated() {
            let path = JSONPath([.key("provides"), .index(index)])
            if !seenProviders.insert(providing.providerID.rawValue).inserted {
                issues.append(ManifestValidationIssue(
                    path: path.appending(key: "providerID"),
                    code: .idConflict("重复 providerID \(providing.providerID.rawValue)"),
                    message: "providerID 重复：\(providing.providerID.rawValue)"
                ))
            }
            if !seenContracts.insert(providing.contract.rawValue).inserted {
                issues.append(ManifestValidationIssue(
                    path: path.appending(key: "contract"),
                    code: .idConflict("重复契约声明 \(providing.contract.rawValue)"),
                    message: "服务契约重复声明：\(providing.contract.rawValue)"
                ))
            }
        }
        return issues
    }

    private static func routeConflicts(_ manifest: PluginManifest) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        var seenRoutes: Set<String> = []
        for (index, setting) in manifest.contributions.settings.enumerated()
        where !seenRoutes.insert(setting.route).inserted {
            issues.append(ManifestValidationIssue(
                path: JSONPath([
                    .key("contributions"), .key("settings"),
                    .index(index), .key("route")
                ]),
                code: .idConflict("重复设置路由 \(setting.route)"),
                message: "设置路由冲突：\(setting.route)"
            ))
        }
        return issues
    }

    private static func menuConflicts(_ manifest: PluginManifest) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        var seenMenus: Set<String> = []
        for (index, menu) in manifest.contributions.menus.enumerated() {
            let key = "\(menu.location)|\(menu.command.rawValue)"
            if !seenMenus.insert(key).inserted {
                issues.append(ManifestValidationIssue(
                    path: JSONPath([.key("contributions"), .key("menus"), .index(index)]),
                    code: .idConflict("重复菜单项 \(key)"),
                    message: "重复菜单项：位置 \(menu.location) 引用 \(menu.command.rawValue)"
                ))
            }
        }
        return issues
    }

    private static func referenceIssues(_ manifest: PluginManifest) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        let declaredCommands = Set(manifest.contributions.commands.map(\.id.rawValue))
        let declaredContracts = Set(
            manifest.provides.map(\.contract.rawValue)
                + manifest.requires.map(\.contract.rawValue)
        )
        let declaredCapabilities = Set(manifest.capabilities.map(\.id.rawValue))

        for (index, event) in manifest.activation.enumerated() {
            let path = JSONPath([.key("activation"), .index(index)])
            switch event {
            case .onCommand(let commandID) where !declaredCommands.contains(commandID.rawValue):
                issues.append(ManifestValidationIssue(
                    path: path,
                    code: .invalidReference("onCommand 引用未声明命令 \(commandID.rawValue)"),
                    message: "activation 引用未声明的命令 \(commandID.rawValue)"
                ))
            case .onService(let contractID) where !declaredContracts.contains(contractID.rawValue):
                issues.append(ManifestValidationIssue(
                    path: path,
                    code: .invalidReference("onService 引用未声明服务契约 \(contractID.rawValue)"),
                    message: "activation 引用未声明的服务契约 \(contractID.rawValue)"
                ))
            case .onCommand, .onService, .onStartup:
                continue
            }
        }

        for (index, menu) in manifest.contributions.menus.enumerated()
        where !declaredCommands.contains(menu.command.rawValue) {
            issues.append(ManifestValidationIssue(
                path: JSONPath([
                    .key("contributions"), .key("menus"),
                    .index(index), .key("command")
                ]),
                code: .invalidReference("菜单引用未声明命令 \(menu.command.rawValue)"),
                message: "菜单引用的命令必须在本清单 commands 中声明："
                    + "\(menu.command.rawValue)"
            ))
        }

        for (index, providing) in manifest.provides.enumerated() {
            for (offset, capability) in providing.capabilities.enumerated()
            where !declaredCapabilities.contains(capability.rawValue) {
                issues.append(ManifestValidationIssue(
                    path: JSONPath([
                        .key("provides"), .index(index),
                        .key("capabilities"), .index(offset)
                    ]),
                    code: .invalidReference("提供能力未声明 \(capability.rawValue)"),
                    message: "provides 引用了未在 capabilities 中声明的能力 "
                        + capability.rawValue
                ))
            }
        }
        issues.append(contentsOf: extendedReferenceIssues(manifest, declaredCommands: declaredCommands))
        return issues
    }

    private static func extendedReferenceIssues(
        _ manifest: PluginManifest, declaredCommands: Set<String>
    ) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        for (index, hotkey) in manifest.contributions.hotkeys.enumerated()
        where !declaredCommands.contains(hotkey.command.rawValue) {
            issues.append(ManifestValidationIssue(
                path: JSONPath([.key("contributions"), .key("hotkeys"), .index(index), .key("command")]),
                code: .invalidReference("热键引用未声明命令 \(hotkey.command.rawValue)"),
                message: "热键引用的命令必须在本清单 commands 中声明：\(hotkey.command.rawValue)"
            ))
        }
        for (index, view) in manifest.contributions.views.enumerated() {
            if !declaredCommands.contains(view.command.rawValue) {
                issues.append(ManifestValidationIssue(
                    path: JSONPath([.key("contributions"), .key("views"), .index(index), .key("command")]),
                    code: .invalidReference("视图引用未声明命令 \(view.command.rawValue)"),
                    message: "视图引用的命令必须在本清单 commands 中声明：\(view.command.rawValue)"
                ))
            }
            if view.kind == .webview {
                if view.entry == nil {
                    issues.append(ManifestValidationIssue(
                        path: JSONPath([.key("contributions"), .key("views"), .index(index)]),
                        code: .missingField("entry"),
                        message: "webview 类型视图必须声明 entry"
                    ))
                }
                if case .extensionHost(let ext) = manifest.execution, ext.webviewRoot == nil {
                    issues.append(ManifestValidationIssue(
                        path: JSONPath([.key("execution")]),
                        code: .missingField("webviewRoot"),
                        message: "声明 webview 视图时 extensionHost 必须声明 webviewRoot"
                    ))
                }
            }
        }
        for (index, tool) in manifest.contributions.mcpTools.enumerated()
        where !declaredCommands.contains(tool.command.rawValue) {
            issues.append(ManifestValidationIssue(
                path: JSONPath([.key("contributions"), .key("mcpTools"), .index(index), .key("command")]),
                code: .invalidReference("MCP 工具引用未声明命令 \(tool.command.rawValue)"),
                message: "MCP 工具引用的命令必须在本清单 commands 中声明：\(tool.command.rawValue)"
            ))
        }
        return issues
    }

    private static func entrypointIssues(_ manifest: PluginManifest) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        switch manifest.execution {
        case .inProcess, .process, .extensionHost:
            break
        case .declarative(let execution):
            if let workflowPath = execution.workflowPath {
                let declared = manifest.contributions.workflows.map(\.path)
                if !declared.isEmpty && !declared.contains(workflowPath) {
                    issues.append(ManifestValidationIssue(
                        path: JSONPath([.key("execution"), .key("workflowPath")]),
                        code: .invalidReference("declarative workflowPath 未在 contributions.workflows 声明"),
                        message: "declarative 工作流路径必须在 contributions.workflows 中声明："
                            + workflowPath
                    ))
                }
            }
        }
        return issues
    }

    private static func workflowContributionIssues(
        _ manifest: PluginManifest
    ) -> [ManifestValidationIssue] {
        var issues: [ManifestValidationIssue] = []
        var seenPaths: Set<String> = []
        for (index, workflow) in manifest.contributions.workflows.enumerated()
        where !seenPaths.insert(workflow.path).inserted {
            issues.append(ManifestValidationIssue(
                path: JSONPath([
                    .key("contributions"), .key("workflows"),
                    .index(index), .key("path")
                ]),
                code: .idConflict("重复工作流声明 \(workflow.path)"),
                message: "工作流文件路径重复声明：\(workflow.path)"
            ))
        }
        return issues
    }
}
