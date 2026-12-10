//
// PluginManifest.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 插件清单顶层模型（docs/plugin-development.md 第 5.1 节）：
// - manifestVersion = 1；身份（id/name/version）、宿主 API 兼容范围、
//   执行方式、平台要求、激活事件、能力、依赖、服务提供与贡献；
// - 结构校验由冻结 JSON Schema 承担，类型校验由本模型承担，语义校验
//   （引用、冲突、路径与入口）由 ManifestValidator 承担；
// - 强类型模型：Sendable、Hashable、Codable；解码全部带 JSONPath 抛错。
//

import CoreTypes
import Foundation

/// 版本化插件清单（manifestVersion = 1）。
public struct PluginManifest: Sendable, Hashable {
    /// 清单 schema 版本；当前冻结值为 1。
    public let manifestVersion: Int
    /// 插件稳定命名空间 ID。
    public let id: PluginID
    /// 展示名称（非空，最长 64 个码点）。
    public let name: String
    /// 插件版本。
    public let version: SemanticVersion
    /// 兼容的宿主 API 版本范围（如 ">=1.0.0 <2.0.0"）。
    public let hostAPI: VersionRange
    /// 执行方式（inProcess / process / declarative）。
    public let execution: PluginExecution
    /// 平台要求（可选）。
    public let platform: PlatformRequirement?
    /// 激活事件（可选；缺省不自动激活）。
    public let activation: [ActivationEvent]
    /// 系统能力声明（可选）。
    public let capabilities: [CapabilityDeclaration]
    /// 服务依赖（可选）。
    public let requires: [ServiceRequirement]
    /// 服务提供（可选）。
    public let provides: [ServiceProviding]
    /// 贡献（命令/菜单/设置/工作流；缺省为空集合）。
    public let contributions: ManifestContributions

    /// 由 JSONValue 解码；path 指向清单根对象。
    /// 结构与子集约束已由冻结 Schema 校验，此处做强类型解码。
    public init(json: JSONValue, path: JSONPath = .root) throws {
        let version = try ManifestJSON.integer(
            try ManifestJSON.require(json, "manifestVersion", path: path),
            path: path.appending(key: "manifestVersion")
        )
        self.manifestVersion = version

        let idRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "id", path: path),
            path: path.appending(key: "id")
        )
        self.id = try ManifestJSON.namespacedID(
            idRaw, role: PluginIDRole.self, path: path.appending(key: "id")
        )

        let nameRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "name", path: path),
            path: path.appending(key: "name")
        )
        guard !nameRaw.isEmpty, nameRaw.unicodeScalars.count <= 64 else {
            throw ManifestValidationIssue(
                path: path.appending(key: "name"),
                code: .invalidValue("name 非空且最长 64 个码点"),
                message: "插件名称必须非空且最长 64 个 Unicode 码点"
            )
        }
        self.name = nameRaw

        let versionRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "version", path: path),
            path: path.appending(key: "version")
        )
        self.version = try ManifestJSON.semanticVersion(
            versionRaw, path: path.appending(key: "version")
        )

        let hostAPIRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "hostAPI", path: path),
            path: path.appending(key: "hostAPI")
        )
        self.hostAPI = try ManifestJSON.versionRange(
            hostAPIRaw, path: path.appending(key: "hostAPI")
        )

        self.execution = try PluginExecution(
            json: try ManifestJSON.require(json, "execution", path: path),
            path: path.appending(key: "execution")
        )

        if let platformValue = ManifestJSON.optional(json, "platform") {
            self.platform = try PlatformRequirement(
                json: platformValue, path: path.appending(key: "platform")
            )
        } else {
            self.platform = nil
        }

        if let activationValue = ManifestJSON.optional(json, "activation") {
            let entries = try ManifestJSON.stringArray(
                activationValue, path: path.appending(key: "activation")
            )
            var events: [ActivationEvent] = []
            for (index, entry) in entries.enumerated() {
                events.append(try ActivationEvent(
                    parsing: entry,
                    path: path.appending(key: "activation").appending(index: index)
                ))
            }
            self.activation = events
        } else {
            self.activation = []
        }

        if let capabilitiesValue = ManifestJSON.optional(json, "capabilities") {
            let entries = try ManifestJSON.array(
                capabilitiesValue, path: path.appending(key: "capabilities")
            )
            var declarations: [CapabilityDeclaration] = []
            for (index, entry) in entries.enumerated() {
                declarations.append(try CapabilityDeclaration(
                    json: entry,
                    path: path.appending(key: "capabilities").appending(index: index)
                ))
            }
            self.capabilities = declarations
        } else {
            self.capabilities = []
        }

        if let requiresValue = ManifestJSON.optional(json, "requires") {
            let entries = try ManifestJSON.array(
                requiresValue, path: path.appending(key: "requires")
            )
            var requirements: [ServiceRequirement] = []
            for (index, entry) in entries.enumerated() {
                requirements.append(try ServiceRequirement(
                    json: entry,
                    path: path.appending(key: "requires").appending(index: index)
                ))
            }
            self.requires = requirements
        } else {
            self.requires = []
        }

        if let providesValue = ManifestJSON.optional(json, "provides") {
            let entries = try ManifestJSON.array(
                providesValue, path: path.appending(key: "provides")
            )
            var provisions: [ServiceProviding] = []
            for (index, entry) in entries.enumerated() {
                provisions.append(try ServiceProviding(
                    json: entry,
                    path: path.appending(key: "provides").appending(index: index)
                ))
            }
            self.provides = provisions
        } else {
            self.provides = []
        }

        self.contributions = try ManifestContributions(
            json: ManifestJSON.optional(json, "contributions"),
            path: path.appending(key: "contributions")
        )
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "manifestVersion": .number(.int(Int64(manifestVersion))),
            "id": .string(id.rawValue),
            "name": .string(name),
            "version": .string(version.description),
            "hostAPI": .string(hostAPI.description),
            "execution": execution.jsonRepresentation
        ]
        if let platform { object["platform"] = platform.jsonRepresentation }
        if !activation.isEmpty {
            object["activation"] = .array(activation.map(\.jsonRepresentation))
        }
        if !capabilities.isEmpty {
            object["capabilities"] = .array(capabilities.map(\.jsonRepresentation))
        }
        if !requires.isEmpty {
            object["requires"] = .array(requires.map(\.jsonRepresentation))
        }
        if !provides.isEmpty {
            object["provides"] = .array(provides.map(\.jsonRepresentation))
        }
        let contributionsJSON = contributions.jsonRepresentation
        if case .object(let entries) = contributionsJSON, !entries.isEmpty {
            object["contributions"] = contributionsJSON
        }
        return .object(object)
    }
}

extension PluginManifest: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try PluginManifest(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}
