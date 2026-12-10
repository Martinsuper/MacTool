//
// Identifiers.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 身份 ID（docs/plugin-sdk-protocol.md 第 2 节）：
// - 两类 ID 使用不同的格式校验，绝不能用同一种规则：
//   · 命名空间 ID（pluginID / commandID / providerID / contractID 等）：
//     ASCII 小写，最长 128 字节，允许点号与连字符分段，拒绝空段、
//     路径分隔符和大写/下划线等字符。
//   · 不透明 ID（sessionID / generation / operationID / RPC id /
//     resourceID / leaseID / streamID 等）：宿主生成的随机不透明字符串，
//     非空，最长 256 字节，仅允许可见 ASCII（不含空格、控制字符与
//     路径分隔符），大小写和连字符/下划线均允许，如 session-a、gen-a、
//     op-1、h-1、p-1。
// - ID 一律作为字符串传输；类型化封装（幻影角色）保证会话、代次、操作
//   和请求等标识在编译期不可混用。
// - 公开构造与 Codable 解码都执行校验；校验失败以抛错返回，
//   不使用 fatalError/precondition 处理插件输入。
//

/// 标识符格式：命名空间 ID 与不透明 ID 分别校验。
public enum IdentifierFormat: Sendable, Equatable, Hashable {
    /// 命名空间 ID：ASCII 小写、点号分段，用于清单与贡献命名。
    case namespaced
    /// 不透明 ID：可见 ASCII 令牌，由宿主生成，不参与显示与路由语义。
    case opaque
}

/// 单个标识符校验失败的原因。
public enum IdentifierValidationError: Error, Equatable, Sendable {
    /// 空字符串。
    case empty
    /// 超出该格式的字节上限。
    case tooLong(maximumBytes: Int)
    /// 出现该格式不允许的字符。
    case invalidCharacter(Character)
    /// 命名空间 ID 存在空段（首尾点号或连续点号）。
    case emptySegment
}

/// 标识符角色：决定格式与显示名，同时作为编译期类型区分。
public protocol IdentifierRole: Sendable {
    /// 协议文档中的字段名（如 "sessionID"），仅用于诊断信息。
    static var roleDisplayName: String { get }
    /// 该角色使用的格式。
    static var format: IdentifierFormat { get }
}

/// 命名空间 ID 的字节上限（docs/plugin-sdk-protocol.md 第 2 节）。
public enum IdentifierLimits {
    /// 命名空间 ID 最长 128 字节。
    public static let namespacedMaxBytes = 128
    /// 不透明 ID 的信封上限；协议未另行规定，超出即拒绝。
    public static let opaqueMaxBytes = 256
}

/// 标识符校验实现。仅依赖 UTF-8 字节与逐字符检查。
enum IdentifierValidation {
    /// 校验标识符；合法返回 nil，非法返回原因。
    static func validate(
        _ rawValue: String, format: IdentifierFormat
    ) -> IdentifierValidationError? {
        switch format {
        case .namespaced:
            return validateNamespaced(rawValue)
        case .opaque:
            return validateOpaque(rawValue)
        }
    }

    /// 命名空间 ID：ASCII 小写字母、数字、点号、连字符；分段非空；
    /// 最长 128 字节。空段、路径分隔符、大写、下划线等一律拒绝。
    private static func validateNamespaced(_ raw: String) -> IdentifierValidationError? {
        if raw.isEmpty { return .empty }
        let byteCount = raw.utf8.count
        if byteCount > IdentifierLimits.namespacedMaxBytes {
            return .tooLong(maximumBytes: IdentifierLimits.namespacedMaxBytes)
        }
        for character in raw {
            let allowed = character.isASCII && (isLowercaseASCIILetter(character) || isASCIIDigit(character) || character == "." || character == "-")
            if !allowed { return .invalidCharacter(character) }
        }
        // 空段：首尾点号或连续点号都会产生空分量。
        let segments = raw.split(separator: ".", omittingEmptySubsequences: false)
        if segments.contains(where: \.isEmpty) {
            return .emptySegment
        }
        return nil
    }

    /// 不透明 ID：可见 ASCII（0x21–0x7E，不含空格与控制字符），
    /// 额外拒绝路径分隔符 "/" 与 "\\"；非空，最长 256 字节。
    /// 大写、数字、连字符、下划线均允许（session-a / gen-a / op-1 / h-1）。
    private static func validateOpaque(_ raw: String) -> IdentifierValidationError? {
        if raw.isEmpty { return .empty }
        let byteCount = raw.utf8.count
        if byteCount > IdentifierLimits.opaqueMaxBytes {
            return .tooLong(maximumBytes: IdentifierLimits.opaqueMaxBytes)
        }
        for character in raw {
            guard let ascii = character.asciiValue else {
                return .invalidCharacter(character)
            }
            let printable = (0x21...0x7E).contains(ascii)
            let pathSeparator = ascii == 0x2F || ascii == 0x5C
            if !printable || pathSeparator {
                return .invalidCharacter(character)
            }
        }
        return nil
    }

    private static func isLowercaseASCIILetter(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return ascii >= 0x61 && ascii <= 0x7A
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return ascii >= 0x30 && ascii <= 0x39
    }
}

/// 类型化标识符：`rawValue` 承载传输字符串，幻影角色 `Role` 保证
/// 不同身份（会话、代次、操作、请求等）在类型层面不可互换。
public struct TypedID<Role: IdentifierRole>:
    Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// 传输与存储用的原始字符串，已通过该角色的格式校验。
    public let rawValue: String

    /// 公开构造：执行角色对应的格式校验，失败抛
    /// `IdentifierValidationError`，绝不静默接受非法输入。
    public init(_ rawValue: String) throws {
        if let error = IdentifierValidation.validate(rawValue, format: Role.format) {
            throw error
        }
        self.init(unvalidated: rawValue)
    }

    /// 已通过校验的内部构造。
    init(unvalidated rawValue: String) {
        self.rawValue = rawValue
    }

    /// Result 形式的构造入口，便于调用方区分失败原因。
    public static func validating(_ rawValue: String) -> Result<TypedID, IdentifierValidationError> {
        if let error = IdentifierValidation.validate(rawValue, format: Role.format) {
            return .failure(error)
        }
        return .success(TypedID(unvalidated: rawValue))
    }

    public var description: String { rawValue }

    public var debugDescription: String {
        "\(Role.roleDisplayName)(\(rawValue))"
    }
}

extension TypedID: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        do {
            try self.init(raw)
        } catch let error as IdentifierValidationError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "\(Role.roleDisplayName) 校验失败：\(error)"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - 命名空间 ID 角色（清单与贡献命名）

public enum PluginIDRole: IdentifierRole {
    public static let roleDisplayName = "pluginID"
    public static let format: IdentifierFormat = .namespaced
}

public enum CommandIDRole: IdentifierRole {
    public static let roleDisplayName = "commandID"
    public static let format: IdentifierFormat = .namespaced
}

public enum ProviderIDRole: IdentifierRole {
    public static let roleDisplayName = "providerID"
    public static let format: IdentifierFormat = .namespaced
}

public enum ServiceContractIDRole: IdentifierRole {
    public static let roleDisplayName = "contractID"
    public static let format: IdentifierFormat = .namespaced
}

public enum CapabilityIDRole: IdentifierRole {
    public static let roleDisplayName = "capabilityID"
    public static let format: IdentifierFormat = .namespaced
}

public enum MethodIDRole: IdentifierRole {
    public static let roleDisplayName = "methodID"
    public static let format: IdentifierFormat = .namespaced
}

// MARK: - 不透明 ID 角色（宿主生成的运行时令牌）

public enum SessionIDRole: IdentifierRole {
    public static let roleDisplayName = "sessionID"
    public static let format: IdentifierFormat = .opaque
}

public enum GenerationIDRole: IdentifierRole {
    public static let roleDisplayName = "generation"
    public static let format: IdentifierFormat = .opaque
}

public enum OperationIDRole: IdentifierRole {
    public static let roleDisplayName = "operationID"
    public static let format: IdentifierFormat = .opaque
}

public enum RequestIDRole: IdentifierRole {
    public static let roleDisplayName = "requestID"
    public static let format: IdentifierFormat = .opaque
}

public enum ResourceIDRole: IdentifierRole {
    public static let roleDisplayName = "resourceID"
    public static let format: IdentifierFormat = .opaque
}

public enum LeaseIDRole: IdentifierRole {
    public static let roleDisplayName = "leaseID"
    public static let format: IdentifierFormat = .opaque
}

public enum StreamIDRole: IdentifierRole {
    public static let roleDisplayName = "streamID"
    public static let format: IdentifierFormat = .opaque
}

// MARK: - 类型别名（公开 API 使用具体 ID 类型）

public typealias PluginID = TypedID<PluginIDRole>
public typealias CommandID = TypedID<CommandIDRole>
public typealias ProviderID = TypedID<ProviderIDRole>
public typealias ServiceContractID = TypedID<ServiceContractIDRole>
public typealias CapabilityID = TypedID<CapabilityIDRole>
public typealias MethodID = TypedID<MethodIDRole>

public typealias SessionID = TypedID<SessionIDRole>
public typealias GenerationID = TypedID<GenerationIDRole>
public typealias OperationID = TypedID<OperationIDRole>
public typealias RequestID = TypedID<RequestIDRole>
public typealias ResourceID = TypedID<ResourceIDRole>
public typealias LeaseID = TypedID<LeaseIDRole>
public typealias StreamID = TypedID<StreamIDRole>
