//
// ProtocolVersion.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 协议版本（docs/plugin-sdk-protocol.md 第 2.1 节）：
// - 整数主版本；1.0 协议的 protocolVersion 为 1。
// - 公开构造与解码都校验为正整数。
//

/// 协议主版本：正整数。
public struct ProtocolVersion:
    Hashable, Sendable, Comparable, CustomStringConvertible, CustomDebugStringConvertible {
    /// 主版本号，必须为正整数。
    public let major: Int

    /// 非校验构造：仅用于内部已知常量。
    private init(unchecked major: Int) {
        self.major = major
    }

    /// 公开构造：拒绝非正整数。
    public init(_ major: Int) throws {
        guard major >= 1 else { throw ProtocolVersionError.nonPositive }
        self.major = major
    }

    /// 1.0 协议版本。
    public static let v1 = ProtocolVersion(unchecked: 1)

    public static func < (lhs: ProtocolVersion, rhs: ProtocolVersion) -> Bool {
        lhs.major < rhs.major
    }

    public var description: String { "\(major)" }
    public var debugDescription: String { "ProtocolVersion(\(major))" }
}

/// 协议版本错误。
public enum ProtocolVersionError: Error, Equatable, Sendable {
    /// 版本号不是正整数（≤ 0）。
    case nonPositive
}

extension ProtocolVersion: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(Int.self)
        do {
            try self.init(raw)
        } catch let error as ProtocolVersionError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "协议版本被拒绝：\(error)"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(major)
    }
}
