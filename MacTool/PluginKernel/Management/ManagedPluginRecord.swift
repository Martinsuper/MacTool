//
// ManagedPluginRecord.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 插件管理记录（T31，docs/plugin-implementation-tasks.md T31、
// docs/plugin-architecture.md 第 5、8、10 节）：
// - 记录是纯值类型且只含可持久化意图：插件 ID、活动版本、启用意图、
//   已授权能力快照、配置元数据、记录模式版本与更新时间戳；绝不包含
//   会话/代次/操作/资源租约等运行时句柄，重启后不恢复失效运行态；
// - 配置元数据仅限 JSON 对象形态，且拒绝疑似密钥键名与密钥值形态
//   （与 PlatformServices 诊断脱敏器同一思想，但内核不依赖平台服务，
//   故在本模块内以等价规则复刻）：密钥必须存入凭据设施，管理数据
//   只允许保存引用（如 credentialRef）；
// - 序列化键集固定（见 serializedKeys），以测试白名单断言锁定，
//   新增字段必须同时更新键集、解码校验与白名单测试。
//
// 密钥形态正则均为编译期常量，构造失败属编程错误而非运行时输入，故豁免 force_try。
// swiftlint:disable force_try

import Foundation
import PluginSDK

/// 插件管理数据损坏类别：诊断错误只携带类别、字节数与期望模式版本，
/// 绝不回显原始内容（docs/plugin-sdk-protocol.md 第 12 节）。
public enum PluginManagementCorruptionCategory: String, Sendable, Equatable, CaseIterable {
    /// 字节不可解码（非法 UTF-8、语法错误、超出严格 JSON 界限等）。
    case undecodable
    /// 可解码但形态非法（缺失/多余键、类型不符、字段校验失败等）。
    case invalidShape
    /// 模式版本高于本实现支持值（未来版本数据）。
    case unsupportedSchemaVersion
    /// 持久化记录中同一插件 ID 出现多次。
    case duplicatePluginID
}

/// 插件管理数据损坏诊断：仅含字节数、失败类别与期望模式版本。
public struct PluginManagementCorruptionDiagnostic: Error, Sendable, Equatable, CustomStringConvertible {
    /// 损坏数据的字节数。
    public let byteCount: Int
    /// 失败类别。
    public let category: PluginManagementCorruptionCategory
    /// 本实现期望（支持）的模式版本。
    public let expectedSchemaVersion: Int

    /// 公开构造。
    public init(
        byteCount: Int,
        category: PluginManagementCorruptionCategory,
        expectedSchemaVersion: Int
    ) {
        self.byteCount = byteCount
        self.category = category
        self.expectedSchemaVersion = expectedSchemaVersion
    }

    /// 映射为结构化 `PluginError`（kind: invalidState）；消息与 details
    /// 只含字节数、类别与期望模式版本，不回显任何原始内容。
    public func pluginError() -> PluginError {
        PluginError.invalidState(
            "插件管理数据已损坏（类别 \(category.rawValue)，字节数 \(byteCount)），拒绝覆盖",
            details: .object([
                "byteCount": .number(.int(Int64(byteCount))),
                "category": .string(category.rawValue),
                "expectedSchemaVersion": .number(.int(Int64(expectedSchemaVersion)))
            ])
        )
    }

    public var description: String {
        "PluginManagementCorruptionDiagnostic(byteCount: \(byteCount), "
            + "category: \(category.rawValue), "
            + "expectedSchemaVersion: \(expectedSchemaVersion))"
    }
}

/// 持久化记录解码失败（内部）：只携带损坏类别，供存储层组装诊断。
enum PluginManagementDecodeFailure: Error {
    case category(PluginManagementCorruptionCategory)
}

/// 插件管理记录：可持久化意图的不可变值类型（不含任何运行句柄）。
public struct ManagedPluginRecord: Sendable, Hashable {
    /// 当前支持的记录模式版本。
    public static let currentSchemaVersion = 1

    /// 插件稳定命名空间 ID。
    public let pluginID: PluginID
    /// 当前活动版本（用户意图指向的版本，非运行实例版本）。
    public let activeVersion: SemanticVersion
    /// 启用意图（用户意图，非运行状态；运行态由生命周期层另行管理）。
    public let enabledIntent: Bool
    /// 已授权能力集合快照（用户授权意图，序列化时按 ID 排序）。
    public let grantedCapabilities: Set<CapabilityID>
    /// 配置元数据：仅 JSON 对象形态，禁止疑似密钥内容（只保存引用）。
    public let configurationMetadata: JSONValue
    /// 记录模式版本；当前只支持 `currentSchemaVersion`。
    public let schemaVersion: Int
    /// 最后更新时间（注入时钟毫秒，由存储层在变更时刷新）。
    public let updatedAtMilliseconds: Int64

    /// 序列化键集白名单（精确集合；解码时多余或缺失键均视为形态非法）。
    static let serializedKeys: Set<String> = [
        "activeVersion",
        "configurationMetadata",
        "enabledIntent",
        "grantedCapabilities",
        "pluginID",
        "schemaVersion",
        "updatedAtMilliseconds"
    ]

    /// 公开构造：校验模式版本、时间戳与配置元数据形态，
    /// 非法输入抛 `PluginError`（kind: invalidState），绝不产生
    /// 可持久化的非法记录。
    public init(
        pluginID: PluginID,
        activeVersion: SemanticVersion,
        enabledIntent: Bool,
        grantedCapabilities: Set<CapabilityID>,
        configurationMetadata: JSONValue,
        schemaVersion: Int = ManagedPluginRecord.currentSchemaVersion,
        updatedAtMilliseconds: Int64
    ) throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw PluginError.invalidState(
                "插件管理记录模式版本不受支持：\(schemaVersion)"
                    + "（当前支持 \(Self.currentSchemaVersion)）"
            )
        }
        guard updatedAtMilliseconds >= 0 else {
            throw PluginError.invalidState("插件管理记录更新时间戳非法（负毫秒）")
        }
        try Self.validateConfigurationMetadata(configurationMetadata)
        self.pluginID = pluginID
        self.activeVersion = activeVersion
        self.enabledIntent = enabledIntent
        self.grantedCapabilities = grantedCapabilities
        self.configurationMetadata = configurationMetadata
        self.schemaVersion = schemaVersion
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }

    /// 内部构造：跳过校验，仅供存储层在已校验副本上刷新时间戳、
    /// 切换字段及完成解码校验后组装记录时使用（模块内可见）。
    init(
        uncheckedPluginID pluginID: PluginID,
        activeVersion: SemanticVersion,
        enabledIntent: Bool,
        grantedCapabilities: Set<CapabilityID>,
        configurationMetadata: JSONValue,
        schemaVersion: Int,
        updatedAtMilliseconds: Int64
    ) {
        self.pluginID = pluginID
        self.activeVersion = activeVersion
        self.enabledIntent = enabledIntent
        self.grantedCapabilities = grantedCapabilities
        self.configurationMetadata = configurationMetadata
        self.schemaVersion = schemaVersion
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }

    /// 复制并替换启用意图（时间戳由存储层另行刷新）。
    func withEnabledIntent(_ enabledIntent: Bool) -> ManagedPluginRecord {
        ManagedPluginRecord(
            uncheckedPluginID: pluginID,
            activeVersion: activeVersion,
            enabledIntent: enabledIntent,
            grantedCapabilities: grantedCapabilities,
            configurationMetadata: configurationMetadata,
            schemaVersion: schemaVersion,
            updatedAtMilliseconds: updatedAtMilliseconds
        )
    }

    /// 复制并替换活动版本（时间戳由存储层另行刷新）。
    func withActiveVersion(_ activeVersion: SemanticVersion) -> ManagedPluginRecord {
        ManagedPluginRecord(
            uncheckedPluginID: pluginID,
            activeVersion: activeVersion,
            enabledIntent: enabledIntent,
            grantedCapabilities: grantedCapabilities,
            configurationMetadata: configurationMetadata,
            schemaVersion: schemaVersion,
            updatedAtMilliseconds: updatedAtMilliseconds
        )
    }

    /// 复制并替换更新时间戳（时钟读数已由存储层校验为非负）。
    func withUpdatedAtMilliseconds(_ updatedAtMilliseconds: Int64) -> ManagedPluginRecord {
        ManagedPluginRecord(
            uncheckedPluginID: pluginID,
            activeVersion: activeVersion,
            enabledIntent: enabledIntent,
            grantedCapabilities: grantedCapabilities,
            configurationMetadata: configurationMetadata,
            schemaVersion: schemaVersion,
            updatedAtMilliseconds: updatedAtMilliseconds
        )
    }

    // MARK: - JSON 表示

    /// JSON 表示（唯一序列化来源）：键集与 `serializedKeys` 精确一致，
    /// 授权能力按原始字符串排序，保证字节层面确定性。
    public var jsonRepresentation: JSONValue {
        .object([
            "pluginID": .string(pluginID.rawValue),
            "activeVersion": .string(activeVersion.description),
            "enabledIntent": .bool(enabledIntent),
            "grantedCapabilities": .array(
                grantedCapabilities
                    .map(\.rawValue)
                    .sorted()
                    .map { JSONValue.string($0) }
            ),
            "configurationMetadata": configurationMetadata,
            "schemaVersion": .number(.int(Int64(schemaVersion))),
            "updatedAtMilliseconds": .number(.int(updatedAtMilliseconds))
        ])
    }

    /// 从持久化 JSON 解码：键集精确匹配、逐字段类型与格式校验；
    /// 未来模式版本归类为 `unsupportedSchemaVersion`，其余失败归类为
    /// `invalidShape`。不回显任何字段内容到失败类别之外。
    static func decode(json: JSONValue) throws -> ManagedPluginRecord {
        func invalidShape() -> PluginManagementDecodeFailure {
            .category(.invalidShape)
        }
        guard case .object(let object) = json,
            Set(object.keys) == serializedKeys else {
            throw invalidShape()
        }
        guard case .number(let schemaNumber) = object["schemaVersion"],
            let schemaVersion = schemaNumber.intValue else {
            throw invalidShape()
        }
        if schemaVersion > currentSchemaVersion {
            throw PluginManagementDecodeFailure.category(.unsupportedSchemaVersion)
        }
        guard schemaVersion == currentSchemaVersion,
            case .string(let pluginIDRaw) = object["pluginID"],
            let pluginID = try? PluginID(pluginIDRaw),
            case .string(let versionRaw) = object["activeVersion"],
            let activeVersion = try? SemanticVersion(parsing: versionRaw),
            case .bool(let enabledIntent) = object["enabledIntent"],
            case .array(let capabilityValues) = object["grantedCapabilities"],
            let configurationMetadata = object["configurationMetadata"],
            case .number(let updatedNumber) = object["updatedAtMilliseconds"],
            let updatedAtMilliseconds = updatedNumber.intValue,
            updatedAtMilliseconds >= 0 else {
            throw invalidShape()
        }
        var grantedCapabilities: Set<CapabilityID> = []
        for value in capabilityValues {
            guard case .string(let raw) = value,
                let capabilityID = try? CapabilityID(raw),
                grantedCapabilities.insert(capabilityID).inserted else {
                throw invalidShape()
            }
        }
        do {
            return try ManagedPluginRecord(
                pluginID: pluginID,
                activeVersion: activeVersion,
                enabledIntent: enabledIntent,
                grantedCapabilities: grantedCapabilities,
                configurationMetadata: configurationMetadata,
                schemaVersion: Int(schemaVersion),
                updatedAtMilliseconds: updatedAtMilliseconds
            )
        } catch {
            // 含配置元数据密钥形态、非对象形态等：持久化形态非法。
            throw invalidShape()
        }
    }

    // MARK: - 配置元数据校验（密钥形态拒绝）

    /// 校验配置元数据：必须为 JSON 对象，且任意嵌套层级不得出现
    /// 疑似密钥键名或密钥值形态。非法抛 `invalidState`，消息不回显
    /// 键名与值内容。
    static func validateConfigurationMetadata(_ metadata: JSONValue) throws {
        guard case .object = metadata else {
            throw PluginError.invalidState("插件管理配置元数据必须为 JSON 对象")
        }
        try validateMetadataValue(metadata)
    }

    private static func validateMetadataValue(_ value: JSONValue) throws {
        switch value {
        case .object(let object):
            for (key, element) in object {
                if isSecretLikeKey(key) || isSecretLikeValue(key) {
                    throw secretRejection()
                }
                try validateMetadataValue(element)
            }
        case .array(let elements):
            for element in elements {
                try validateMetadataValue(element)
            }
        case .string(let string):
            if isSecretLikeValue(string) {
                throw secretRejection()
            }
        case .null, .bool, .number:
            break
        }
    }

    private static func secretRejection() -> PluginError {
        PluginError.invalidState(
            "插件管理配置元数据包含疑似密钥形态的内容，拒绝持久化"
                + "（密钥应存入凭据设施，管理数据仅保存引用）"
        )
    }

    /// 疑似密钥键名（归一化：小写且去除 `_`、`-` 与空格后）：
    /// 精确命中敏感词，或以敏感词结尾（如 databasePassword、authToken）。
    /// `credentialRef`、`tokenCount` 等引用/计数键不命中。
    private static func isSecretLikeKey(_ key: String) -> Bool {
        let normalized = key.lowercased().filter { $0 != "_" && $0 != "-" && $0 != " " }
        let exact: Set<String> = [
            "apikey", "accesstoken", "refreshtoken", "idtoken", "authtoken",
            "token", "secret", "clientsecret", "secretkey", "password",
            "passwd", "pwd", "authorization", "privatekey", "credential",
            "credentials"
        ]
        if exact.contains(normalized) {
            return true
        }
        let suffixes = [
            "secret", "password", "passwd", "token", "apikey",
            "privatekey", "authorization"
        ]
        return suffixes.contains { normalized.hasSuffix($0) }
    }

    // 模式为编译期常量；构造失败属于编程错误而非插件输入，
    // 故使用 try! 固定编译，运行时不处理外部提供的模式文本。
    // 规则与 DiagnosticsRedactor（PlatformServices，T28）同源。
    private static let secretValuePatterns: [NSRegularExpression] = [
        try! NSRegularExpression(
            pattern: "-----BEGIN[^\\n]*PRIVATE KEY-----",
            options: [.caseInsensitive]
        ),
        try! NSRegularExpression(
            pattern: "\\bBearer\\s+[A-Za-z0-9._~+\\-/=]+",
            options: [.caseInsensitive]
        ),
        try! NSRegularExpression(
            pattern: "://[^\\s:/?#@]+:[^\\s@/?#]+@",
            options: []
        ),
        try! NSRegularExpression(
            pattern: "\\beyJ[A-Za-z0-9_\\-]+\\.[A-Za-z0-9_\\-]+\\.[A-Za-z0-9_\\-]+",
            options: []
        ),
        try! NSRegularExpression(
            pattern: "\\bsk-[A-Za-z0-9_\\-]{4,}",
            options: [.caseInsensitive]
        ),
        try! NSRegularExpression(
            pattern: "\\b(?:AKIA|ASIA|ABIA|ACCA)[0-9A-Z]{8,}\\b",
            options: []
        ),
        try! NSRegularExpression(
            pattern: "\\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]{8,}\\b"
                + "|\\bxox[baprs]-[A-Za-z0-9\\-]{8,}\\b",
            options: []
        )
    ]
// swiftlint:enable force_try

    /// 疑似密钥值形态：私钥块、Bearer 令牌、URL 内嵌凭据、JWT 与常见
    /// 平台密钥一律拒绝落入管理数据。
    private static func isSecretLikeValue(_ string: String) -> Bool {
        let uppercased = string.uppercased()
        if uppercased.contains("-----BEGIN"), uppercased.contains("PRIVATE KEY") {
            return true
        }
        let range = NSRange(string.startIndex..., in: string)
        return secretValuePatterns.contains {
            $0.firstMatch(in: string, range: range) != nil
        }
    }
}
