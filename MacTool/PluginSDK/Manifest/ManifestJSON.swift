//
// ManifestJSON.swift
// MacTool 插件平台 · PluginSDK 模块 · Manifest
//
// 清单/工作流强类型模型的 JSONValue 解码辅助：
// - 所有模型从已通过 StrictJSON 与冻结 Schema 校验的 JSONValue 解码；
// - 每次取值失败都抛出带精确 JSONPath 的 ManifestValidationIssue；
// - 解码不回退、不静默使用默认值（显式默认值除外），非法输入一律抛错。
//

import CoreTypes
import Foundation

/// JSONValue → 强类型模型的小型解码工具集。
enum ManifestJSON {
    // MARK: 结构访问

    static func require(
        _ json: JSONValue, _ key: String, path: JSONPath
    ) throws -> JSONValue {
        guard let value = json[key] else {
            throw ManifestValidationIssue(
                path: path.appending(key: key),
                code: .missingField(key),
                message: "缺少必需字段 \(key)"
            )
        }
        return value
    }

    /// 已解包对象字典版本的 require。
    static func require(
        _ object: [String: JSONValue], _ key: String, path: JSONPath
    ) throws -> JSONValue {
        guard let value = object[key] else {
            throw ManifestValidationIssue(
                path: path.appending(key: key),
                code: .missingField(key),
                message: "缺少必需字段 \(key)"
            )
        }
        return value
    }

    static func optional(_ json: JSONValue, _ key: String) -> JSONValue? {
        json[key]
    }

    // MARK: 基本类型

    static func object(_ json: JSONValue, path: JSONPath) throws -> [String: JSONValue] {
        guard case .object(let object) = json else {
            throw issue(path, expected: "对象", actual: typeName(of: json))
        }
        return object
    }

    static func string(_ json: JSONValue, path: JSONPath) throws -> String {
        guard case .string(let raw) = json else {
            throw issue(path, expected: "字符串", actual: typeName(of: json))
        }
        return raw
    }

    static func integer(_ json: JSONValue, path: JSONPath) throws -> Int {
        guard case .number(let number) = json, let raw = number.intValue,
            raw >= Int(Int32.min), raw <= Int(Int32.max) else {
            throw issue(path, expected: "整数", actual: typeName(of: json))
        }
        return Int(raw)
    }

    static func bool(_ json: JSONValue, path: JSONPath) throws -> Bool {
        guard case .bool(let raw) = json else {
            throw issue(path, expected: "布尔值", actual: typeName(of: json))
        }
        return raw
    }

    static func array(_ json: JSONValue, path: JSONPath) throws -> [JSONValue] {
        guard case .array(let entries) = json else {
            throw issue(path, expected: "数组", actual: typeName(of: json))
        }
        return entries
    }

    static func stringArray(_ json: JSONValue, path: JSONPath) throws -> [String] {
        try array(json, path: path).enumerated().map { index, entry in
            try string(entry, path: path.appending(index: index))
        }
    }

    // MARK: ID / 版本 / 范围

    /// 用命名空间 ID 角色校验并构造（pluginID / commandID 等共用格式）。
    static func namespacedID<Role: IdentifierRole>(
        _ raw: String, role: Role.Type, path: JSONPath
    ) throws -> TypedID<Role> {
        do {
            return try TypedID<Role>(raw)
        } catch let error as IdentifierValidationError {
            throw ManifestValidationIssue(
                path: path,
                code: .invalidIdentifier("\(Role.roleDisplayName): \(error)"),
                message: "\(Role.roleDisplayName) 非法：\(error)"
            )
        }
    }

    static func semanticVersion(_ raw: String, path: JSONPath) throws -> SemanticVersion {
        do {
            return try SemanticVersion(parsing: raw)
        } catch let error as SemanticVersionError {
            throw ManifestValidationIssue(
                path: path,
                code: .decodeFailure("SemanticVersion: \(error)"),
                message: "语义化版本非法：\(error)"
            )
        }
    }

    static func versionRange(_ raw: String, path: JSONPath) throws -> VersionRange {
        do {
            return try VersionRange(parsing: raw)
        } catch let error as VersionRangeError {
            throw ManifestValidationIssue(
                path: path,
                code: .decodeFailure("VersionRange: \(error)"),
                message: "版本范围非法：\(error)"
            )
        }
    }

    static func protocolVersion(_ raw: Int, path: JSONPath) throws -> ProtocolVersion {
        do {
            return try ProtocolVersion(raw)
        } catch let error as ProtocolVersionError {
            throw ManifestValidationIssue(
                path: path,
                code: .decodeFailure("ProtocolVersion: \(error)"),
                message: "协议版本非法：\(error)"
            )
        }
    }

    // MARK: 通用

    static func issue(
        _ path: JSONPath, expected: String, actual: String
    ) -> ManifestValidationIssue {
        ManifestValidationIssue(
            path: path,
            code: .invalidValue("期望 \(expected)，实际 \(actual)"),
            message: "期望 \(expected)，实际 \(actual)"
        )
    }

    static func typeName(of json: JSONValue) -> String {
        switch json {
        case .null: return "null"
        case .bool: return "布尔值"
        case .string: return "字符串"
        case .number: return "数字"
        case .array: return "数组"
        case .object: return "对象"
        }
    }
}
