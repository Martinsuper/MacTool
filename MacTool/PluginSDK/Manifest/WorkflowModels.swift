//
// WorkflowModels.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 声明式工作流定义模型（docs/plugin-implementation-tasks.md T04、
// docs/plugin-development.md 第 3、9 节）：
// - workflowVersion = 1；声明式插件的工作流描述为有向无环节点图；
// - 节点引用已声明命令（CommandID），参数映射支持 "${node.<id>.output}"
//   形式的节点结果引用；
// - 工作流不含任何原生/外部自定义可执行代码入口；宿主按图调用统一路由；
// - 强类型模型：Sendable、Hashable、Codable；解码全部带 JSONPath 抛错。
//

import CoreTypes
import Foundation

/// 工作流版本常量：当前冻结规范为 1。
public enum WorkflowSpecVersion {
    /// 冻结的工作流 schema 版本。
    public static let v1 = 1
}

/// 工作流节点类型：宿主声明式执行器认识的节点种类。
public enum WorkflowNodeType:
    String, Sendable, Hashable, CaseIterable {
    /// 命令节点：以映射参数调用清单中已声明的命令。
    case command
}

/// 节点错误策略：失败时是否继续后续节点（默认中止）。
public enum WorkflowErrorPolicy:
    String, Sendable, Hashable, CaseIterable {
    /// 遇错中止整条工作流。
    case abort
    /// 记录失败并继续执行不依赖失败结果的节点。
    case `continue`
}

/// 工作流节点：ID、类型、命令引用、参数映射、依赖与策略。
public struct WorkflowNode: Sendable, Hashable {
    /// 节点 ID：工作流内唯一。
    public let id: String
    /// 节点类型。
    public let type: WorkflowNodeType
    /// 命令节点引用的命令 ID（command 类型必需）。
    public let command: CommandID?
    /// 参数映射：字面量 JSON 值或节点结果引用。
    public let params: [String: JSONValue]
    /// 依赖的节点 ID 列表。
    public let dependsOn: [String]
    /// 错误策略；缺省由执行器按 abort 处理。
    public let errorPolicy: WorkflowErrorPolicy?
    /// 节点超时（毫秒）；缺省由执行器默认期限处理。
    public let timeoutMs: Int?

    /// 节点 ID 的校验规则：非空可见 ASCII 令牌（空格与控制字符拒绝），
    /// 最长 128 字节。
    static func validateID(_ raw: String, path: JSONPath) throws {
        if raw.isEmpty {
            throw ManifestValidationIssue(
                path: path, code: .invalidIdentifier("节点 ID 为空"),
                message: "节点 ID 不能为空"
            )
        }
        if raw.utf8.count > 128 {
            throw ManifestValidationIssue(
                path: path, code: .invalidIdentifier("节点 ID 超过 128 字节"),
                message: "节点 ID 最长 128 字节"
            )
        }
        if let invalid = raw.first(where: { character in
            guard let ascii = character.asciiValue else { return true }
            return !(0x21...0x7E).contains(ascii)
        }) {
            throw ManifestValidationIssue(
                path: path,
                code: .invalidIdentifier("节点 ID 含非法字符 \(invalid)"),
                message: "节点 ID 只允许可见 ASCII 字符"
            )
        }
    }

    /// 由 JSONValue 解码；path 指向该节点对象。
    public init(json: JSONValue, path: JSONPath) throws {
        let idRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "id", path: path),
            path: path.appending(key: "id")
        )
        try Self.validateID(idRaw, path: path.appending(key: "id"))
        self.id = idRaw

        let typeRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "type", path: path),
            path: path.appending(key: "type")
        )
        guard let type = WorkflowNodeType(rawValue: typeRaw) else {
            throw ManifestValidationIssue(
                path: path.appending(key: "type"),
                code: .unknownNodeType(typeRaw),
                message: "未知节点类型 \(typeRaw)，已知类型："
                    + WorkflowNodeType.allCases.map(\.rawValue).joined(separator: ", ")
            )
        }
        self.type = type

        if let commandValue = ManifestJSON.optional(json, "command") {
            let commandRaw = try ManifestJSON.string(
                commandValue, path: path.appending(key: "command")
            )
            self.command = try ManifestJSON.namespacedID(
                commandRaw, role: CommandIDRole.self,
                path: path.appending(key: "command")
            )
        } else {
            self.command = nil
        }

        if let paramsValue = ManifestJSON.optional(json, "params") {
            self.params = try ManifestJSON.object(
                paramsValue, path: path.appending(key: "params")
            )
        } else {
            self.params = [:]
        }

        if let dependsValue = ManifestJSON.optional(json, "dependsOn") {
            self.dependsOn = try ManifestJSON.stringArray(
                dependsValue, path: path.appending(key: "dependsOn")
            )
        } else {
            self.dependsOn = []
        }

        if let policyValue = ManifestJSON.optional(json, "errorPolicy") {
            let policyRaw = try ManifestJSON.string(
                policyValue, path: path.appending(key: "errorPolicy")
            )
            guard let policy = WorkflowErrorPolicy(rawValue: policyRaw) else {
                throw ManifestValidationIssue(
                    path: path.appending(key: "errorPolicy"),
                    code: .invalidValue("errorPolicy 只允许 abort 或 continue"),
                    message: "未知错误策略 \(policyRaw)"
                )
            }
            self.errorPolicy = policy
        } else {
            self.errorPolicy = nil
        }

        if let timeoutValue = ManifestJSON.optional(json, "timeoutMs") {
            self.timeoutMs = try ManifestJSON.integer(
                timeoutValue, path: path.appending(key: "timeoutMs")
            )
        } else {
            self.timeoutMs = nil
        }
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "type": .string(type.rawValue)
        ]
        if let command { object["command"] = .string(command.rawValue) }
        if !params.isEmpty { object["params"] = .object(params) }
        if !dependsOn.isEmpty { object["dependsOn"] = .array(dependsOn.map { .string($0) }) }
        if let errorPolicy { object["errorPolicy"] = .string(errorPolicy.rawValue) }
        if let timeoutMs { object["timeoutMs"] = .number(.int(Int64(timeoutMs))) }
        return .object(object)
    }
}

/// 版本化声明式工作流定义（workflowVersion = 1）。
public struct WorkflowDefinition: Sendable, Hashable {
    /// 工作流 schema 版本；当前冻结值为 1。
    public let workflowVersion: Int
    /// 工作流 ID（命名空间格式）。
    public let id: String
    /// 工作流输入 schema（触发时的输入校验）。
    public let inputSchema: JSONSchema?
    /// 工作流输出 schema（最终结果校验）。
    public let outputSchema: JSONSchema?
    /// 有向无环节点图。
    public let nodes: [WorkflowNode]

    /// 由 JSONValue 解码；path 指向工作流根对象。
    public init(json: JSONValue, path: JSONPath) throws {
        let version = try ManifestJSON.integer(
            try ManifestJSON.require(json, "workflowVersion", path: path),
            path: path.appending(key: "workflowVersion")
        )
        guard version == WorkflowSpecVersion.v1 else {
            throw ManifestValidationIssue(
                path: path.appending(key: "workflowVersion"),
                code: .unsupportedWorkflowVersion(version),
                message: "不支持的工作流版本 \(version)，当前冻结版本为 "
                    + "\(WorkflowSpecVersion.v1)"
            )
        }
        self.workflowVersion = version

        let idRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "id", path: path),
            path: path.appending(key: "id")
        )
        self.id = try ManifestJSON.namespacedID(
            idRaw, role: PluginIDRole.self, path: path.appending(key: "id")
        ).rawValue

        if let input = ManifestJSON.optional(json, "inputSchema") {
            self.inputSchema = try Self.parseSchema(input, path: path.appending(key: "inputSchema"))
        } else {
            self.inputSchema = nil
        }
        if let output = ManifestJSON.optional(json, "outputSchema") {
            self.outputSchema = try Self.parseSchema(output, path: path.appending(key: "outputSchema"))
        } else {
            self.outputSchema = nil
        }

        let nodesJSON = try ManifestJSON.array(
            try ManifestJSON.require(json, "nodes", path: path),
            path: path.appending(key: "nodes")
        )
        var nodes: [WorkflowNode] = []
        for (index, nodeJSON) in nodesJSON.enumerated() {
            nodes.append(try WorkflowNode(
                json: nodeJSON,
                path: path.appending(key: "nodes").appending(index: index)
            ))
        }
        self.nodes = nodes
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "workflowVersion": .number(.int(Int64(workflowVersion))),
            "id": .string(id),
            "nodes": .array(nodes.map(\.jsonRepresentation))
        ]
        if let inputSchema { object["inputSchema"] = inputSchema.jsonRepresentation }
        if let outputSchema { object["outputSchema"] = outputSchema.jsonRepresentation }
        return .object(object)
    }

    private static func parseSchema(_ json: JSONValue, path: JSONPath) throws -> JSONSchema {
        do {
            return try JSONSchema.parse(json, path: path)
        } catch let failure as JSONSchemaParseFailure {
            throw ManifestValidationIssue(
                path: failure.path,
                code: .schemaFailure("\(failure)"),
                message: "Schema 子集校验失败：\(failure)"
            )
        }
    }
}

// MARK: - Codable（经 JSONValue 表示桥接）

extension WorkflowNode: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try WorkflowNode(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension WorkflowDefinition: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try WorkflowDefinition(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}
