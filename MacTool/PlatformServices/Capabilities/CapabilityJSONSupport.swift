//
// CapabilityJSONSupport.swift
// MacTool 插件平台 · PlatformServices 模块 · Capabilities
//
// 平台标准能力后端的共用 JSON 输入解析：统一对象/字符串/数值/数组字段的
// 结构化拒绝口径（缺失或类型不符 → invalidState），各后端不重复实现。
//

import Foundation
import PluginSDK

/// 标准能力后端的 JSON 输入解析助手（模块内共用）。
enum CapabilityJSONSupport {
    /// 能力输入必须是 JSON 对象。
    static func object(
        _ input: JSONValue, capability: CapabilityID
    ) throws -> [String: JSONValue] {
        guard case .object(let object) = input else {
            throw PluginError.invalidState(
                "能力 \(capability.rawValue) 输入必须是 JSON 对象"
            )
        }
        return object
    }

    /// 读取必填非空字符串字段。
    static func requiredString(
        _ key: String, in object: [String: JSONValue], capability: CapabilityID
    ) throws -> String {
        guard let value = object[key], case .string(let text) = value, !text.isEmpty else {
            throw PluginError.invalidState(
                "能力 \(capability.rawValue) 缺少非空字符串字段 \(key)"
            )
        }
        return text
    }

    /// 读取可选字符串字段（键存在但类型不符时拒绝；null 视为缺失）。
    static func optionalString(
        _ key: String, in object: [String: JSONValue]
    ) throws -> String? {
        guard let value = object[key], !value.isNull else { return nil }
        guard case .string(let text) = value else {
            throw PluginError.invalidState("字段 \(key) 必须是字符串")
        }
        return text
    }

    /// 读取必填字段原值（允许 null；仅键缺失时拒绝）。
    static func requiredValue(
        _ key: String, in object: [String: JSONValue], capability: CapabilityID
    ) throws -> JSONValue {
        guard let value = object[key] else {
            throw PluginError.invalidState(
                "能力 \(capability.rawValue) 缺少必填字段 \(key)"
            )
        }
        return value
    }

    /// 读取可选布尔字段（键存在但类型不符时拒绝；null 视为缺失）。
    static func optionalBool(
        _ key: String, in object: [String: JSONValue], defaultValue: Bool = false
    ) throws -> Bool {
        guard let value = object[key], !value.isNull else { return defaultValue }
        guard case .bool(let bool) = value else {
            throw PluginError.invalidState("字段 \(key) 必须是布尔值")
        }
        return bool
    }

    /// 读取可选整数（接受整数与整数值双精度表示；null 视为缺失）。
    static func optionalInt64(
        _ key: String, in object: [String: JSONValue]
    ) throws -> Int64? {
        guard let value = object[key], !value.isNull else { return nil }
        return try int64(value, key: key)
    }

    /// 读取可选双精度数字段（整数表示同样接受；null 视为缺失）。
    static func optionalDouble(
        _ key: String, in object: [String: JSONValue]
    ) throws -> Double? {
        guard let value = object[key], !value.isNull else { return nil }
        guard case .number(let number) = value else {
            throw PluginError.invalidState("字段 \(key) 必须是数字")
        }
        return number.doubleValue
    }

    /// 读取可选字符串数组字段（null 或缺失返回空数组；元素类型不符时拒绝）。
    static func optionalStringArray(
        _ key: String, in object: [String: JSONValue]
    ) throws -> [String] {
        guard let value = object[key], !value.isNull else { return [] }
        guard case .array(let elements) = value else {
            throw PluginError.invalidState("字段 \(key) 必须是字符串数组")
        }
        return try elements.enumerated().map { index, element in
            guard case .string(let text) = element else {
                throw PluginError.invalidState("字段 \(key)[\(index)] 必须是字符串")
            }
            return text
        }
    }

    /// 把 JSON 数值收敛为 Int64：整数表示直取，双精度仅接受有限整数值。
    static func int64(_ value: JSONValue, key: String) throws -> Int64 {
        guard case .number(let number) = value else {
            throw PluginError.invalidState("字段 \(key) 必须是整数")
        }
        if let integer = number.intValue { return integer }
        let double = number.doubleValue
        guard double.isFinite, double.rounded(.toNearestOrAwayFromZero) == double,
            abs(double) <= Double(Int64.max) else {
            throw PluginError.invalidState("字段 \(key) 必须是整数")
        }
        return Int64(double)
    }
}
