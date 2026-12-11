//
// ClipboardPanelPlugin.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/ClipboardPanel
//
// 剪贴板面板插件装配面（T47）：
// - 清单工厂：插件 com.mactool.clipboard-panel（原生 inProcess)，
//   命令 toggle / paste-entry / export-archive / import-archive /
//   search（简报记法 clipboardPanel.* 的完整命名空间形态，大小写
//   驼峰在清单层落为小写连字符）、tools 菜单引用 toggle 命令、
//   clipboard.read / clipboard.write 能力声明、按命令激活；
// - 命令处理器只做口径校验与控制器协调：输入长度 / 归档编码在
//   触达存储或写入缝隙前拒绝，搜索先读一次设置快照并解码；
// - 原生模块只组装五命令处理器；原生插件生命周期：激活读一次
//   设置快照 → 交控制器决定是否订阅采集并登记监听令牌，停用幂等
//   停采集（存储保留）。模块与原生插件共用同一控制器实例。
//

import Foundation
import PluginSDK

// MARK: - 命令输入输出

/// 面板切换命令输入：无字段。
public struct ClipboardPanelToggleInput: Codable, Sendable, Equatable {
    /// 公开构造。
    public init() {}
}

/// 面板切换命令输出：切换后可见状态与代次。
public struct ClipboardPanelToggleOutput: Codable, Sendable, Equatable {
    /// 切换后面板是否可见。
    public let isVisible: Bool
    /// 切换后代次计数。
    public let generation: Int64

    /// 公开构造。
    public init(isVisible: Bool, generation: Int64) {
        self.isVisible = isVisible
        self.generation = generation
    }

    /// 由控制器切换状态生成。
    init(state: ClipboardPanelToggleState) {
        self.isVisible = state.isVisible
        self.generation = state.generation
    }
}

/// 粘贴命令输入：条目标识字符串。
public struct ClipboardPanelPasteInput: Codable, Sendable, Equatable {
    /// 待粘贴条目标识（须为存储中存在的条目）。
    public let entryID: String

    /// 公开构造。
    public init(entryID: String) {
        self.entryID = entryID
    }
}

/// 粘贴命令输出：已写入条目的格式种类与刷新后计数。
public struct ClipboardPanelPasteOutput: Codable, Sendable, Equatable {
    /// 条目标识字符串。
    public let entryID: String
    /// 已写入格式种类列表（与条目格式集一致）。
    public let formatIdentifiers: [String]
    /// 全部格式字节总和。
    public let totalByteCount: Int64
    /// 写入后刷新得到的使用计数。
    public let useCount: Int64

    /// 公开构造。
    public init(
        entryID: String, formatIdentifiers: [String],
        totalByteCount: Int64, useCount: Int64
    ) {
        self.entryID = entryID
        self.formatIdentifiers = formatIdentifiers
        self.totalByteCount = totalByteCount
        self.useCount = useCount
    }

    /// 由控制器粘贴结果生成。
    init(result: ClipboardPanelPasteResult) {
        self.entryID = result.entryID.rawValue
        self.formatIdentifiers = result.formats.map(\.uniformTypeIdentifier)
        self.totalByteCount = result.totalByteCount
        self.useCount = result.useCount
    }
}

/// 搜索命令输入：查询文本（空查询按 T46 语义返回空结果）。
public struct ClipboardPanelSearchInput: Codable, Sendable, Equatable {
    /// 查询文本（最大 256 码点，由 schema 与处理器共同校验）。
    public let query: String

    /// 公开构造。
    public init(query: String) {
        self.query = query
    }
}

/// 搜索命令输出：摘要列表（最近使用序，按设置上限截断）。
public struct ClipboardPanelSearchOutput: Codable, Sendable, Equatable {
    /// 条目摘要列表。
    public let entries: [ClipboardPanelEntrySummary]

    /// 公开构造。
    public init(entries: [ClipboardPanelEntrySummary]) {
        self.entries = entries
    }
}

/// 导出归档命令输入：无字段。
public struct ClipboardPanelExportInput: Codable, Sendable, Equatable {
    /// 公开构造。
    public init() {}
}

/// 导出归档命令输出：归档字节 Base64 与字节数。
public struct ClipboardPanelExportOutput: Codable, Sendable, Equatable {
    /// 归档字节的 Base64 字符串（规范编码）。
    public let archiveBase64: String
    /// 归档字节数（解码 Base64 后的长度）。
    public let byteCount: Int64

    /// 公开构造。
    public init(archiveBase64: String, byteCount: Int64) {
        self.archiveBase64 = archiveBase64
        self.byteCount = byteCount
    }
}

/// 导入归档命令输入：归档 Base64 与显式模式（必填，无缺省模式）。
public struct ClipboardPanelImportInput: Codable, Sendable, Equatable {
    /// 待导入归档字节的 Base64 字符串（规范编码）。
    public let archiveBase64: String
    /// 导入模式（replace 整替 / merge 合并，显式必填）。
    public let mode: ClipboardPanelArchiveImportMode

    /// 公开构造。
    public init(archiveBase64: String, mode: ClipboardPanelArchiveImportMode) {
        self.archiveBase64 = archiveBase64
        self.mode = mode
    }
}

/// 导入归档命令输出：模式与计数（映射 T46 导入结果）。
public struct ClipboardPanelImportOutput: Codable, Sendable, Equatable {
    /// 本次导入模式。
    public let mode: ClipboardPanelArchiveImportMode
    /// 新增条目数。
    public let addedEntryCount: Int
    /// 合并模式下跳过的重复条目数。
    public let skippedDuplicateEntryCount: Int
    /// 本次容量淘汰条目数。
    public let evictedEntryCount: Int
    /// 导入后条目总数。
    public let entryCount: Int
    /// 导入后短语集总数。
    public let phraseSetCount: Int

    /// 公开构造。
    public init(
        mode: ClipboardPanelArchiveImportMode,
        addedEntryCount: Int,
        skippedDuplicateEntryCount: Int,
        evictedEntryCount: Int,
        entryCount: Int,
        phraseSetCount: Int
    ) {
        self.mode = mode
        self.addedEntryCount = addedEntryCount
        self.skippedDuplicateEntryCount = skippedDuplicateEntryCount
        self.evictedEntryCount = evictedEntryCount
        self.entryCount = entryCount
        self.phraseSetCount = phraseSetCount
    }

    /// 由 T46 导入结果生成。
    init(result: ClipboardArchiveImportResult) {
        self.mode = ClipboardPanelArchiveImportMode(domainMode: result.mode)
        self.addedEntryCount = result.addedEntryCount
        self.skippedDuplicateEntryCount = result.skippedDuplicateEntryCount
        self.evictedEntryCount = result.evictedEntryCount
        self.entryCount = result.entryCount
        self.phraseSetCount = result.phraseSetCount
    }
}

// MARK: - 清单工厂

/// 剪贴板面板清单单点来源（身份、命令、设置 schema 与清单 JSON）；
/// 模块定义与清单共用同一份 JSONSchema，避免声明与绑定漂移。
public enum ClipboardPanelManifestFactory {
    // MARK: 单一事实源常量

    /// 插件命名空间 ID。
    public static let pluginIDRaw = "com.mactool.clipboard-panel"
    /// 插件版本。
    public static let pluginVersionRaw = "1.0.0"
    /// 插件展示名。
    public static let pluginName = "剪贴板面板"

    /// 面板切换命令 ID（简报记法 clipboardPanel.toggle 的完整命名空间形态）。
    public static let toggleCommandIDRaw = "com.mactool.clipboard-panel.toggle"
    /// 粘贴命令 ID（简报 pasteEntry 的小写连字符清单形态）。
    public static let pasteEntryCommandIDRaw = "com.mactool.clipboard-panel.paste-entry"
    /// 导出归档命令 ID。
    public static let exportArchiveCommandIDRaw = "com.mactool.clipboard-panel.export-archive"
    /// 导入归档命令 ID。
    public static let importArchiveCommandIDRaw = "com.mactool.clipboard-panel.import-archive"
    /// 搜索命令 ID。
    public static let searchCommandIDRaw = "com.mactool.clipboard-panel.search"

    /// 切换命令标题（tools 菜单条目标题）。
    public static let toggleCommandTitle = "显示或隐藏剪贴板面板"
    /// 粘贴命令标题。
    public static let pasteEntryCommandTitle = "粘贴剪贴板条目"
    /// 导出归档命令标题。
    public static let exportArchiveCommandTitle = "导出剪贴板归档"
    /// 导入归档命令标题。
    public static let importArchiveCommandTitle = "导入剪贴板归档"
    /// 搜索命令标题。
    public static let searchCommandTitle = "搜索剪贴板历史"

    /// 设置路由。
    public static let settingsRouteRaw = "com.mactool.clipboard-panel.general"
    /// 设置页标题。
    public static let settingsTitle = "剪贴板面板"

    /// 原生模块类型名（清单 execution.module）。
    public static let moduleName = "ClipboardPanelModule"
    /// 原生入口符号（清单 execution.entrySymbol）。
    public static let entrySymbol = "mactool_clipboard_panel_entry"

    /// 菜单位置（tools 区的唯一菜单贡献挂载点）。
    public static let menuLocation = "tools"

    /// 读取能力 ID（系统剪贴板变化观察，映射 T27-06）。
    public static let readCapabilityIDRaw = "clipboard.read"
    /// 写入能力 ID（系统剪贴板整表写入，映射 T27-06）。
    public static let writeCapabilityIDRaw = "clipboard.write"

    // MARK: 共享 Schema

    /// 空输入 Schema：无字段，额外字段拒绝。
    public static let emptyInputSchema = JSONSchema(
        types: [.object],
        additionalProperties: false
    )

    /// 切换输出 Schema：isVisible 与 generation 必填，额外字段拒绝。
    public static let toggleOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "isVisible": JSONSchema(types: [.boolean]),
            "generation": JSONSchema(types: [.integer], minimum: .int(0))
        ],
        required: ["isVisible", "generation"],
        additionalProperties: false
    )

    /// 粘贴输入 Schema：entryID 必填（1...256 码点），额外字段拒绝。
    public static let pasteEntryInputSchema = JSONSchema(
        types: [.object],
        properties: [
            "entryID": JSONSchema(
                types: [.string],
                minLength: 1,
                maxLength: ClipboardPanelLimits.maxEntryIDCodePoints
            )
        ],
        required: ["entryID"],
        additionalProperties: false
    )

    /// 格式标识列表 Schema（粘贴输出与摘要共用）。
    public static let formatIdentifiersSchema = JSONSchema(
        types: [.array],
        items: JSONSchema(
            types: [.string],
            minLength: 1,
            maxLength: ClipboardPanelLimits.maxEntryIDCodePoints
        )
    )

    /// 粘贴输出 Schema：entryID / formatIdentifiers / totalByteCount /
    /// useCount 必填，额外字段拒绝。
    public static let pasteEntryOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "entryID": JSONSchema(
                types: [.string],
                maxLength: ClipboardPanelLimits.maxEntryIDCodePoints
            ),
            "formatIdentifiers": formatIdentifiersSchema,
            "totalByteCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "useCount": JSONSchema(types: [.integer], minimum: .int(1))
        ],
        required: ["entryID", "formatIdentifiers", "totalByteCount", "useCount"],
        additionalProperties: false
    )

    /// 搜索输入 Schema：query 必填（空字符串合法），最长 256 码点。
    public static let searchInputSchema = JSONSchema(
        types: [.object],
        properties: [
            "query": JSONSchema(
                types: [.string],
                maxLength: ClipboardPanelLimits.maxQueryCodePoints
            )
        ],
        required: ["query"],
        additionalProperties: false
    )

    /// 条目摘要 Schema：标识 / 格式种类 / 字节 / 计数 / 时间戳必填，
    /// textPreview 可缺省或为 null（无文本格式时），额外字段拒绝。
    public static let entrySummarySchema = JSONSchema(
        types: [.object],
        properties: [
            "entryID": JSONSchema(
                types: [.string],
                maxLength: ClipboardPanelLimits.maxEntryIDCodePoints
            ),
            "formatIdentifiers": formatIdentifiersSchema,
            "totalByteCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "useCount": JSONSchema(types: [.integer], minimum: .int(1)),
            "createdAtMilliseconds": JSONSchema(types: [.integer], minimum: .int(0)),
            "lastUsedAtMilliseconds": JSONSchema(types: [.integer], minimum: .int(0)),
            "isFavorite": JSONSchema(types: [.boolean]),
            "textPreview": JSONSchema(
                types: [.string, .null],
                maxLength: ClipboardPanelLimits.maxTextPreviewCharacters
            )
        ],
        required: [
            "entryID", "formatIdentifiers", "totalByteCount", "useCount",
            "createdAtMilliseconds", "lastUsedAtMilliseconds", "isFavorite"
        ],
        additionalProperties: false
    )

    /// 搜索输出 Schema：entries 必填（按设置上限截断，至多 500 项）。
    public static let searchOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "entries": JSONSchema(
                types: [.array],
                items: entrySummarySchema,
                maxItems: ClipboardPanelLimits.maximumMaxDisplayCount
            )
        ],
        required: ["entries"],
        additionalProperties: false
    )

    /// 导出输出 Schema：archiveBase64 / byteCount 必填，额外字段拒绝。
    public static let exportArchiveOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "archiveBase64": JSONSchema(
                types: [.string],
                maxLength: ClipboardPanelLimits.maxArchiveBase64CodePoints
            ),
            "byteCount": JSONSchema(types: [.integer], minimum: .int(0))
        ],
        required: ["archiveBase64", "byteCount"],
        additionalProperties: false
    )

    /// 导入模式枚举 Schema（replace / merge）。
    public static let archiveImportModeSchema = JSONSchema(
        types: [.string],
        enum: ClipboardPanelArchiveImportMode.allCases.map { JSONValue.string($0.rawValue) }
    )

    /// 导入输入 Schema：archiveBase64 与 mode 均必填（模式无缺省，
    /// 必须显式给出），额外字段拒绝。
    public static let importArchiveInputSchema = JSONSchema(
        types: [.object],
        properties: [
            "archiveBase64": JSONSchema(
                types: [.string],
                minLength: 1,
                maxLength: ClipboardPanelLimits.maxArchiveBase64CodePoints
            ),
            "mode": archiveImportModeSchema
        ],
        required: ["archiveBase64", "mode"],
        additionalProperties: false
    )

    /// 导入输出 Schema：模式与五项计数必填，额外字段拒绝。
    public static let importArchiveOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "mode": archiveImportModeSchema,
            "addedEntryCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "skippedDuplicateEntryCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "evictedEntryCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "entryCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "phraseSetCount": JSONSchema(types: [.integer], minimum: .int(0))
        ],
        required: [
            "mode", "addedEntryCount", "skippedDuplicateEntryCount",
            "evictedEntryCount", "entryCount", "phraseSetCount"
        ],
        additionalProperties: false
    )

    /// 设置 Schema：collectionEnabled（布尔，缺省 true）、
    /// panelHotkeyHint（仅展示字符串，缺省 ⌘⇧V）、maxDisplayCount
    /// （1...500，缺省 50）；额外字段拒绝，`default` 仅作元数据，
    /// 缺字段由解码器显式补缺省。
    public static let settingsSchema = JSONSchema(
        types: [.object],
        properties: [
            ClipboardPanelSettings.collectionEnabledSettingKey: JSONSchema(
                types: [.boolean],
                defaultValue: .bool(true)
            ),
            ClipboardPanelSettings.panelHotkeyHintSettingKey: JSONSchema(
                types: [.string],
                maxLength: ClipboardPanelLimits.maxHotkeyHintCodePoints,
                defaultValue: .string(ClipboardPanelLimits.defaultHotkeyHint)
            ),
            ClipboardPanelSettings.maxDisplayCountSettingKey: JSONSchema(
                types: [.integer],
                minimum: .int(Int64(ClipboardPanelLimits.minimumMaxDisplayCount)),
                maximum: .int(Int64(ClipboardPanelLimits.maximumMaxDisplayCount)),
                defaultValue: .number(
                    .int(Int64(ClipboardPanelLimits.defaultMaxDisplayCount))
                )
            )
        ],
        additionalProperties: false
    )

    // MARK: 清单装配

    /// 原生（inProcess）形态清单 JSONValue：五命令、tools 菜单
    /// （切换命令）、设置贡献、剪贴板读写能力声明与按命令激活。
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
                .string("onCommand:\(toggleCommandIDRaw)"),
                .string("onCommand:\(pasteEntryCommandIDRaw)"),
                .string("onCommand:\(exportArchiveCommandIDRaw)"),
                .string("onCommand:\(importArchiveCommandIDRaw)"),
                .string("onCommand:\(searchCommandIDRaw)")
            ]),
            "capabilities": .array([
                .object([
                    "id": .string(readCapabilityIDRaw),
                    "purpose": .string("观察系统剪贴板变化并采集到历史")
                ]),
                .object([
                    "id": .string(writeCapabilityIDRaw),
                    "purpose": .string("将所选历史条目写入系统剪贴板")
                ])
            ]),
            "requires": .array([]),
            "provides": .array([]),
            "contributions": .object([
                "commands": .array([
                    .object([
                        "id": .string(toggleCommandIDRaw),
                        "title": .string(toggleCommandTitle),
                        "inputSchema": emptyInputSchema.jsonRepresentation,
                        "outputSchema": toggleOutputSchema.jsonRepresentation,
                        "effect": .string(EffectKind.localMutation.rawValue)
                    ]),
                    .object([
                        "id": .string(pasteEntryCommandIDRaw),
                        "title": .string(pasteEntryCommandTitle),
                        "inputSchema": pasteEntryInputSchema.jsonRepresentation,
                        "outputSchema": pasteEntryOutputSchema.jsonRepresentation,
                        "effect": .string(EffectKind.localMutation.rawValue)
                    ]),
                    .object([
                        "id": .string(exportArchiveCommandIDRaw),
                        "title": .string(exportArchiveCommandTitle),
                        "inputSchema": emptyInputSchema.jsonRepresentation,
                        "outputSchema": exportArchiveOutputSchema.jsonRepresentation,
                        "effect": .string(EffectKind.pure.rawValue)
                    ]),
                    .object([
                        "id": .string(importArchiveCommandIDRaw),
                        "title": .string(importArchiveCommandTitle),
                        "inputSchema": importArchiveInputSchema.jsonRepresentation,
                        "outputSchema": importArchiveOutputSchema.jsonRepresentation,
                        "effect": .string(EffectKind.localMutation.rawValue)
                    ]),
                    .object([
                        "id": .string(searchCommandIDRaw),
                        "title": .string(searchCommandTitle),
                        "inputSchema": searchInputSchema.jsonRepresentation,
                        "outputSchema": searchOutputSchema.jsonRepresentation,
                        "effect": .string(EffectKind.pure.rawValue)
                    ])
                ]),
                "menus": .array([.object([
                    "location": .string(menuLocation),
                    "command": .string(toggleCommandIDRaw)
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

// MARK: - 归档编码

/// 归档 Base64 编解码口径：拒绝空串、超限与非规范编码，
/// 错误 details 只含字段名（不回显归档正文）。
enum ClipboardPanelArchiveCoding {
    static func decodeBase64(_ text: String, operationID: OperationID?) throws -> Data {
        guard !text.isEmpty else {
            throw PluginError.invalidState(
                "归档 Base64 不能为空", operationID: operationID,
                details: .object(["field": .string("archiveBase64")])
            )
        }
        guard text.unicodeScalars.count
            <= ClipboardPanelLimits.maxArchiveBase64CodePoints else {
            throw PluginError.quotaExceeded(
                "归档 Base64 超过 \(ClipboardPanelLimits.maxArchiveBase64CodePoints) 码点上限",
                operationID: operationID,
                details: .object(["field": .string("archiveBase64")])
            )
        }
        guard let data = Data(base64Encoded: text),
            data.base64EncodedString() == text else {
            throw PluginError.invalidState(
                "归档 Base64 非规范编码", operationID: operationID,
                details: .object(["field": .string("archiveBase64")])
            )
        }
        return data
    }
}

// MARK: - 命令处理器

/// 面板切换处理器：委托控制器切换呈现并回当前状态（呈现失败
/// 结构化透传且状态不变）；切换后复检取消。
public struct ClipboardPanelToggleHandler: CommandHandler {
    public typealias Input = ClipboardPanelToggleInput
    public typealias Output = ClipboardPanelToggleOutput

    /// 共享控制器实例（模块与原生插件共用同一引用）。
    public let controller: ClipboardPanelController

    /// 公开构造。
    public init(controller: ClipboardPanelController) {
        self.controller = controller
    }

    public func execute(
        _ input: ClipboardPanelToggleInput, context: any OperationContext
    ) async throws -> ClipboardPanelToggleOutput {
        try context.checkCancellation()
        let state = try controller.togglePanel()
        try context.checkCancellation()
        return ClipboardPanelToggleOutput(state: state)
    }
}

/// 粘贴处理器：条目标识校验 → 控制器两阶段粘贴（准备取条目格式集，
/// 提交复核代次后整表写入）；条目不存在或代次过期结构化拒绝，
/// 过期时不触达写入缝隙、不唤起面板。
public struct ClipboardPanelPasteHandler: CommandHandler {
    public typealias Input = ClipboardPanelPasteInput
    public typealias Output = ClipboardPanelPasteOutput

    /// 共享控制器实例。
    public let controller: ClipboardPanelController

    /// 公开构造。
    public init(controller: ClipboardPanelController) {
        self.controller = controller
    }

    public func execute(
        _ input: ClipboardPanelPasteInput, context: any OperationContext
    ) async throws -> ClipboardPanelPasteOutput {
        try context.checkCancellation()
        guard input.entryID.unicodeScalars.count
            <= ClipboardPanelLimits.maxEntryIDCodePoints else {
            throw PluginError.businessFailure(
                "entryID 超过 \(ClipboardPanelLimits.maxEntryIDCodePoints) 码点上限",
                retry: .never, operationID: context.identity.operationID
            )
        }
        let entryID = try ClipboardEntryID(input.entryID)
        let prepared = try await controller.preparePaste(
            entryID: entryID, operationID: context.identity.operationID
        )
        try context.checkCancellation()
        let result = try await controller.commitPaste(
            prepared, operationID: context.identity.operationID
        )
        return ClipboardPanelPasteOutput(result: result)
    }
}

/// 搜索处理器：校验长度 → 读一次设置快照并解码（非法值拒绝且不
/// 搜索）→ 控制器两阶段搜索（上限取设置 maxDisplayCount）。
public struct ClipboardPanelSearchHandler: CommandHandler {
    public typealias Input = ClipboardPanelSearchInput
    public typealias Output = ClipboardPanelSearchOutput

    /// 共享控制器实例。
    public let controller: ClipboardPanelController

    /// 公开构造。
    public init(controller: ClipboardPanelController) {
        self.controller = controller
    }

    public func execute(
        _ input: ClipboardPanelSearchInput, context: any OperationContext
    ) async throws -> ClipboardPanelSearchOutput {
        try context.checkCancellation()
        guard input.query.unicodeScalars.count
            <= ClipboardPanelLimits.maxQueryCodePoints else {
            throw PluginError.businessFailure(
                "query 超过 \(ClipboardPanelLimits.maxQueryCodePoints) 码点上限",
                retry: .never, operationID: context.identity.operationID
            )
        }
        // 一次操作只读一次设置快照；非法值在此拒绝，不触达搜索。
        let route = try SettingsRoute(ClipboardPanelManifestFactory.settingsRouteRaw)
        let snapshot = try await context.settings.snapshot(as: route)
        let settings = try ClipboardPanelSettings.decode(values: snapshot.values)
        let entries = try await controller.search(
            query: input.query, limit: settings.maxDisplayCount,
            operationID: context.identity.operationID
        )
        try context.checkCancellation()
        return ClipboardPanelSearchOutput(entries: entries)
    }
}

/// 导出归档处理器：经控制器（T46 API）导出字节并规范编码为 Base64。
public struct ClipboardPanelExportHandler: CommandHandler {
    public typealias Input = ClipboardPanelExportInput
    public typealias Output = ClipboardPanelExportOutput

    /// 共享控制器实例。
    public let controller: ClipboardPanelController

    /// 公开构造。
    public init(controller: ClipboardPanelController) {
        self.controller = controller
    }

    public func execute(
        _ input: ClipboardPanelExportInput, context: any OperationContext
    ) async throws -> ClipboardPanelExportOutput {
        try context.checkCancellation()
        let data = try await controller.exportArchive()
        try context.checkCancellation()
        return ClipboardPanelExportOutput(
            archiveBase64: data.base64EncodedString(),
            byteCount: Int64(data.count)
        )
    }
}

/// 导入归档处理器：归档 Base64 规范校验 → 控制器按显式模式导入
/// （T46 摘要 / 版本校验与模式语义由存储层承担，失败现状不变）。
public struct ClipboardPanelImportHandler: CommandHandler {
    public typealias Input = ClipboardPanelImportInput
    public typealias Output = ClipboardPanelImportOutput

    /// 共享控制器实例。
    public let controller: ClipboardPanelController

    /// 公开构造。
    public init(controller: ClipboardPanelController) {
        self.controller = controller
    }

    public func execute(
        _ input: ClipboardPanelImportInput, context: any OperationContext
    ) async throws -> ClipboardPanelImportOutput {
        try context.checkCancellation()
        let data = try ClipboardPanelArchiveCoding.decodeBase64(
            input.archiveBase64, operationID: context.identity.operationID
        )
        let result = try await controller.importArchive(data, mode: input.mode)
        try context.checkCancellation()
        return ClipboardPanelImportOutput(result: result)
    }
}

// MARK: - 模块

/// 剪贴板面板模块：只组装五命令处理器，不订阅变化、不执行业务
/// 调用。命令定义与清单工厂共用同一份 schema（单一事实源）。
@MainActor
public final class ClipboardPanelModule: PluginModule {
    /// 共享控制器实例（与原生插件本体共用同一引用）。
    public let controller: ClipboardPanelController
    /// 面板切换命令定义。
    public let toggleDefinition: CommandDefinition<
        ClipboardPanelToggleInput, ClipboardPanelToggleOutput
    >
    /// 粘贴命令定义。
    public let pasteEntryDefinition: CommandDefinition<
        ClipboardPanelPasteInput, ClipboardPanelPasteOutput
    >
    /// 导出归档命令定义。
    public let exportArchiveDefinition: CommandDefinition<
        ClipboardPanelExportInput, ClipboardPanelExportOutput
    >
    /// 导入归档命令定义。
    public let importArchiveDefinition: CommandDefinition<
        ClipboardPanelImportInput, ClipboardPanelImportOutput
    >
    /// 搜索命令定义。
    public let searchDefinition: CommandDefinition<
        ClipboardPanelSearchInput, ClipboardPanelSearchOutput
    >

    /// 公开构造：注入共享控制器（宿主装配缝隙与存储后创建）。
    public init(controller: ClipboardPanelController) throws {
        self.controller = controller
        toggleDefinition = CommandDefinition(
            id: try CommandID(ClipboardPanelManifestFactory.toggleCommandIDRaw),
            inputSchema: ClipboardPanelManifestFactory.emptyInputSchema,
            outputSchema: ClipboardPanelManifestFactory.toggleOutputSchema,
            effect: .localMutation
        )
        pasteEntryDefinition = CommandDefinition(
            id: try CommandID(ClipboardPanelManifestFactory.pasteEntryCommandIDRaw),
            inputSchema: ClipboardPanelManifestFactory.pasteEntryInputSchema,
            outputSchema: ClipboardPanelManifestFactory.pasteEntryOutputSchema,
            effect: .localMutation
        )
        exportArchiveDefinition = CommandDefinition(
            id: try CommandID(ClipboardPanelManifestFactory.exportArchiveCommandIDRaw),
            inputSchema: ClipboardPanelManifestFactory.emptyInputSchema,
            outputSchema: ClipboardPanelManifestFactory.exportArchiveOutputSchema,
            effect: .pure
        )
        importArchiveDefinition = CommandDefinition(
            id: try CommandID(ClipboardPanelManifestFactory.importArchiveCommandIDRaw),
            inputSchema: ClipboardPanelManifestFactory.importArchiveInputSchema,
            outputSchema: ClipboardPanelManifestFactory.importArchiveOutputSchema,
            effect: .localMutation
        )
        searchDefinition = CommandDefinition(
            id: try CommandID(ClipboardPanelManifestFactory.searchCommandIDRaw),
            inputSchema: ClipboardPanelManifestFactory.searchInputSchema,
            outputSchema: ClipboardPanelManifestFactory.searchOutputSchema,
            effect: .pure
        )
    }

    /// 注册：绑定五项已在清单声明的命令处理器。
    public func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(
            toggleDefinition,
            handler: ClipboardPanelToggleHandler(controller: controller)
        )
        try registrar.command(
            pasteEntryDefinition,
            handler: ClipboardPanelPasteHandler(controller: controller)
        )
        try registrar.command(
            exportArchiveDefinition,
            handler: ClipboardPanelExportHandler(controller: controller)
        )
        try registrar.command(
            importArchiveDefinition,
            handler: ClipboardPanelImportHandler(controller: controller)
        )
        try registrar.command(
            searchDefinition,
            handler: ClipboardPanelSearchHandler(controller: controller)
        )
    }
}

// MARK: - 原生插件本体

/// 剪贴板面板原生插件：激活读一次设置快照 → 解码（非法设置整单
/// 拒绝，激活失败）→ 交控制器按采集开关订阅变化，开启时登记
/// 监听令牌到运行作用域；停用幂等停采集（订阅归零、代次推进），
/// 存储数据与收藏标记保留。真实热键注册归 T27-02 面，本体不注册。
@MainActor
public final class ClipboardPanelNativePlugin: NativePlugin {
    /// 共享控制器实例。
    public let controller: ClipboardPanelController

    /// 已登记到运行作用域的令牌（采集开启时登记，停用时清空本地记账）。
    public private(set) var trackedTokens: [ScopeTrackedToken] = []
    /// 每次激活的运行身份（代次观测）。
    public private(set) var activatedRuntimes: [RuntimeIdentity] = []
    /// 每次停用调用的原因（停用可重复调用）。
    public private(set) var deactivationReasons: [DeactivationReason] = []

    /// 公开构造。
    public init(controller: ClipboardPanelController) {
        self.controller = controller
    }

    /// 激活：读取一次设置快照并解码 → 控制器按采集开关订阅（订阅
    /// 失败结构化拒绝，激活失败且不登记令牌）→ 开启采集时登记
    /// 监听令牌；令牌登记失败时回滚停用控制器后透传错误。
    public func activate(context: any PluginContext) async throws {
        let route = try SettingsRoute(ClipboardPanelManifestFactory.settingsRouteRaw)
        let snapshot = try await context.settings.snapshot(as: route)
        let settings = try ClipboardPanelSettings.decode(values: snapshot.values)
        try controller.activate(collectionEnabled: settings.collectionEnabled)
        if settings.collectionEnabled {
            let token: ScopeTrackedToken
            do {
                token = try ScopeTrackedToken(
                    kind: .listener, identifier: "clipboard-panel-change-observation"
                )
                try await context.scope.track(token: token)
            } catch {
                await controller.deactivate()
                throw error
            }
            trackedTokens.append(token)
        }
        activatedRuntimes.append(context.runtime)
    }

    /// 停用：幂等停采集并记录原因；重复调用不重复取消订阅，
    /// 存储数据保留（由控制器保证）。
    public func deactivate(reason: DeactivationReason) async {
        await controller.deactivate()
        trackedTokens.removeAll()
        deactivationReasons.append(reason)
    }
}
