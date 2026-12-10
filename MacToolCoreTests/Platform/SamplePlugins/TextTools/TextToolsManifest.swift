//
// TextToolsManifest.swift
// MacTool 插件平台 · MacToolPlatformTests · SamplePlugins/TextTools
//
// T15 文本整理清单装配（docs/plugin-development.md 第 5.1 节适配原生示例）：
// - 插件 ID `com.example.text-tools`，命令 `com.example.text-tools.normalize`
//   （简写 text.normalize），输入 {text, trimLines?, collapseBlankLines?,
//   newline?}、输出 {text, changed}、effect `pure`；
// - 设置路由 `com.example.text-tools.general`，Schema 默认值
//   trimLines true / collapseBlankLines false / newline "lf"；
// - 本示例为原生（inProcess）形态，与 §5.1 的 process 形态共用同一组
//   身份、命令与设置贡献（process 入口供后续 T21 外部示例使用）；
// - 输入/输出/设置 Schema 在此单点构造，模块定义与清单共用同一份
//   JSONSchema，避免清单与 Handler 绑定 Schema 漂移。//

import CoreTypes
import Foundation
import PluginSDK

/// 文本整理清单的单点来源（身份、命令、设置 Schema 与清单 JSON）。
public enum TextToolsManifestBuilder {
    /// 插件命名空间 ID（与 §5.1 一致）。
    public static let pluginIDRaw = "com.example.text-tools"
    /// 命令 ID（§5.1 原样；简写为 text.normalize）。
    public static let commandIDRaw = "com.example.text-tools.normalize"
    /// 设置路由（与 §5.1 一致）。
    public static let settingsRouteRaw = "com.example.text-tools.general"
    /// 插件展示名。
    public static let pluginName = "文本整理"
    /// 命令标题。
    public static let commandTitle = "整理文本"

    /// 命令输入 Schema：text 必填（最多 100000 码点），其余可选；
    /// newline 只允许 "lf" / "crlf"；额外字段一律拒绝。
    public static let inputSchema = JSONSchema(
        types: [.object],
        properties: [
            "text": JSONSchema(
                types: [.string], maxLength: TextToolsDomain.maxInputCodePoints
            ),
            "trimLines": JSONSchema(types: [.boolean]),
            "collapseBlankLines": JSONSchema(types: [.boolean]),
            "newline": JSONSchema(
                types: [.string],
                enum: [.string(TextToolsNewlineStyle.lf.rawValue),
                       .string(TextToolsNewlineStyle.crlf.rawValue)]
            )
        ],
        required: ["text"],
        additionalProperties: false
    )

    /// 命令输出 Schema：text 与 changed 必填；额外字段一律拒绝。
    public static let outputSchema = JSONSchema(
        types: [.object],
        properties: [
            "text": JSONSchema(
                types: [.string], maxLength: TextToolsDomain.maxInputCodePoints
            ),
            "changed": JSONSchema(types: [.boolean])
        ],
        required: ["text", "changed"],
        additionalProperties: false
    )

    /// 设置 Schema：默认值 trimLines true、collapseBlankLines false、
    /// newline "lf"；额外字段一律拒绝。`default` 仅作元数据，
    /// 由 PluginSettingsStore 显式应用到快照，绝不自动写入存储。
    public static let settingsSchema = JSONSchema(
        types: [.object],
        properties: [
            "trimLines": JSONSchema(
                types: [.boolean],
                defaultValue: .bool(TextToolsDomain.defaultTrimLines)
            ),
            "collapseBlankLines": JSONSchema(
                types: [.boolean],
                defaultValue: .bool(TextToolsDomain.defaultCollapseBlankLines)
            ),
            "newline": JSONSchema(
                types: [.string],
                enum: [.string(TextToolsNewlineStyle.lf.rawValue),
                       .string(TextToolsNewlineStyle.crlf.rawValue)],
                defaultValue: .string(TextToolsDomain.defaultNewline.rawValue)
            )
        ],
        additionalProperties: false
    )

    /// 原生（inProcess）形态的清单 JSONValue。
    public static func manifestJSONValue() -> JSONValue {
        .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(pluginIDRaw),
            "name": .string(pluginName),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string(PluginExecutionMode.inProcess.rawValue),
                "module": .string("TextToolsPluginModule"),
                "entrySymbol": .string("mactool_text_tools_entry")
            ]),
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array([.string("onCommand:\(commandIDRaw)")]),
            "capabilities": .array([]),
            "requires": .array([]),
            "provides": .array([]),
            "contributions": .object([
                "commands": .array([.object([
                    "id": .string(commandIDRaw),
                    "title": .string(commandTitle),
                    "inputSchema": inputSchema.jsonRepresentation,
                    "outputSchema": outputSchema.jsonRepresentation,
                    "effect": .string(EffectKind.pure.rawValue)
                ])]),
                "menus": .array([.object([
                    "location": .string("tools"),
                    "command": .string(commandIDRaw)
                ])]),
                "settings": .array([.object([
                    "route": .string(settingsRouteRaw),
                    "title": .string(pluginName),
                    "schema": settingsSchema.jsonRepresentation
                ])])
            ])
        ])
    }

    /// 清单 JSON 文本（供 ManifestValidator 校验与夹具对照使用）。
    public static func manifestJSON() -> String {
        String(decoding: StrictJSON.encode(manifestJSONValue()), as: UTF8.self)
    }

    /// 解析为强类型清单；调用方应先用 `ManifestValidator.validateManifest`
    /// 确认无问题（本函数只做结构化解码，解析失败抛错不静默降级）。
    public static func manifest() throws -> PluginManifest {
        try PluginManifest(json: StrictJSON.parse(manifestJSON()), path: .root)
    }
}
