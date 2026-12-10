//
// ProtocolJSON.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 协议 DTO 的严格解码辅助（docs/plugin-sdk-protocol.md 第 2.1 节）：
// - 所有 DTO 以 JSONValue 为唯一解码来源；解码失败以 ProtocolDecodeError
//   抛出并带 JSON Path 定位，绝不使用 fatalError/precondition；
// - 字符串长度按 Unicode 码点、字节配额按 UTF-8 字节数分别限制；
// - 整数一律限定安全整数范围，并按字段语义校验非负与上下界；
// - 控制消息容忍未使用的新增字段，业务消息拒绝未知字段（第 2.1、14 节）。
//

import CoreTypes
import Foundation

/// 协议 DTO 解码失败：JSON Path + 原因说明。
public struct ProtocolDecodeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 失败定位路径。
    public let path: JSONPath
    /// 失败原因说明。
    public let message: String

    public init(path: JSONPath, message: String) {
        self.path = path
        self.message = message
    }

    public var description: String {
        "\(path): \(message)"
    }
}

/// 协议 DTO 公共能力：JSONValue 严格解码 + JSON 表示 + Codable 桥接。
/// `Codable` 由本协议扩展统一实现：解码先还原 JSONValue 再走
/// `init(json:path:)`，编码以 `jsonRepresentation` 为唯一来源。
public protocol ProtocolDTO: Codable, Sendable, Hashable {
    /// 由 JSONValue 严格解码；`path` 指向该 DTO 所在位置。
    init(json: JSONValue, path: JSONPath) throws
    /// 编码与 Codable 的唯一 JSON 表示。
    var jsonRepresentation: JSONValue { get }
}

extension ProtocolDTO {
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        try self.init(json: json, path: JSONPath(codingPath: decoder.codingPath))
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }
}

extension JSONPath {
    /// 由 Codable codingPath 还原定位路径（索引键还原为下标段）。
    init(codingPath: [CodingKey]) {
        self.init(codingPath.map { key -> JSONPath.Segment in
            let text = key.stringValue
            if let index = Int(text), String(index) == text {
                return .index(index)
            }
            return .key(text)
        })
    }
}

// MARK: - 解码辅助

/// 协议 DTO 解码工具：全部失败都折叠为 ProtocolDecodeError。
enum ProtocolJSON {
    /// 要求 JSON 对象；其余类型一律拒绝。
    static func object(_ json: JSONValue, path: JSONPath) throws -> [String: JSONValue] {
        guard case .object(let object) = json else {
            throw ProtocolDecodeError(path: path, message: "必须是 JSON 对象")
        }
        return object
    }

    /// 取必需字段（显式 null 同样视为缺失）。
    static func require(_ object: [String: JSONValue], _ key: String, path: JSONPath) throws -> JSONValue {
        guard let value = object[key] else {
            throw ProtocolDecodeError(path: path.appending(key: key), message: "缺少必需字段 \(key)")
        }
        if case .null = value {
            throw ProtocolDecodeError(path: path.appending(key: key), message: "字段 \(key) 不能为 null")
        }
        return value
    }

    /// 取可选字段；缺键或显式 null 都返回 nil。
    static func optional(_ object: [String: JSONValue], _ key: String) -> JSONValue? {
        guard let value = object[key] else { return nil }
        if case .null = value { return nil }
        return value
    }

    /// 字符串：按 Unicode 码点限制长度（JSONStringLength 规则）。
    static func string(
        _ json: JSONValue, path: JSONPath, minCodePoints: Int = 1, maxCodePoints: Int
    ) throws -> String {
        guard case .string(let raw) = json else {
            throw ProtocolDecodeError(path: path, message: "必须是字符串")
        }
        let count = raw.unicodeScalars.count
        if count < minCodePoints {
            throw ProtocolDecodeError(
                path: path, message: "字符串码点数 \(count) 小于下限 \(minCodePoints)"
            )
        }
        if count > maxCodePoints {
            throw ProtocolDecodeError(
                path: path, message: "字符串码点数 \(count) 超过上限 \(maxCodePoints)"
            )
        }
        return raw
    }

    /// UTF-8 字节配额限制的字符串（与码点上限分开校验）。
    static func utf8BoundedString(
        _ json: JSONValue, path: JSONPath, minBytes: Int = 0, maxBytes: Int
    ) throws -> String {
        guard case .string(let raw) = json else {
            throw ProtocolDecodeError(path: path, message: "必须是字符串")
        }
        let byteCount = raw.utf8.count
        if byteCount < minBytes {
            throw ProtocolDecodeError(
                path: path, message: "UTF-8 字节数 \(byteCount) 小于下限 \(minBytes)"
            )
        }
        if byteCount > maxBytes {
            throw ProtocolDecodeError(
                path: path, message: "UTF-8 字节数 \(byteCount) 超过上限 \(maxBytes)"
            )
        }
        return raw
    }

    /// 安全整数：整数表示 + 范围校验；非整数数字一律拒绝。
    static func integer(
        _ json: JSONValue, path: JSONPath, minimum: Int64 = .min,
        maximum: Int64 = JSONNumber.maxSafeInteger
    ) throws -> Int64 {
        guard case .number(let number) = json, let value = number.intValue else {
            throw ProtocolDecodeError(path: path, message: "必须是安全范围内的整数")
        }
        guard value >= minimum, value <= maximum else {
            throw ProtocolDecodeError(
                path: path, message: "整数 \(value) 超出范围 [\(minimum), \(maximum)]"
            )
        }
        return value
    }

    /// 非负安全整数。
    static func nonNegativeInteger(_ json: JSONValue, path: JSONPath) throws -> Int64 {
        try integer(json, path: path, minimum: 0)
    }

    /// 有限数字（用于 0...1 的 fraction 等）。
    static func finiteNumber(_ json: JSONValue, path: JSONPath) throws -> Double {
        guard case .number(let number) = json else {
            throw ProtocolDecodeError(path: path, message: "必须是有限数字")
        }
        return number.doubleValue
    }

    /// 布尔值。
    static func boolean(_ json: JSONValue, path: JSONPath) throws -> Bool {
        guard case .bool(let value) = json else {
            throw ProtocolDecodeError(path: path, message: "必须是布尔值")
        }
        return value
    }

    /// 枚举字符串。
    static func enumCase<T: RawRepresentable>(
        _ json: JSONValue, path: JSONPath, allowed: [T]
    ) throws -> T where T.RawValue == String {
        let raw = try string(json, path: path, maxCodePoints: 64)
        guard let value = allowed.first(where: { $0.rawValue == raw }) else {
            throw ProtocolDecodeError(path: path, message: "非法枚举值 \(raw)")
        }
        return value
    }

    /// 不透明 ID（宿主生成的运行时令牌，如 sessionID/operationID）。
    static func opaqueID<Role: IdentifierRole>(
        _ json: JSONValue, path: JSONPath, role: Role.Type
    ) throws -> TypedID<Role> {
        let raw = try string(json, path: path, maxCodePoints: IdentifierLimits.opaqueMaxBytes)
        do {
            return try TypedID<Role>(raw)
        } catch let error as IdentifierValidationError {
            throw ProtocolDecodeError(
                path: path, message: "\(Role.roleDisplayName) 非法：\(error)"
            )
        }
    }

    /// 命名空间 ID（pluginID/commandID 等，ASCII 小写点分段）。
    static func namespacedID<Role: IdentifierRole>(
        _ json: JSONValue, path: JSONPath, role: Role.Type
    ) throws -> TypedID<Role> {
        let raw = try string(json, path: path, maxCodePoints: IdentifierLimits.namespacedMaxBytes)
        do {
            return try TypedID<Role>(raw)
        } catch let error as IdentifierValidationError {
            throw ProtocolDecodeError(
                path: path, message: "\(Role.roleDisplayName) 非法：\(error)"
            )
        }
    }

    /// 语义化版本字符串（如 "1.0.0"）。
    static func semanticVersion(_ json: JSONValue, path: JSONPath) throws -> SemanticVersion {
        let raw = try string(json, path: path, maxCodePoints: 64)
        do {
            return try SemanticVersion(parsing: raw)
        } catch let error as SemanticVersionError {
            throw ProtocolDecodeError(path: path, message: "语义化版本非法：\(error)")
        }
    }

    /// 协议主版本（正整数）。
    static func protocolVersion(_ json: JSONValue, path: JSONPath) throws -> ProtocolVersion {
        let value = try integer(json, path: path, minimum: 1)
        do {
            return try ProtocolVersion(Int(value))
        } catch let error as ProtocolVersionError {
            throw ProtocolDecodeError(path: path, message: "协议版本非法：\(error)")
        }
    }

    /// 媒体类型：非空可见 ASCII（如 "image/png"），最长 128 码点。
    static func mediaType(_ json: JSONValue, path: JSONPath) throws -> String {
        let raw = try string(json, path: path, maxCodePoints: 128)
        let printable = raw.allSatisfy { scalar -> Bool in
            guard let ascii = scalar.asciiValue else { return false }
            return (0x21...0x7E).contains(ascii)
        }
        guard printable else {
            throw ProtocolDecodeError(path: path, message: "媒体类型必须为可见 ASCII：\(raw)")
        }
        return raw
    }

    /// 设置路由：与命名空间 ID 相同规则（小写 ASCII、点分段、无空段）。
    static func settingsRoute(_ json: JSONValue, path: JSONPath) throws -> String {
        let raw = try string(json, path: path, maxCodePoints: IdentifierLimits.namespacedMaxBytes)
        let valid = raw.allSatisfy { character -> Bool in
            character.isASCII && (character.isLowercase || character.isNumber || character == "." || character == "-")
        }
        let segments = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard valid, !segments.contains(where: \.isEmpty) else {
            throw ProtocolDecodeError(path: path, message: "设置路由非法：\(raw)")
        }
        return raw
    }

    /// Base64 数据：严格解码 + 字节数配额。
    static func base64Bytes(
        _ json: JSONValue, path: JSONPath, minBytes: Int, maxBytes: Int
    ) throws -> [UInt8] {
        let raw = try string(json, path: path, minCodePoints: 0, maxCodePoints: 1_048_576)
        guard let data = Data(base64Encoded: raw) else {
            throw ProtocolDecodeError(path: path, message: "不是合法的 Base64 数据")
        }
        let bytes = Array(data)
        guard bytes.count >= minBytes, bytes.count <= maxBytes else {
            throw ProtocolDecodeError(
                path: path,
                message: "Base64 解码后 \(bytes.count) 字节超出范围 [\(minBytes), \(maxBytes)]"
            )
        }
        return bytes
    }

    /// 规范化 Base64 编码（带填充），用于写入/读取结果的往返一致。
    static func canonicalBase64(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
    }

    /// SHA-256 摘要：64 位小写十六进制字符。
    static func sha256Hex(_ json: JSONValue, path: JSONPath) throws -> String {
        let raw = try string(json, path: path, minCodePoints: 64, maxCodePoints: 64)
        let isLowerHex = raw.allSatisfy { character -> Bool in
            guard character.isASCII else { return false }
            return ("0"..."9").contains(character) || ("a"..."f").contains(character)
        }
        guard isLowerHex else {
            throw ProtocolDecodeError(path: path, message: "SHA-256 必须为 64 位小写十六进制字符")
        }
        return raw
    }

    /// 业务消息拒绝未知字段；控制消息的 DTO 解码天然容忍未知字段。
    static func rejectUnknown(
        _ object: [String: JSONValue], allowed: Set<String>, path: JSONPath
    ) throws {
        for key in object.keys where !allowed.contains(key) {
            throw ProtocolDecodeError(
                path: path.appending(key: key), message: "业务消息拒绝未知字段 \(key)"
            )
        }
    }
}
