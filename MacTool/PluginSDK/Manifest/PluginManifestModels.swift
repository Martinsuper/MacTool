//
// PluginManifestModels.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 版本化插件清单模型（docs/plugin-development.md 第 5.1 节、
// docs/plugin-architecture.md 第 2 节）：
// - manifestVersion = 1；清单声明身份、版本、兼容范围、执行入口、
//   平台要求、激活事件、能力、依赖与服务提供；
// - ID 校验复用 CoreTypes（PluginID/CommandID/ProviderID/ContractID/
//   CapabilityID），版本复用 SemanticVersion/VersionRange/ProtocolVersion；
// - 强类型模型：Sendable、Hashable、Codable；解码全部带 JSONPath 抛错，
//   绝不使用 fatalError/precondition 处理插件输入。
//

import CoreTypes
import Foundation

/// 清单版本常量：当前冻结规范为 1。
public enum ManifestSpecVersion {
    /// 冻结的清单 schema 版本。
    public static let v1 = 1
}

// MARK: - 平台要求

/// 插件运行的平台要求（如 os: "macos"、minimumVersion: "14.0"）。
public struct PlatformRequirement: Sendable, Hashable {
    /// 平台名（小写 ASCII 字母）。
    public let os: String
    /// 最低系统版本字符串（如 "14.0"）。
    public let minimumVersion: String?

    /// 由 JSONValue 解码；path 指向 platform 对象。
    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let osRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "os", path: path),
            path: path.appending(key: "os")
        )
        guard !osRaw.isEmpty, osRaw.utf8.count <= 32,
            osRaw.allSatisfy({ $0.isASCII && $0.isLowercase }) else {
            throw ManifestValidationIssue(
                path: path.appending(key: "os"),
                code: .invalidIdentifier("platform.os 非法：\(osRaw)"),
                message: "platform.os 只允许小写 ASCII 字母且最长 32 字节"
            )
        }
        self.os = osRaw
        if let minimumValue = ManifestJSON.optional(json, "minimumVersion") {
            let raw = try ManifestJSON.string(
                minimumValue, path: path.appending(key: "minimumVersion")
            )
            guard !raw.isEmpty, raw.utf8.count <= 32,
                raw.allSatisfy({ $0.isNumber || $0 == "." }),
                !raw.hasPrefix("."), !raw.hasSuffix("."), !raw.contains("..") else {
                throw ManifestValidationIssue(
                    path: path.appending(key: "minimumVersion"),
                    code: .invalidValue("minimumVersion 非法：\(raw)"),
                    message: "minimumVersion 只允许数字与点号的版本串"
                )
            }
            self.minimumVersion = raw
        } else {
            self.minimumVersion = nil
        }
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = ["os": .string(os)]
        if let minimumVersion { object["minimumVersion"] = .string(minimumVersion) }
        return .object(object)
    }
}

// MARK: - 激活事件

/// 激活事件：宿主按这些规则决定何时创建插件实例。
public enum ActivationEvent: Sendable, Hashable {
    /// 命令触发激活：onCommand:<CommandID>。
    case onCommand(CommandID)
    /// 服务契约触发激活：onService:<ServiceContractID>。
    case onService(ServiceContractID)
    /// 宿主启动即激活（持续监听型插件）。
    case onStartup

    /// 由原始字符串解析；path 指向 activation 数组元素。
    public init(parsing raw: String, path: JSONPath) throws {
        if raw == "onStartup" {
            self = .onStartup
            return
        }
        if raw.hasPrefix("onCommand:") {
            let idPart = String(raw.dropFirst("onCommand:".count))
            guard !idPart.isEmpty else {
                throw Self.invalid(raw, path: path)
            }
            self = .onCommand(
                try ManifestJSON.namespacedID(
                    idPart, role: CommandIDRole.self, path: path
                )
            )
            return
        }
        if raw.hasPrefix("onService:") {
            let idPart = String(raw.dropFirst("onService:".count))
            guard !idPart.isEmpty else {
                throw Self.invalid(raw, path: path)
            }
            self = .onService(
                try ManifestJSON.namespacedID(
                    idPart, role: ServiceContractIDRole.self, path: path
                )
            )
            return
        }
        throw Self.invalid(raw, path: path)
    }

    private static func invalid(_ raw: String, path: JSONPath) -> ManifestValidationIssue {
        ManifestValidationIssue(
            path: path,
            code: .invalidIdentifier("activation 事件非法：\(raw)"),
            message: "激活事件只允许 onStartup、onCommand:<CommandID> 或 "
                + "onService:<ServiceContractID>：\"\(raw)\""
        )
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        switch self {
        case .onCommand(let id): return .string("onCommand:\(id.rawValue)")
        case .onService(let id): return .string("onService:\(id.rawValue)")
        case .onStartup: return .string("onStartup")
        }
    }
}

// MARK: - 能力声明

/// 插件申请的系统能力声明：ID、用途与可选目的地限制。
public struct CapabilityDeclaration: Sendable, Hashable {
    /// 能力 ID（如 clipboard.write）。
    public let id: CapabilityID
    /// 用途说明（非空）。
    public let purpose: String
    /// 可选的网络/系统目的地限制（如允许的域名）。
    public let destinations: [String]

    /// 由 JSONValue 解码；path 指向 capabilities 数组元素。
    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let idRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "id", path: path),
            path: path.appending(key: "id")
        )
        self.id = try ManifestJSON.namespacedID(
            idRaw, role: CapabilityIDRole.self, path: path.appending(key: "id")
        )
        let purposeRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "purpose", path: path),
            path: path.appending(key: "purpose")
        )
        guard !purposeRaw.isEmpty, purposeRaw.unicodeScalars.count <= 256 else {
            throw ManifestValidationIssue(
                path: path.appending(key: "purpose"),
                code: .invalidValue("purpose 非空且最长 256 个码点"),
                message: "能力用途说明必须非空且最长 256 个 Unicode 码点"
            )
        }
        self.purpose = purposeRaw
        if let destinationsValue = ManifestJSON.optional(json, "destinations") {
            let entries = try ManifestJSON.stringArray(
                destinationsValue, path: path.appending(key: "destinations")
            )
            guard entries.count <= 64 else {
                throw ManifestValidationIssue(
                    path: path.appending(key: "destinations"),
                    code: .invalidValue("destinations 最多 64 项"),
                    message: "能力目的地限制最多 64 项"
                )
            }
            self.destinations = entries
        } else {
            self.destinations = []
        }
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id.rawValue),
            "purpose": .string(purpose)
        ]
        if !destinations.isEmpty {
            object["destinations"] = .array(destinations.map { .string($0) })
        }
        return .object(object)
    }
}

// MARK: - 依赖声明

/// 插件依赖的服务契约：ID、版本范围与是否可选。
public struct ServiceRequirement: Sendable, Hashable {
    /// 依赖的服务契约 ID。
    public let contract: ServiceContractID
    /// 可接受的契约版本范围。
    public let versionRange: VersionRange
    /// 是否可选：可选缺失只影响相应能力。
    public let optional: Bool

    /// 由 JSONValue 解码；path 指向 requires 数组元素。
    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let contractRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "contract", path: path),
            path: path.appending(key: "contract")
        )
        self.contract = try ManifestJSON.namespacedID(
            contractRaw, role: ServiceContractIDRole.self,
            path: path.appending(key: "contract")
        )
        let rangeRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "versionRange", path: path),
            path: path.appending(key: "versionRange")
        )
        self.versionRange = try ManifestJSON.versionRange(
            rangeRaw, path: path.appending(key: "versionRange")
        )
        if let optionalValue = ManifestJSON.optional(json, "optional") {
            self.optional = try ManifestJSON.bool(
                optionalValue, path: path.appending(key: "optional")
            )
        } else {
            self.optional = false
        }
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "contract": .string(contract.rawValue),
            "versionRange": .string(versionRange.description)
        ]
        if optional { object["optional"] = .bool(true) }
        return .object(object)
    }
}

// MARK: - 服务提供声明

/// 插件提供服务契约：契约 ID、契约版本、Provider 自身 ID 与所需能力。
public struct ServiceProviding: Sendable, Hashable {
    /// 提供的服务契约 ID。
    public let contract: ServiceContractID
    /// 契约版本（本实现遵循的精确契约版本）。
    public let contractVersion: SemanticVersion
    /// Provider 自身 ID。
    public let providerID: ProviderID
    /// 该 Provider 运行所需的能力 ID（必须在 capabilities 中声明）。
    public let capabilities: [CapabilityID]

    /// 由 JSONValue 解码；path 指向 provides 数组元素。
    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ManifestJSON.object(json, path: path)
        let contractRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "contract", path: path),
            path: path.appending(key: "contract")
        )
        self.contract = try ManifestJSON.namespacedID(
            contractRaw, role: ServiceContractIDRole.self,
            path: path.appending(key: "contract")
        )
        let versionRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "contractVersion", path: path),
            path: path.appending(key: "contractVersion")
        )
        self.contractVersion = try ManifestJSON.semanticVersion(
            versionRaw, path: path.appending(key: "contractVersion")
        )
        let providerRaw = try ManifestJSON.string(
            try ManifestJSON.require(json, "providerID", path: path),
            path: path.appending(key: "providerID")
        )
        self.providerID = try ManifestJSON.namespacedID(
            providerRaw, role: ProviderIDRole.self,
            path: path.appending(key: "providerID")
        )
        if let capabilitiesValue = ManifestJSON.optional(json, "capabilities") {
            let entries = try ManifestJSON.stringArray(
                capabilitiesValue, path: path.appending(key: "capabilities")
            )
            var capabilityIDs: [CapabilityID] = []
            for (index, entry) in entries.enumerated() {
                capabilityIDs.append(try ManifestJSON.namespacedID(
                    entry, role: CapabilityIDRole.self,
                    path: path.appending(key: "capabilities").appending(index: index)
                ))
            }
            self.capabilities = capabilityIDs
        } else {
            self.capabilities = []
        }
    }

    /// JSON 表示（encode / Codable 唯一来源）。
    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "contract": .string(contract.rawValue),
            "contractVersion": .string(contractVersion.description),
            "providerID": .string(providerID.rawValue)
        ]
        if !capabilities.isEmpty {
            object["capabilities"] = .array(capabilities.map { .string($0.rawValue) })
        }
        return .object(object)
    }
}

// MARK: - Codable（经 JSONValue 表示桥接）

extension PlatformRequirement: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try PlatformRequirement(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension ActivationEvent: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        do {
            self = try ActivationEvent(parsing: raw, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension CapabilityDeclaration: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try CapabilityDeclaration(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension ServiceRequirement: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try ServiceRequirement(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension ServiceProviding: Codable {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        do {
            self = try ServiceProviding(json: json, path: JSONPath(decoder.codingPath))
        } catch let issue as ManifestValidationIssue {
            throw issue.asDecodingError(with: decoder.codingPath)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}
