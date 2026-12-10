//
// SettingsAccess.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 配置快照与版本（docs/plugin-sdk-protocol.md 第 4、8.1 节）：
// - 配置读取以一次操作的快照为准；配置变化从后续操作生效；
// - 快照含配置版本 revision（非负安全整数）；写入为整份替换，
//   并发写入使用 expectedRevision 比较，版本冲突返回 revisionConflict
//   （PluginError kind），绝不静默覆盖；
// - 设置路由与命名空间 ID 规则一致（ASCII 小写、点分段、无空段）。
//

import CoreTypes
import Foundation

/// 设置路由：插件命名空间内的配置路径（如 com.example.text-tools.general）。
public struct SettingsRoute: Sendable, Hashable, Codable, CustomStringConvertible {
    /// 路由字符串（已通过命名空间规则校验）。
    public let rawValue: String

    /// 公开构造：非法路由抛 `PluginError`（kind: invalidState）。
    public init(_ rawValue: String) throws {
        self.rawValue = try SDKValueValidation.settingsRoute(rawValue)
    }

    public var description: String { rawValue }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        do {
            try self.init(raw)
        } catch let error as PluginError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "设置路由被拒绝：\(error.message)"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// 一次操作内读取的配置快照：完整值对象与配置版本。
public struct SettingsSnapshot: Sendable, Hashable {
    /// 快照所属路由。
    public let route: SettingsRoute
    /// 配置版本（非负安全整数；写入比较用）。
    public let revision: Int64
    /// 完整配置值（对象；缺失字段由配置层显式应用默认值）。
    public let values: JSONValue

    /// 公开构造：revision 非负、values 必须为对象，否则抛 `PluginError`。
    public init(route: SettingsRoute, revision: Int64, values: JSONValue) throws {
        guard revision >= 0 else {
            throw PluginError.invalidState("配置版本 revision 不能为负数")
        }
        guard case .object = values else {
            throw PluginError.invalidState("配置快照 values 必须为 JSON 对象")
        }
        self.route = route
        self.revision = revision
        self.values = values
    }

    /// 按键读取布尔配置。
    public func bool(_ key: String) -> Bool? {
        if case .bool(let value) = values[key] { return value }
        return nil
    }

    /// 按键读取字符串配置。
    public func string(_ key: String) -> String? {
        if case .string(let value) = values[key] { return value }
        return nil
    }

    /// 按键读取安全整数配置。
    public func integer(_ key: String) -> Int64? {
        if case .number(let number) = values[key] { return number.intValue }
        return nil
    }

    /// 把完整值对象解码为类型化配置（Codable 路径）。
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let bytes = StrictJSON.encode(values)
        return try JSONDecoder().decode(T.self, from: Data(bytes))
    }
}

/// 配置访问接口：快照读取与条件写入。
/// 宿主负责命名空间隔离与版本管理；写入失败以 `PluginError` 表达
/// （版本冲突为 kind: revisionConflict）。
public protocol SettingsAccess: Sendable {
    /// 读取一次配置快照；本次操作内的语义以此快照为准。
    func snapshot(as route: SettingsRoute) async throws -> SettingsSnapshot

    /// 整份替换写入：以 expectedRevision 比较并发覆盖；
    /// 成功返回新的配置版本。
    func update(
        expectedRevision: Int64, values: JSONValue, for route: SettingsRoute
    ) async throws -> Int64
}
