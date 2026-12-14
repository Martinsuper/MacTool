//
// PluginExecutionModels.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 插件执行方式模型（docs/plugin-architecture.md 第 3 节、
// docs/plugin-development.md 第 5.1 节、
// docs/unified-ts-plugin-platform-design.md 第 2 节）：
// - 四种执行方式以强类型枚举区分：inProcess / process / declarative / extensionHost；
//   每种方式只接受自己的字段集合，交叉字段在校验期显式拒绝；
// - process 必须携带 protocolVersion 与非空的按平台/架构入口映射
//   （如 macos-arm64 → bin/macos-arm64/text-tools），路径受包根约束；
// - declarative 无自定义代码入口，只允许关联（workflowPath）或内联
//   （workflowInline）工作流定义；
// - extensionHost 运行于宿主共享 Node.js Extension Host，必须声明 entry
//   并可选声明 webviewRoot（均受包根约束）；
// - 强类型模型：Sendable、Hashable、Codable；解码全部带 JSONPath 抛错。
//

import CoreTypes
import Foundation

// MARK: - inProcess

/// 原生内嵌执行：与宿主共同构建，通过 Swift 协议调用。
public struct InProcessExecution: Sendable, Hashable {
    /// 可选的原生模块标识（如 Swift 类型名）。
    public let module: String?
    /// 可选的入口符号名。
    public let entrySymbol: String?

    public init(module: String? = nil, entrySymbol: String? = nil) {
        self.module = module
        self.entrySymbol = entrySymbol
    }

    /// 入口符号/模块标识格式：Swift 标识符风格（字母或下划线开头，
    /// 其后允许字母、数字、下划线），最长 256 字节。
    static func validateSymbol(_ raw: String, path: JSONPath, field: String) throws {
        if raw.isEmpty {
            throw ManifestValidationIssue(
                path: path, code: .invalidIdentifier("\(field) 为空"),
                message: "\(field) 不能为空"
            )
        }
        if raw.utf8.count > 256 {
            throw ManifestValidationIssue(
                path: path, code: .invalidIdentifier("\(field) 超过 256 字节"),
                message: "\(field) 最长 256 字节"
            )
        }
        let allowed: (Character) -> Bool = { character in
            character == "_" || character.isLetter || character.isNumber
        }
        let first = raw.first!
        guard first == "_" || first.isLetter else {
            throw ManifestValidationIssue(
                path: path,
                code: .invalidIdentifier("\(field) 必须以字母或下划线开头"),
                message: "\(field) 必须以字母或下划线开头：\(raw)"
            )
        }
        if let invalid = raw.first(where: { !allowed($0) }) {
            throw ManifestValidationIssue(
                path: path,
                code: .invalidIdentifier("\(field) 含非法字符 \(invalid)"),
                message: "\(field) 只允许字母、数字与下划线"
            )
        }
    }

    /// 由 JSONValue 解码；path 指向 execution 对象。
    init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        if let moduleValue = object["module"] {
            let raw = try ManifestJSON.string(moduleValue, path: path.appending(key: "module"))
            try Self.validateSymbol(raw, path: path.appending(key: "module"), field: "module")
            self.module = raw
        } else {
            self.module = nil
        }
        if let symbolValue = object["entrySymbol"] {
            let raw = try ManifestJSON.string(symbolValue, path: path.appending(key: "entrySymbol"))
            try Self.validateSymbol(raw, path: path.appending(key: "entrySymbol"), field: "entrySymbol")
            self.entrySymbol = raw
        } else {
            self.entrySymbol = nil
        }
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = ["mode": .string(PluginExecutionMode.inProcess.rawValue)]
        if let module { object["module"] = .string(module) }
        if let entrySymbol { object["entrySymbol"] = .string(entrySymbol) }
        return .object(object)
    }
}

// MARK: - process

/// 独立进程执行：宿主按平台/架构启动入口，JSON-RPC 通信。
public struct ProcessExecution: Sendable, Hashable {
    /// 插件进程通信协议版本。
    public let protocolVersion: ProtocolVersion
    /// 平台/架构 → 入口相对路径映射（如 macos-arm64 → bin/...），不得为空。
    public let entrypoints: [String: String]

    /// 平台键格式：小写 ASCII 字母/数字，以连字符或下划线分段
    /// （如 macos-arm64、macos-x86_64），最长 64 字节。
    static func validatePlatformKey(_ raw: String, path: JSONPath) throws {
        if raw.isEmpty || raw.utf8.count > 64 {
            throw ManifestValidationIssue(
                path: path, code: .invalidIdentifier("入口平台键长度非法"),
                message: "入口平台键非空且最长 64 字节：\"\(raw)\""
            )
        }
        for character in raw {
            let isSeparator = character == "-" || character == "_"
            let allowed = isSeparator
                || (character.isASCII && (character.isLetter || character.isNumber))
            let lowerOK = !character.isLetter || (character.isASCII && character.isLowercase)
            guard allowed, lowerOK else {
                throw ManifestValidationIssue(
                    path: path,
                    code: .invalidIdentifier("入口平台键含非法字符 \(character)"),
                    message: "入口平台键只允许小写 ASCII 字母、数字、连字符与下划线：\"\(raw)\""
                )
            }
        }
        let separators: Set<Character> = ["-", "_"]
        if let first = raw.first, separators.contains(first),
            let last = raw.last, separators.contains(last) || raw.contains("--") || raw.contains("__") {
            throw ManifestValidationIssue(
                path: path, code: .invalidIdentifier("入口平台键分段非法"),
                message: "入口平台键不得以分隔符开头/结尾或含连续分隔符：\"\(raw)\""
            )
        }
    }

    /// 由 JSONValue 解码；path 指向 execution 对象。
    init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let versionRaw = try ManifestJSON.integer(
            try ManifestJSON.require(object, "protocolVersion", path: path),
            path: path.appending(key: "protocolVersion")
        )
        self.protocolVersion = try ManifestJSON.protocolVersion(
            versionRaw, path: path.appending(key: "protocolVersion")
        )

        guard let entrypointsValue = object["entrypoints"] else {
            throw ManifestValidationIssue(
                path: path.appending(key: "entrypoints"),
                code: .missingEntrypoint("process 执行缺少 entrypoints 映射"),
                message: "process 执行必须声明 entrypoints 映射"
            )
        }
        let entrypointsJSON = try ManifestJSON.object(
            entrypointsValue, path: path.appending(key: "entrypoints")
        )
        guard !entrypointsJSON.isEmpty else {
            throw ManifestValidationIssue(
                path: path.appending(key: "entrypoints"),
                code: .missingEntrypoint("entrypoints 映射为空"),
                message: "process 执行的 entrypoints 不得为空"
            )
        }
        var entrypoints: [String: String] = [:]
        for (key, value) in entrypointsJSON.sorted(by: { $0.key < $1.key }) {
            let keyPath = path.appending(key: "entrypoints").appending(key: key)
            try Self.validatePlatformKey(key, path: keyPath)
            let rawPath = try ManifestJSON.string(value, path: keyPath)
            try PackagePathConfinement.validate(rawPath, path: keyPath)
            entrypoints[key] = rawPath
        }
        self.entrypoints = entrypoints
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        .object([
            "mode": .string(PluginExecutionMode.process.rawValue),
            "protocolVersion": .number(.int(Int64(protocolVersion.major))),
            "entrypoints": .object(entrypoints.mapValues { .string($0) })
        ])
    }
}

// MARK: - declarative

/// 声明式执行：无自定义代码入口，宿主按冻结工作流规范解释执行。
public struct DeclarativeExecution: Sendable, Hashable {
    /// 关联工作流定义的包内相对路径（如 workflows/main.json）。
    public let workflowPath: String?
    /// 内联工作流定义。
    public let workflowInline: WorkflowDefinition?

    /// 由 JSONValue 解码；path 指向 execution 对象。
    init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        if let pathValue = object["workflowPath"] {
            let raw = try ManifestJSON.string(pathValue, path: path.appending(key: "workflowPath"))
            try PackagePathConfinement.validate(raw, path: path.appending(key: "workflowPath"))
            self.workflowPath = raw
        } else {
            self.workflowPath = nil
        }
        if let inlineValue = object["workflowInline"] {
            self.workflowInline = try WorkflowDefinition(
                json: inlineValue, path: path.appending(key: "workflowInline")
            )
        } else {
            self.workflowInline = nil
        }
        if workflowPath == nil && workflowInline == nil {
            throw ManifestValidationIssue(
                path: path,
                code: .missingEntrypoint("declarative 执行缺少工作流定义"),
                message: "declarative 执行必须提供 workflowPath 或 workflowInline"
            )
        }
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "mode": .string(PluginExecutionMode.declarative.rawValue)
        ]
        if let workflowPath { object["workflowPath"] = .string(workflowPath) }
        if let workflowInline { object["workflowInline"] = workflowInline.jsonRepresentation }
        return .object(object)
    }
}

// MARK: - extensionHost

/// 共享 Node.js Extension Host 执行：统一 TypeScript/ESM 插件入口。
public struct ExtensionHostExecution: Sendable, Hashable {
    /// 主入口模块相对路径（如 dist/index.mjs），受包根约束。
    public let entry: String
    /// 可选托管 WebView 静态资源根目录（如 dist/web），受包根约束。
    public let webviewRoot: String?

    public init(entry: String, webviewRoot: String? = nil) {
        self.entry = entry
        self.webviewRoot = webviewRoot
    }

    /// 由 JSONValue 解码；path 指向 execution 对象。
    init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let entryRaw = try ManifestJSON.string(
            try ManifestJSON.require(object, "entry", path: path),
            path: path.appending(key: "entry")
        )
        try PackagePathConfinement.validate(entryRaw, path: path.appending(key: "entry"))
        self.entry = entryRaw

        if let webviewValue = object["webviewRoot"] {
            let webviewRaw = try ManifestJSON.string(
                webviewValue, path: path.appending(key: "webviewRoot")
            )
            try PackagePathConfinement.validate(
                webviewRaw, path: path.appending(key: "webviewRoot")
            )
            self.webviewRoot = webviewRaw
        } else {
            self.webviewRoot = nil
        }
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "mode": .string(PluginExecutionMode.extensionHost.rawValue),
            "entry": .string(entry)
        ]
        if let webviewRoot { object["webviewRoot"] = .string(webviewRoot) }
        return .object(object)
    }
}

// MARK: - 执行方式枚举

/// 清单中的执行方式模式名。
public enum PluginExecutionMode: String, Sendable, Hashable, CaseIterable {
    case inProcess
    case process
    case declarative
    case extensionHost
}

/// 插件执行方式：强类型区分四种执行边界。
public enum PluginExecution: Sendable, Hashable {
    case inProcess(InProcessExecution)
    case process(ProcessExecution)
    case declarative(DeclarativeExecution)
    case extensionHost(ExtensionHostExecution)

    /// 由 JSONValue 解码；path 指向 execution 对象。
    init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let modeRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "mode", path: path),
            path: path.appending(key: "mode")
        )
        guard let mode = PluginExecutionMode(rawValue: modeRaw) else {
            throw ManifestValidationIssue(
                path: path.appending(key: "mode"),
                code: .invalidValue("mode 只允许 inProcess/process/declarative/extensionHost"),
                message: "未知执行方式 \(modeRaw)"
            )
        }
        // 交叉字段：不属于该方式的键显式拒绝。
        let allowed: Set<String>
        switch mode {
        case .inProcess:
            allowed = ["mode", "module", "entrySymbol"]
        case .process:
            allowed = ["mode", "protocolVersion", "entrypoints"]
        case .declarative:
            allowed = ["mode", "workflowPath", "workflowInline"]
        case .extensionHost:
            allowed = ["mode", "entry", "webviewRoot"]
        }
        for key in object.keys where !allowed.contains(key) {
            throw ManifestValidationIssue(
                path: path.appending(key: key),
                code: .fieldNotAllowedForMode("\(key) 不适用于执行方式 \(modeRaw)"),
                message: "\(key) 不适用于执行方式 \(modeRaw)"
            )
        }
        switch mode {
        case .inProcess:
            self = .inProcess(try InProcessExecution(json: json, path: path))
        case .process:
            self = .process(try ProcessExecution(json: json, path: path))
        case .declarative:
            self = .declarative(try DeclarativeExecution(json: json, path: path))
        case .extensionHost:
            self = .extensionHost(try ExtensionHostExecution(json: json, path: path))
        }
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        switch self {
        case .inProcess(let execution): return execution.jsonRepresentation
        case .process(let execution): return execution.jsonRepresentation
        case .declarative(let execution): return execution.jsonRepresentation
        case .extensionHost(let execution): return execution.jsonRepresentation
        }
    }
}

// MARK: - Codable（经 JSONValue 表示桥接）

extension PluginExecution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try PluginExecution(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension InProcessExecution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try InProcessExecution(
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

extension ProcessExecution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try ProcessExecution(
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

extension ExtensionHostExecution: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try ExtensionHostExecution(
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
