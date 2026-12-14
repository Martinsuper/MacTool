//
// ManifestSchemas.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 冻结的清单与工作流 JSON Schema（manifestVersion: 1 / workflowVersion: 1）：
// - 使用 CoreTypes 的受限 JSON Schema 2020-12 子集表达；
// - 未知字段一律拒绝（additionalProperties: false）——未知必需字段在
//   Schema 层即被拒绝并带 JSONPath 定位；
// - 格式类规则（语义版本、ID、路径、枚举交叉约束等）由强类型解码与
//   语义校验承担，Schema 只负责结构与类型；
// - Schema 为不可变冻结常量：校验入口先过 StrictJSON，再过本 Schema，
//   最后执行语义校验（docs/plugin-implementation-tasks.md T04）。
//

import CoreTypes
import Foundation

/// 清单与工作流的冻结 Schema 常量。
public enum ManifestSchemas {
    /// 清单冻结 Schema（manifestVersion: 1）。
    public static func manifestSchema() throws -> JSONSchema {
        try JSONSchema.parse(ManifestSchemaJSON.root)
    }

    /// 工作流冻结 Schema（workflowVersion: 1）。
    public static func workflowSchema() throws -> JSONSchema {
        try JSONSchema.parse(WorkflowSchemaJSON.root)
    }
}

// MARK: - Schema JSON 构建辅助

/// 紧凑构建受限 Schema 的 JSONValue 字面量。
private enum SchemaBuilder {
    /// 由键值对数组构建 JSON 对象。
    static func object(_ fields: [(String, JSONValue)]) -> JSONValue {
        .object(Dictionary(uniqueKeysWithValues: fields))
    }

    static func array(_ items: [JSONValue]) -> JSONValue {
        .array(items)
    }

    static func string(_ value: String) -> JSONValue {
        .string(value)
    }

    static func int(_ value: Int) -> JSONValue {
        .number(.int(Int64(value)))
    }

    static func bool(_ value: Bool) -> JSONValue {
        .bool(value)
    }

    /// 对象类型 schema。
    static func objectSchema(
        required keys: [String] = [],
        properties: [(String, JSONValue)] = [],
        additionalProperties: Bool = false
    ) -> JSONValue {
        var fields: [(String, JSONValue)] = [("type", string("object"))]
        if !keys.isEmpty {
            fields.append(("required", array(keys.map { string($0) })))
        }
        if !properties.isEmpty {
            fields.append(("properties", object(properties)))
        }
        fields.append(("additionalProperties", bool(additionalProperties)))
        return object(fields)
    }

    /// 字符串类型 schema。
    static func stringSchema(minLength: Int = 1, maxLength: Int) -> JSONValue {
        object([
            ("type", string("string")),
            ("minLength", int(minLength)),
            ("maxLength", int(maxLength))
        ])
    }

    /// 整数类型 schema。
    static func integerSchema(minimum: Int) -> JSONValue {
        object([("type", string("integer")), ("minimum", int(minimum))])
    }

    /// 枚举字符串 schema。
    static func enumSchema(_ values: [String]) -> JSONValue {
        object([
            ("type", string("string")),
            ("enum", array(values.map { string($0) }))
        ])
    }

    /// 有上限的数组 schema。
    static func arrayOf(_ items: JSONValue, maxItems: Int = 128) -> JSONValue {
        object([
            ("type", string("array")),
            ("items", items),
            ("maxItems", int(maxItems))
        ])
    }
}

// MARK: - 清单 Schema 字面量

private enum ManifestSchemaJSON {
    static let root: JSONValue = SchemaBuilder.objectSchema(
        required: ["manifestVersion", "id", "name", "version", "hostAPI", "execution"],
        properties: [
            ("manifestVersion", SchemaBuilder.integerSchema(minimum: 1)),
            ("id", SchemaBuilder.stringSchema(maxLength: 128)),
            ("name", SchemaBuilder.stringSchema(maxLength: 64)),
            ("version", SchemaBuilder.stringSchema(maxLength: 64)),
            ("hostAPI", SchemaBuilder.stringSchema(maxLength: 256)),
            ("execution", execution),
            ("platform", platform),
            ("activation", SchemaBuilder.arrayOf(SchemaBuilder.stringSchema(maxLength: 200), maxItems: 64)),
            ("capabilities", SchemaBuilder.arrayOf(capability)),
            ("requires", SchemaBuilder.arrayOf(requirement)),
            ("provides", SchemaBuilder.arrayOf(providing)),
            ("contributions", contributions)
        ]
    )

    static let execution: JSONValue = SchemaBuilder.objectSchema(
        required: ["mode"],
        properties: [
            ("mode", SchemaBuilder.enumSchema(["inProcess", "process", "declarative", "extensionHost"])),
            ("module", SchemaBuilder.stringSchema(maxLength: 128)),
            ("entrySymbol", SchemaBuilder.stringSchema(maxLength: 256)),
            ("protocolVersion", SchemaBuilder.integerSchema(minimum: 1)),
            // 入口映射键为平台/架构标识；值类型与路径约束由语义校验承担。
            ("entrypoints", SchemaBuilder.objectSchema(additionalProperties: true)),
            ("workflowPath", SchemaBuilder.stringSchema(maxLength: 512)),
            ("workflowInline", SchemaBuilder.objectSchema(additionalProperties: true)),
            ("entry", SchemaBuilder.stringSchema(maxLength: 512)),
            ("webviewRoot", SchemaBuilder.stringSchema(maxLength: 512))
        ]
    )

    static let platform: JSONValue = SchemaBuilder.objectSchema(
        required: ["os"],
        properties: [
            ("os", SchemaBuilder.stringSchema(maxLength: 32)),
            ("minimumVersion", SchemaBuilder.stringSchema(maxLength: 32))
        ]
    )

    static let capability: JSONValue = SchemaBuilder.objectSchema(
        required: ["id", "purpose"],
        properties: [
            ("id", SchemaBuilder.stringSchema(maxLength: 128)),
            ("purpose", SchemaBuilder.stringSchema(maxLength: 256)),
            (
                "destinations",
                SchemaBuilder.arrayOf(SchemaBuilder.stringSchema(maxLength: 256), maxItems: 64)
            )
        ]
    )

    static let requirement: JSONValue = SchemaBuilder.objectSchema(
        required: ["contract", "versionRange"],
        properties: [
            ("contract", SchemaBuilder.stringSchema(maxLength: 128)),
            ("versionRange", SchemaBuilder.stringSchema(maxLength: 256)),
            ("optional", SchemaBuilder.object([("type", SchemaBuilder.string("boolean"))]))
        ]
    )

    static let providing: JSONValue = SchemaBuilder.objectSchema(
        required: ["contract", "contractVersion", "providerID"],
        properties: [
            ("contract", SchemaBuilder.stringSchema(maxLength: 128)),
            ("contractVersion", SchemaBuilder.stringSchema(maxLength: 64)),
            ("providerID", SchemaBuilder.stringSchema(maxLength: 128)),
            (
                "capabilities",
                SchemaBuilder.arrayOf(SchemaBuilder.stringSchema(maxLength: 128), maxItems: 64)
            )
        ]
    )

    static let contributions: JSONValue = SchemaBuilder.objectSchema(
        properties: [
            ("commands", SchemaBuilder.arrayOf(command, maxItems: 256)),
            ("menus", SchemaBuilder.arrayOf(menu, maxItems: 256)),
            ("settings", SchemaBuilder.arrayOf(setting, maxItems: 128)),
            ("workflows", SchemaBuilder.arrayOf(workflow, maxItems: 128)),
            ("hotkeys", SchemaBuilder.arrayOf(hotkey, maxItems: 64)),
            ("views", SchemaBuilder.arrayOf(view, maxItems: 64)),
            ("mcpTools", SchemaBuilder.arrayOf(mcpTool, maxItems: 128))
        ]
    )

    static let command: JSONValue = SchemaBuilder.objectSchema(
        required: ["id", "title", "inputSchema", "outputSchema"],
        properties: [
            ("id", SchemaBuilder.stringSchema(maxLength: 128)),
            ("title", SchemaBuilder.stringSchema(maxLength: 128)),
            // 输入/输出 schema 的受限子集校验由强类型解码承担。
            ("inputSchema", SchemaBuilder.objectSchema(additionalProperties: true)),
            ("outputSchema", SchemaBuilder.objectSchema(additionalProperties: true)),
            ("effect", SchemaBuilder.enumSchema(["pure", "localMutation", "remoteMutation"])),
            ("timeoutMs", SchemaBuilder.integerSchema(minimum: 1)),
            ("maxConcurrency", SchemaBuilder.integerSchema(minimum: 1)),
            ("mode", SchemaBuilder.enumSchema(["noView", "view", "menuBar"])),
            ("subtitle", SchemaBuilder.stringSchema(maxLength: 128)),
            ("keywords", SchemaBuilder.arrayOf(SchemaBuilder.stringSchema(maxLength: 64), maxItems: 16))
        ]
    )

    static let hotkey: JSONValue = SchemaBuilder.objectSchema(
        required: ["command", "defaultShortcut"],
        properties: [
            ("command", SchemaBuilder.stringSchema(maxLength: 128)),
            ("defaultShortcut", SchemaBuilder.stringSchema(maxLength: 64))
        ]
    )

    static let viewWindow: JSONValue = SchemaBuilder.objectSchema(
        properties: [
            ("style", SchemaBuilder.enumSchema(["standard", "floatingPanel"])),
            ("width", SchemaBuilder.integerSchema(minimum: 200)),
            ("height", SchemaBuilder.integerSchema(minimum: 160)),
            ("pinnable", SchemaBuilder.object([("type", SchemaBuilder.string("boolean"))]))
        ]
    )

    static let view: JSONValue = SchemaBuilder.objectSchema(
        required: ["id", "title", "command", "kind"],
        properties: [
            ("id", SchemaBuilder.stringSchema(maxLength: 64)),
            ("title", SchemaBuilder.stringSchema(maxLength: 128)),
            ("command", SchemaBuilder.stringSchema(maxLength: 128)),
            ("kind", SchemaBuilder.enumSchema(["declarative", "webview"])),
            ("entry", SchemaBuilder.stringSchema(maxLength: 512)),
            ("window", viewWindow)
        ]
    )

    static let mcpTool: JSONValue = SchemaBuilder.objectSchema(
        required: ["name", "description", "command", "inputSchema"],
        properties: [
            ("name", SchemaBuilder.stringSchema(maxLength: 64)),
            ("description", SchemaBuilder.stringSchema(maxLength: 512)),
            ("command", SchemaBuilder.stringSchema(maxLength: 128)),
            ("inputSchema", SchemaBuilder.objectSchema(additionalProperties: true))
        ]
    )

    static let menu: JSONValue = SchemaBuilder.objectSchema(
        required: ["location", "command"],
        properties: [
            ("location", SchemaBuilder.stringSchema(maxLength: 64)),
            ("command", SchemaBuilder.stringSchema(maxLength: 128))
        ]
    )

    static let setting: JSONValue = SchemaBuilder.objectSchema(
        required: ["route", "title", "schema"],
        properties: [
            ("route", SchemaBuilder.stringSchema(maxLength: 128)),
            ("title", SchemaBuilder.stringSchema(maxLength: 128)),
            // 配置 schema 的受限子集校验由强类型解码承担。
            ("schema", SchemaBuilder.objectSchema(additionalProperties: true))
        ]
    )

    static let workflow: JSONValue = SchemaBuilder.objectSchema(
        required: ["path"],
        properties: [("path", SchemaBuilder.stringSchema(maxLength: 512))]
    )
}

// MARK: - 工作流 Schema 字面量

private enum WorkflowSchemaJSON {
    static let root: JSONValue = SchemaBuilder.objectSchema(
        required: ["workflowVersion", "id", "nodes"],
        properties: [
            ("workflowVersion", SchemaBuilder.integerSchema(minimum: 1)),
            ("id", SchemaBuilder.stringSchema(maxLength: 128)),
            ("inputSchema", SchemaBuilder.objectSchema(additionalProperties: true)),
            ("outputSchema", SchemaBuilder.objectSchema(additionalProperties: true)),
            (
                "nodes",
                SchemaBuilder.object([
                    ("type", SchemaBuilder.string("array")),
                    ("minItems", SchemaBuilder.int(1)),
                    ("maxItems", SchemaBuilder.int(256)),
                    ("items", node)
                ])
            )
        ]
    )

    static let node: JSONValue = SchemaBuilder.objectSchema(
        required: ["id", "type"],
        properties: [
            ("id", SchemaBuilder.stringSchema(maxLength: 128)),
            // 未知节点类型由语义校验显式拒绝。
            ("type", SchemaBuilder.stringSchema(maxLength: 32)),
            ("command", SchemaBuilder.stringSchema(maxLength: 128)),
            ("params", SchemaBuilder.objectSchema(additionalProperties: true)),
            (
                "dependsOn",
                SchemaBuilder.arrayOf(SchemaBuilder.stringSchema(maxLength: 128), maxItems: 256)
            ),
            ("errorPolicy", SchemaBuilder.enumSchema(["abort", "continue"])),
            ("timeoutMs", SchemaBuilder.integerSchema(minimum: 1))
        ]
    )
}
