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

    /// 由 JSONValue 解码；path 指向 commands 数组元素。
    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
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
        if let effectValue = ManifestJSON.optional(json, "effect") {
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
            self.effect = effect
        } else {
            self.effect = nil
        }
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

// MARK: - 贡献集合

/// 清单 contributions：命令、菜单、设置与工作流贡献的集合。
public struct ManifestContributions: Sendable, Hashable {
    /// 命令贡献。
    public let commands: [CommandContribution]
    /// 菜单贡献。
    public let menus: [MenuContribution]
    /// 设置贡献。
    public let settings: [SettingsContribution]
    /// 工作流贡献。
    public let workflows: [WorkflowContribution]

    /// 空贡献集合。
    public static let empty = ManifestContributions(
        commands: [], menus: [], settings: [], workflows: []
    )

    /// 以给定贡献数组构造。
    public init(
        commands: [CommandContribution] = [],
        menus: [MenuContribution] = [],
        settings: [SettingsContribution] = [],
        workflows: [WorkflowContribution] = []
    ) {
        self.commands = commands
        self.menus = menus
        self.settings = settings
        self.workflows = workflows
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
