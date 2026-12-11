//
// LauncherPluginManifest.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/Launcher
//
// 启动器插件清单工厂（T44）：插件 ID 与版本为单一事实源常量；
// 命令（launcher.search / launcher.launch / launcher.frontmost 的
// 完整命名空间形态）、tools 菜单贡献、设置贡献与能力声明在此单点
// 冻结，模块定义与清单共用同一份 JSONSchema，避免漂移。
// 清单为 inProcess 原生形态，经 ManifestValidator 全量校验通过。
//

import Foundation
import PluginSDK

/// 启动器插件清单的单点来源（身份、命令、设置 Schema 与清单 JSON）。
public enum LauncherPluginManifestFactory {
    // MARK: - 单一事实源常量

    /// 插件命名空间 ID。
    public static let pluginIDRaw = "com.mactool.launcher"
    /// 插件版本。
    public static let pluginVersionRaw = "1.0.0"
    /// 插件展示名（与生产启动器功能标题一致）。
    public static let pluginName = "应用启动器"

    /// 搜索命令 ID（简报记法 `launcher.search` 的完整命名空间形态）。
    public static let searchCommandIDRaw = "com.mactool.launcher.search"
    /// 启动命令 ID（简报记法 `launcher.launch` 的完整命名空间形态）。
    public static let launchCommandIDRaw = "com.mactool.launcher.launch"
    /// 前台查询命令 ID（简报记法 `launcher.frontmost` 的完整命名空间形态）。
    public static let frontmostCommandIDRaw = "com.mactool.launcher.frontmost"

    /// 搜索命令标题（tools 菜单条目标题）。
    public static let searchCommandTitle = "搜索应用"
    /// 启动命令标题。
    public static let launchCommandTitle = "启动应用"
    /// 前台查询命令标题。
    public static let frontmostCommandTitle = "当前前台应用"

    /// 设置路由（搜索范围 / 结果上限 / 模糊匹配三项的命名空间）。
    public static let settingsRouteRaw = "com.mactool.launcher.general"
    /// 设置页标题。
    public static let settingsTitle = "应用启动器"

    /// 原生模块类型名（清单 execution.module）。
    public static let moduleName = "LauncherPluginModule"
    /// 原生入口符号（清单 execution.entrySymbol）。
    public static let entrySymbol = "mactool_launcher_entry"

    /// 菜单位置（tools 区的唯一菜单贡献挂载点）。
    public static let menuLocation = "tools"

    // MARK: - 共享 Schema

    /// 应用条目输出 Schema：bundleID / displayName / isRunning 必填，
    /// processIdentifier 可缺省或为 null（未运行），额外字段拒绝。
    public static let applicationEntrySchema = JSONSchema(
        types: [.object],
        properties: [
            "bundleID": JSONSchema(
                types: [.string],
                maxLength: LauncherPluginLimits.maxBundleIDCodePoints
            ),
            "displayName": JSONSchema(
                types: [.string],
                minLength: 1,
                maxLength: LauncherPluginLimits.maxDisplayNameCodePoints
            ),
            "processIdentifier": JSONSchema(
                types: [.integer, .null],
                minimum: .int(1)
            ),
            "isRunning": JSONSchema(types: [.boolean])
        ],
        required: ["bundleID", "displayName", "isRunning"],
        additionalProperties: false
    )

    /// 搜索结果条目 Schema：应用快照 + 匹配质量层级（排序键）。
    public static let searchResultEntrySchema = JSONSchema(
        types: [.object],
        properties: [
            "application": applicationEntrySchema,
            "tier": JSONSchema(
                types: [.string],
                enum: LauncherMatchTier.allCases.map { JSONValue.string($0.rawValue) }
            )
        ],
        required: ["application", "tier"],
        additionalProperties: false
    )

    /// 搜索输入 Schema：query 必填（空字符串合法，走最近使用序），
    /// 最长 256 码点；额外字段一律拒绝。
    public static let searchInputSchema = JSONSchema(
        types: [.object],
        properties: [
            "query": JSONSchema(
                types: [.string],
                maxLength: LauncherPluginLimits.maxQueryCodePoints
            )
        ],
        required: ["query"],
        additionalProperties: false
    )

    /// 搜索输出 Schema：results 必填（按层级与字母序截断后），
    /// 数组上限与设置合法域一致（100）。
    public static let searchOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "results": JSONSchema(
                types: [.array],
                items: searchResultEntrySchema,
                maxItems: LauncherPluginLimits.maximumMaxResults
            )
        ],
        required: ["results"],
        additionalProperties: false
    )

    /// 启动输入 Schema：bundleID 与 processIdentifier 二选一必填
    /// （由处理器校验恰一；两字段均可缺省或为 null 以便互斥表达）。
    public static let launchInputSchema = JSONSchema(
        types: [.object],
        properties: [
            "bundleID": JSONSchema(
                types: [.string, .null],
                minLength: 1,
                maxLength: LauncherPluginLimits.maxBundleIDCodePoints
            ),
            "processIdentifier": JSONSchema(
                types: [.integer, .null],
                minimum: .int(1)
            )
        ],
        additionalProperties: false
    )

    /// 启动输出 Schema：激活后快照必填。
    public static let launchOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "application": applicationEntrySchema
        ],
        required: ["application"],
        additionalProperties: false
    )

    /// 前台查询输入 Schema：无输入字段，额外字段一律拒绝。
    public static let frontmostInputSchema = JSONSchema(
        types: [.object],
        additionalProperties: false
    )

    /// 前台查询输出 Schema：application 可缺省或为 null（无前台应用）。
    public static let frontmostOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "application": JSONSchema(
                types: [.object, .null],
                properties: applicationEntrySchema.properties,
                required: applicationEntrySchema.required,
                additionalProperties: false
            )
        ],
        additionalProperties: false
    )

    /// 设置 Schema：searchScope（all / runningOnly，缺省 all）、
    /// maxResults（1...100，缺省 20）、fuzzyMatchingEnabled（布尔，
    /// 缺省 true）；额外字段一律拒绝，`default` 仅作元数据保留，
    /// 由配置层显式应用、处理器解码时补齐缺省。
    public static let settingsSchema = JSONSchema(
        types: [.object],
        properties: [
            LauncherPluginSettings.searchScopeSettingKey: JSONSchema(
                types: [.string],
                enum: LauncherSearchScope.allCases.map { JSONValue.string($0.rawValue) },
                defaultValue: .string(LauncherSearchScope.all.rawValue)
            ),
            LauncherPluginSettings.maxResultsSettingKey: JSONSchema(
                types: [.integer],
                minimum: .int(Int64(LauncherPluginLimits.minimumMaxResults)),
                maximum: .int(Int64(LauncherPluginLimits.maximumMaxResults)),
                defaultValue: .number(.int(Int64(LauncherPluginLimits.defaultMaxResults)))
            ),
            LauncherPluginSettings.fuzzyMatchingEnabledSettingKey: JSONSchema(
                types: [.boolean],
                defaultValue: .bool(true)
            )
        ],
        additionalProperties: false
    )

    // MARK: - 清单装配

    /// 原生（inProcess）形态的清单 JSONValue：命令三项、tools 菜单
    /// （搜索命令）、设置贡献、应用观察/激活能力声明与按命令激活。
    public static func manifestJSONValue() -> JSONValue {
        .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(pluginIDRaw),
            "name": .string(pluginName),
            "version": .string(pluginVersionRaw),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string(PluginExecutionMode.inProcess.rawValue),
                "module": .string(moduleName),
                "entrySymbol": .string(entrySymbol)
            ]),
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array([
                .string("onCommand:\(searchCommandIDRaw)"),
                .string("onCommand:\(launchCommandIDRaw)"),
                .string("onCommand:\(frontmostCommandIDRaw)")
            ]),
            "capabilities": .array([
                .object([
                    "id": .string("application.observe"),
                    "purpose": .string("搜索与查询已安装应用及当前前台应用")
                ]),
                .object([
                    "id": .string("application.activate"),
                    "purpose": .string("启动或置前用户选择的应用")
                ])
            ]),
            "requires": .array([]),
            "provides": .array([]),
            "contributions": .object([
                "commands": .array([
                    .object([
                        "id": .string(searchCommandIDRaw),
                        "title": .string(searchCommandTitle),
                        "inputSchema": searchInputSchema.jsonRepresentation,
                        "outputSchema": searchOutputSchema.jsonRepresentation,
                        "effect": .string(EffectKind.pure.rawValue)
                    ]),
                    .object([
                        "id": .string(launchCommandIDRaw),
                        "title": .string(launchCommandTitle),
                        "inputSchema": launchInputSchema.jsonRepresentation,
                        "outputSchema": launchOutputSchema.jsonRepresentation,
                        "effect": .string(EffectKind.localMutation.rawValue)
                    ]),
                    .object([
                        "id": .string(frontmostCommandIDRaw),
                        "title": .string(frontmostCommandTitle),
                        "inputSchema": frontmostInputSchema.jsonRepresentation,
                        "outputSchema": frontmostOutputSchema.jsonRepresentation,
                        "effect": .string(EffectKind.pure.rawValue)
                    ])
                ]),
                "menus": .array([.object([
                    "location": .string(menuLocation),
                    "command": .string(searchCommandIDRaw)
                ])]),
                "settings": .array([.object([
                    "route": .string(settingsRouteRaw),
                    "title": .string(settingsTitle),
                    "schema": settingsSchema.jsonRepresentation
                ])])
            ])
        ])
    }

    /// 清单 JSON 文本（供 ManifestValidator 校验与夹具对照使用）。
    public static func manifestJSON() -> String {
        if let text = String(
            bytes: StrictJSON.encode(manifestJSONValue()), encoding: .utf8
        ) {
            return text
        }
        return ""
    }

    /// 解析为强类型清单；调用方应先用 `ManifestValidator.validateManifest`
    /// 确认无问题（本函数只做结构化解码，解析失败抛错不静默降级）。
    public static func manifest() throws -> PluginManifest {
        try PluginManifest(json: StrictJSON.parse(manifestJSON()), path: .root)
    }
}
