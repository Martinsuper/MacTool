//
// ManifestContributions.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 清单贡献模型（docs/plugin-development.md 第 5.1 节）：
// - commands：命令 ID、标题、输入/输出 schema（受限 JSON Schema 子集）、
//   可选副作用类别与并发/默认期限；
// - menus：菜单位置 + 引用的命令 ID（必须与同清单命令一致，语义校验）；
// - settings：设置路由命名空间 ID、标题、配置 schema；schema 的 default
//   只作元数据保留，配置层显式应用，校验器绝不自动注入；
// - workflows：声明式工作流贡献，声明工作流定义文件的包内相对路径；
// - 强类型模型：Sendable、Hashable、Codable；解码全部带 JSONPath 抛错。
//

import CoreTypes
import Foundation

// MARK: - 命令贡献

/// 命令呈现模式：用于 Command Palette 与菜单分发提示。
public enum CommandDisplayMode: String, Sendable, Hashable, CaseIterable, Codable {
    case noView
    case view
    case menuBar
}

/// 命令贡献：清单声明的可调用命令及其输入输出契约。
public struct CommandContribution: Sendable, Hashable {
    /// 命令 ID（插件命名空间内唯一）。
    public let id: CommandID
    /// 展示标题（非空）。
    public let title: String
    /// 输入 schema。
    public let inputSchema: JSONSchema
    /// 输出 schema。
    public let outputSchema: JSONSchema
    /// 副作用类别；缺省按宿主策略处理（声明后不得单方面提升为可重试）。
    public let effect: EffectKind?
    /// 默认期限（毫秒）。
    public let timeoutMs: Int?
    /// 该命令的最大并发数。
    public let maxConcurrency: Int?
    /// 命令呈现模式（可选）。
    public let mode: CommandDisplayMode?
    /// 命令副标题（可选，最长 128 码点）。
    public let subtitle: String?
    /// 命令检索关键词（可选，最多 16 项）。
    public let keywords: [String]

    /// 由 JSONValue 解码；path 指向 commands 数组元素。
    public init(json: JSONValue, path: JSONPath) throws {
        _ = try ManifestJSON.object(json, path: path)
        let idRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "id", path: path),
            path: path.appending(key: "id")
        )
        self.id = try ManifestJSON.namespacedID(
            idRaw, role: CommandIDRole.self, path: path.appending(key: "id")
        )
        let titleRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "title", path: path),
            path: path.appending(key: "title")
        )
        guard !titleRaw.isEmpty, titleRaw.unicodeScalars.count <= 128 else {
            throw ManifestValidationIssue(
                path: path.appending(key: "title"),
                code: .invalidValue("title 非空且最长 128 个码点"),
                message: "命令标题必须非空且最长 128 个 Unicode 码点"
            )
        }
        self.title = titleRaw
        self.inputSchema = try Self.parseSchema(
            try ManifestJSON.require(json, "inputSchema", path: path),
            path: path.appending(key: "inputSchema")
        )
        self.outputSchema = try Self.parseSchema(
            try ManifestJSON.require(json, "outputSchema", path: path),
            path: path.appending(key: "outputSchema")
        )
        self.effect = try Self.decodeEffect(json: json, path: path)
        if let timeoutValue = ManifestJSON.optional(json, "timeoutMs") {
            self.timeoutMs = try ManifestJSON.integer(
                timeoutValue, path: path.appending(key: "timeoutMs")
            )
        } else {
            self.timeoutMs = nil
        }
        if let concurrencyValue = ManifestJSON.optional(json, "maxConcurrency") {
            self.maxConcurrency = try ManifestJSON.integer(
                concurrencyValue, path: path.appending(key: "maxConcurrency")
            )
        } else {
            self.maxConcurrency = nil
        }
        self.mode = try Self.decodeDisplayMode(json: json, path: path)
        self.subtitle = try Self.decodeSubtitle(json: json, path: path)
        self.keywords = try Self.decodeKeywords(json: json, path: path)
    }

    private static func decodeEffect(json: JSONValue, path: JSONPath) throws -> EffectKind? {
        guard let effectValue = ManifestJSON.optional(json, "effect") else { return nil }
        let effectRaw = try ManifestJSON.string(
            effectValue, path: path.appending(key: "effect")
        )
        guard let effect = EffectKind(rawValue: effectRaw) else {
            throw ManifestValidationIssue(
                path: path.appending(key: "effect"),
                code: .invalidValue("effect 只允许 pure/localMutation/remoteMutation"),
                message: "未知副作用类别 \(effectRaw)"
            )
        }
        return effect
    }

    private static func decodeDisplayMode(
        json: JSONValue, path: JSONPath
    ) throws -> CommandDisplayMode? {
        guard let value = ManifestJSON.optional(json, "mode") else { return nil }
        let raw = try ManifestJSON.string(value, path: path.appending(key: "mode"))
        guard let mode = CommandDisplayMode(rawValue: raw) else {
            throw ManifestValidationIssue(
                path: path.appending(key: "mode"),
                code: .invalidValue("command.mode 只允许 noView/view/menuBar"),
                message: "未知命令呈现模式 \(raw)"
            )
        }
        return mode
    }

    private static func decodeSubtitle(json: JSONValue, path: JSONPath) throws -> String? {
        guard let value = ManifestJSON.optional(json, "subtitle") else { return nil }
        let raw = try ManifestJSON.string(value, path: path.appending(key: "subtitle"))
        guard !raw.isEmpty, raw.unicodeScalars.count <= 128 else {
            throw ManifestValidationIssue(
                path: path.appending(key: "subtitle"),
                code: .invalidValue("subtitle 非空且最长 128 个码点"),
                message: "命令副标题必须非空且最长 128 个 Unicode 码点"
            )
        }
        return raw
    }

    private static func decodeKeywords(json: JSONValue, path: JSONPath) throws -> [String] {
        guard let value = ManifestJSON.optional(json, "keywords") else { return [] }
        let entries = try ManifestJSON.stringArray(value, path: path.appending(key: "keywords"))
        guard entries.count <= 16 else {
            throw ManifestValidationIssue(
                path: path.appending(key: "keywords"),
                code: .invalidValue("keywords 最多 16 项"),
                message: "命令关键词最多 16 项"
            )
        }
        for (index, item) in entries.enumerated()
        where item.isEmpty || item.unicodeScalars.count > 64 {
            throw ManifestValidationIssue(
                path: path.appending(key: "keywords").appending(index: index),
                code: .invalidValue("keyword 非空且最长 64 码点"),
                message: "命令关键词必须非空且最长 64 个 Unicode 码点"
            )
        }
        return entries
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

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id.rawValue),
            "title": .string(title),
            "inputSchema": inputSchema.jsonRepresentation,
            "outputSchema": outputSchema.jsonRepresentation
        ]
        if let effect { object["effect"] = .string(effect.rawValue) }
        if let timeoutMs { object["timeoutMs"] = .number(.int(Int64(timeoutMs))) }
        if let maxConcurrency { object["maxConcurrency"] = .number(.int(Int64(maxConcurrency))) }
        if let mode { object["mode"] = .string(mode.rawValue) }
        if let subtitle { object["subtitle"] = .string(subtitle) }
        if !keywords.isEmpty { object["keywords"] = .array(keywords.map { .string($0) }) }
        return .object(object)
    }
}

// MARK: - 菜单贡献

/// 菜单贡献：位置 + 引用本清单已声明命令的 ID。
public struct MenuContribution: Sendable, Hashable {
    /// 菜单位置（如 tools）。
    public let location: String
    /// 引用的命令 ID（必须在本清单 commands 中声明，语义校验执行）。
    public let command: CommandID

    /// 由 JSONValue 解码；path 指向 menus 数组元素。
    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let locationRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "location", path: path),
            path: path.appending(key: "location")
        )
        guard !locationRaw.isEmpty, locationRaw.utf8.count <= 64,
            locationRaw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            throw ManifestValidationIssue(
                path: path.appending(key: "location"),
                code: .invalidIdentifier("menu location 非法：\(locationRaw)"),
                message: "菜单位置只允许小写 ASCII 字母、数字与连字符"
            )
        }
        self.location = locationRaw
        let commandRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "command", path: path),
            path: path.appending(key: "command")
        )
        self.command = try ManifestJSON.namespacedID(
            commandRaw, role: CommandIDRole.self, path: path.appending(key: "command")
        )
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        .object([
            "location": .string(location),
            "command": .string(command.rawValue)
        ])
    }
}

// MARK: - 设置贡献

/// 设置贡献：路由命名空间 ID、标题与配置 schema。
public struct SettingsContribution: Sendable, Hashable {
    /// 设置路由命名空间 ID（命名空间格式，插件内唯一）。
    public let route: String
    /// 展示标题（非空）。
    public let title: String
    /// 配置 schema；`default` 仅作元数据，配置层显式应用。
    public let schema: JSONSchema

    /// 由 JSONValue 解码；path 指向 settings 数组元素。
    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let routeRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "route", path: path),
            path: path.appending(key: "route")
        )
        // 路由使用命名空间 ID 格式校验（复用 pluginID 规则）。
        self.route = try ManifestJSON.namespacedID(
            routeRaw, role: PluginIDRole.self, path: path.appending(key: "route")
        ).rawValue
        let titleRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "title", path: path),
            path: path.appending(key: "title")
        )
        guard !titleRaw.isEmpty, titleRaw.unicodeScalars.count <= 128 else {
            throw ManifestValidationIssue(
                path: path.appending(key: "title"),
                code: .invalidValue("title 非空且最长 128 个码点"),
                message: "设置标题必须非空且最长 128 个 Unicode 码点"
            )
        }
        self.title = titleRaw
        do {
            self.schema = try JSONSchema.parse(
                try ManifestJSON.require(json, "schema", path: path),
                path: path.appending(key: "schema")
            )
        } catch let failure as JSONSchemaParseFailure {
            throw ManifestValidationIssue(
                path: failure.path,
                code: .schemaFailure("\(failure)"),
                message: "Schema 子集校验失败：\(failure)"
            )
        }
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        .object([
            "route": .string(route),
            "title": .string(title),
            "schema": schema.jsonRepresentation
        ])
    }
}

// MARK: - 工作流贡献

/// 工作流贡献：声明工作流定义文件的包内相对路径。
public struct WorkflowContribution: Sendable, Hashable {
    /// 工作流定义文件的包内相对路径。
    public let path: String

    /// 由 JSONValue 解码；path 指向 workflows 数组元素。
    public init(json: JSONValue, path: JSONPath) throws {
        let raw = try ManifestJSON.string(
            try ManifestJSON.require(json, "path", path: path),
            path: path.appending(key: "path")
        )
        try PackagePathConfinement.validate(raw, path: path.appending(key: "path"))
        self.path = raw
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        .object(["path": .string(path)])
    }
}

// MARK: - 热键贡献

/// 热键贡献：引用本清单已声明命令与默认快捷键。
public struct HotkeyContribution: Sendable, Hashable {
    public let command: CommandID
    public let defaultShortcut: String

    public init(command: CommandID, defaultShortcut: String) {
        self.command = command
        self.defaultShortcut = defaultShortcut
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let commandRaw = try ManifestJSON.string(
            try ManifestJSON.require(object, "command", path: path),
            path: path.appending(key: "command")
        )
        self.command = try ManifestJSON.namespacedID(
            commandRaw, role: CommandIDRole.self, path: path.appending(key: "command")
        )
        let shortcutRaw = try ManifestJSON.string(
            try ManifestJSON.require(object, "defaultShortcut", path: path),
            path: path.appending(key: "defaultShortcut")
        )
        guard !shortcutRaw.isEmpty, shortcutRaw.unicodeScalars.count <= 64 else {
            throw ManifestValidationIssue(
                path: path.appending(key: "defaultShortcut"),
                code: .invalidValue("defaultShortcut 非空且最长 64 码点"),
                message: "默认快捷键必须非空且最长 64 个 Unicode 码点"
            )
        }
        self.defaultShortcut = shortcutRaw
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "command": .string(command.rawValue),
            "defaultShortcut": .string(defaultShortcut)
        ])
    }
}

// MARK: - 视图贡献

/// 视图容器类型：原生声明式交互视图或宿主托管 WebView。
public enum ViewKind: String, Sendable, Hashable, CaseIterable, Codable {
    case declarative
    case webview
}

/// 托管视图窗口形态。
public enum ViewWindowStyle: String, Sendable, Hashable, CaseIterable, Codable {
    case standard
    case floatingPanel
}

/// 视图窗口选项。
public struct ViewWindowOptions: Sendable, Hashable {
    public let style: ViewWindowStyle?
    public let width: Int?
    public let height: Int?
    public let pinnable: Bool?

    public init(
        style: ViewWindowStyle? = nil,
        width: Int? = nil,
        height: Int? = nil,
        pinnable: Bool? = nil
    ) {
        self.style = style
        self.width = width
        self.height = height
        self.pinnable = pinnable
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        if let styleValue = object["style"] {
            let raw = try ManifestJSON.string(styleValue, path: path.appending(key: "style"))
            guard let parsed = ViewWindowStyle(rawValue: raw) else {
                throw ManifestValidationIssue(
                    path: path.appending(key: "style"),
                    code: .invalidValue("window.style 只允许 standard/floatingPanel"),
                    message: "未知窗口样式 \(raw)"
                )
            }
            self.style = parsed
        } else {
            self.style = nil
        }
        if let widthValue = object["width"] {
            let width = try ManifestJSON.integer(widthValue, path: path.appending(key: "width"))
            guard (200...3840).contains(width) else {
                throw ManifestValidationIssue(
                    path: path.appending(key: "width"),
                    code: .invalidValue("window.width 须在 200...3840 范围内"),
                    message: "窗口宽度须在 200...3840 之间"
                )
            }
            self.width = width
        } else {
            self.width = nil
        }
        if let heightValue = object["height"] {
            let height = try ManifestJSON.integer(heightValue, path: path.appending(key: "height"))
            guard (160...2160).contains(height) else {
                throw ManifestValidationIssue(
                    path: path.appending(key: "height"),
                    code: .invalidValue("window.height 须在 160...2160 范围内"),
                    message: "窗口高度须在 160...2160 之间"
                )
            }
            self.height = height
        } else {
            self.height = nil
        }
        if let pinnableValue = object["pinnable"] {
            self.pinnable = try ManifestJSON.bool(pinnableValue, path: path.appending(key: "pinnable"))
        } else {
            self.pinnable = nil
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [:]
        if let style { object["style"] = .string(style.rawValue) }
        if let width { object["width"] = .number(.int(Int64(width))) }
        if let height { object["height"] = .number(.int(Int64(height))) }
        if let pinnable { object["pinnable"] = .bool(pinnable) }
        return .object(object)
    }
}

/// 视图贡献：声明交互式原生视图或托管 WebView 面板入口。
public struct ViewContribution: Sendable, Hashable {
    public let id: String
    public let title: String
    public let command: CommandID
    public let kind: ViewKind
    public let entry: String?
    public let window: ViewWindowOptions?

    public init(
        id: String,
        title: String,
        command: CommandID,
        kind: ViewKind,
        entry: String? = nil,
        window: ViewWindowOptions? = nil
    ) {
        self.id = id
        self.title = title
        self.command = command
        self.kind = kind
        self.entry = entry
        self.window = window
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let idRaw = try ManifestJSON.string(
            try ManifestJSON.require(object, "id", path: path),
            path: path.appending(key: "id")
        )
        let validID = !idRaw.isEmpty && idRaw.utf8.count <= 64 && idRaw.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".")
        }
        guard validID else {
            throw ManifestValidationIssue(
                path: path.appending(key: "id"),
                code: .invalidIdentifier("view.id 非法：\(idRaw)"),
                message: "视图 ID 只允许 ASCII 字母、数字、.、-、_ 且最长 64 字节"
            )
        }
        self.id = idRaw

        let titleRaw = try ManifestJSON.string(
            try ManifestJSON.require(object, "title", path: path),
            path: path.appending(key: "title")
        )
        guard !titleRaw.isEmpty, titleRaw.unicodeScalars.count <= 128 else {
            throw ManifestValidationIssue(
                path: path.appending(key: "title"),
                code: .invalidValue("title 非空且最长 128 个码点"),
                message: "视图标题必须非空且最长 128 个 Unicode 码点"
            )
        }
        self.title = titleRaw

        let commandRaw = try ManifestJSON.string(
            try ManifestJSON.require(object, "command", path: path),
            path: path.appending(key: "command")
        )
        self.command = try ManifestJSON.namespacedID(
            commandRaw, role: CommandIDRole.self, path: path.appending(key: "command")
        )

        let kindRaw = try ManifestJSON.string(
            try ManifestJSON.require(object, "kind", path: path),
            path: path.appending(key: "kind")
        )
        guard let kind = ViewKind(rawValue: kindRaw) else {
            throw ManifestValidationIssue(
                path: path.appending(key: "kind"),
                code: .invalidValue("view.kind 只允许 declarative/webview"),
                message: "未知视图类型 \(kindRaw)"
            )
        }
        self.kind = kind

        if let entryValue = object["entry"] {
            let entryRaw = try ManifestJSON.string(entryValue, path: path.appending(key: "entry"))
            try PackagePathConfinement.validate(entryRaw, path: path.appending(key: "entry"))
            self.entry = entryRaw
        } else {
            self.entry = nil
        }

        if let windowValue = object["window"] {
            self.window = try ViewWindowOptions(json: windowValue, path: path.appending(key: "window"))
        } else {
            self.window = nil
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "title": .string(title),
            "command": .string(command.rawValue),
            "kind": .string(kind.rawValue)
        ]
        if let entry { object["entry"] = .string(entry) }
        if let window { object["window"] = window.jsonRepresentation }
        return .object(object)
    }
}

// MARK: - MCP 工具贡献

/// MCP 工具贡献：暴露给宿主统一 MCP 网关，调用时路由至对应插件命令。
public struct MCPToolContribution: Sendable, Hashable {
    public let name: String
    public let description: String
    public let command: CommandID
    public let inputSchema: JSONSchema

    public init(name: String, description: String, command: CommandID, inputSchema: JSONSchema) {
        self.name = name
        self.description = description
        self.command = command
        self.inputSchema = inputSchema
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let nameRaw = try ManifestJSON.string(
            try ManifestJSON.require(object, "name", path: path),
            path: path.appending(key: "name")
        )
        let validName = !nameRaw.isEmpty && nameRaw.utf8.count <= 64 && nameRaw.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
        }
        guard validName else {
            throw ManifestValidationIssue(
                path: path.appending(key: "name"),
                code: .invalidIdentifier("mcpTool.name 非法：\(nameRaw)"),
                message: "MCP 工具名只允许 [a-zA-Z0-9_-] 且最长 64 字节"
            )
        }
        self.name = nameRaw

        let descRaw = try ManifestJSON.string(
            try ManifestJSON.require(object, "description", path: path),
            path: path.appending(key: "description")
        )
        guard !descRaw.isEmpty, descRaw.unicodeScalars.count <= 512 else {
            throw ManifestValidationIssue(
                path: path.appending(key: "description"),
                code: .invalidValue("description 非空且最长 512 码点"),
                message: "MCP 工具描述必须非空且最长 512 个 Unicode 码点"
            )
        }
        self.description = descRaw

        let commandRaw = try ManifestJSON.string(
            try ManifestJSON.require(object, "command", path: path),
            path: path.appending(key: "command")
        )
        self.command = try ManifestJSON.namespacedID(
            commandRaw, role: CommandIDRole.self, path: path.appending(key: "command")
        )

        do {
            self.inputSchema = try JSONSchema.parse(
                try ManifestJSON.require(object, "inputSchema", path: path),
                path: path.appending(key: "inputSchema")
            )
        } catch let failure as JSONSchemaParseFailure {
            throw ManifestValidationIssue(
                path: failure.path,
                code: .schemaFailure("\(failure)"),
                message: "Schema 子集校验失败：\(failure)"
            )
        }
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "command": .string(command.rawValue),
            "inputSchema": inputSchema.jsonRepresentation
        ])
    }
}

// MARK: - 贡献集合

/// 清单 contributions：命令、菜单、设置、工作流、热键、视图与 MCP 工具贡献的集合。
public struct ManifestContributions: Sendable, Hashable {
    /// 命令贡献。
    public let commands: [CommandContribution]
    /// 菜单贡献。
    public let menus: [MenuContribution]
    /// 设置贡献。
    public let settings: [SettingsContribution]
    /// 工作流贡献。
    public let workflows: [WorkflowContribution]
    /// 热键贡献。
    public let hotkeys: [HotkeyContribution]
    /// 视图贡献。
    public let views: [ViewContribution]
    /// MCP 工具贡献。
    public let mcpTools: [MCPToolContribution]

    /// 空贡献集合。
    public static let empty = ManifestContributions(
        commands: [], menus: [], settings: [], workflows: [],
        hotkeys: [], views: [], mcpTools: []
    )

    /// 以给定贡献数组构造。
    public init(
        commands: [CommandContribution] = [],
        menus: [MenuContribution] = [],
        settings: [SettingsContribution] = [],
        workflows: [WorkflowContribution] = [],
        hotkeys: [HotkeyContribution] = [],
        views: [ViewContribution] = [],
        mcpTools: [MCPToolContribution] = []
    ) {
        self.commands = commands
        self.menus = menus
        self.settings = settings
        self.workflows = workflows
        self.hotkeys = hotkeys
        self.views = views
        self.mcpTools = mcpTools
    }

    /// 由 JSONValue 解码；path 指向 contributions 对象（缺省为空集合）。
    public init(json: JSONValue?, path: JSONPath) throws {
        guard let json else {
            self = .empty
            return
        }
        let object = try ManifestJSON.object(json, path: path)
        self.commands = try Self.decodeArray(
            object["commands"], elementKey: "commands", path: path
        ) { try CommandContribution(json: $0, path: $1) }
        self.menus = try Self.decodeArray(
            object["menus"], elementKey: "menus", path: path
        ) { try MenuContribution(json: $0, path: $1) }
        self.settings = try Self.decodeArray(
            object["settings"], elementKey: "settings", path: path
        ) { try SettingsContribution(json: $0, path: $1) }
        self.workflows = try Self.decodeArray(
            object["workflows"], elementKey: "workflows", path: path
        ) { try WorkflowContribution(json: $0, path: $1) }
        self.hotkeys = try Self.decodeArray(
            object["hotkeys"], elementKey: "hotkeys", path: path
        ) { try HotkeyContribution(json: $0, path: $1) }
        self.views = try Self.decodeArray(
            object["views"], elementKey: "views", path: path
        ) { try ViewContribution(json: $0, path: $1) }
        self.mcpTools = try Self.decodeArray(
            object["mcpTools"], elementKey: "mcpTools", path: path
        ) { try MCPToolContribution(json: $0, path: $1) }
    }

    private static func decodeArray<Element>(
        _ json: JSONValue?, elementKey: String, path: JSONPath,
        decode: (JSONValue, JSONPath) throws -> Element
    ) throws -> [Element] {
        guard let json else { return [] }
        let entries = try ManifestJSON.array(
            json, path: path.appending(key: elementKey)
        )
        var elements: [Element] = []
        elements.reserveCapacity(entries.count)
        for (index, entry) in entries.enumerated() {
            elements.append(try decode(
                entry, path.appending(key: elementKey).appending(index: index)
            ))
        }
        return elements
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [:]
        if !commands.isEmpty {
            object["commands"] = .array(commands.map(\.jsonRepresentation))
        }
        if !menus.isEmpty { object["menus"] = .array(menus.map(\.jsonRepresentation)) }
        if !settings.isEmpty {
            object["settings"] = .array(settings.map(\.jsonRepresentation))
        }
        if !workflows.isEmpty {
            object["workflows"] = .array(workflows.map(\.jsonRepresentation))
        }
        if !hotkeys.isEmpty {
            object["hotkeys"] = .array(hotkeys.map(\.jsonRepresentation))
        }
        if !views.isEmpty {
            object["views"] = .array(views.map(\.jsonRepresentation))
        }
        if !mcpTools.isEmpty {
            object["mcpTools"] = .array(mcpTools.map(\.jsonRepresentation))
        }
        return .object(object)
    }
}

// MARK: - Codable（经 JSONValue 表示桥接）

extension CommandContribution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try CommandContribution(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension MenuContribution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try MenuContribution(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension SettingsContribution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try SettingsContribution(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension WorkflowContribution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try WorkflowContribution(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension HotkeyContribution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try HotkeyContribution(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension ViewWindowOptions: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try ViewWindowOptions(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension ViewContribution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try ViewContribution(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension MCPToolContribution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try MCPToolContribution(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension ManifestContributions: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try ManifestContributions(
                json: json, path: JSONPath(decoder.codingPath)
            )
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}
