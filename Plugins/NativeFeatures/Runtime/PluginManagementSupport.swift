import Foundation
import PluginSDK

/// 原生插件管理协议的字段值转换（宿主管理 describe/upsert 共用）。
enum PluginManagementSupport {
    static func string(_ value: JSONValue?) -> String? {
        if case .string(let string)? = value { return string }
        return nil
    }

    static func bool(_ value: JSONValue?) -> Bool? {
        if case .bool(let bool)? = value { return bool }
        return nil
    }

    static func strings(_ value: JSONValue?) -> [String]? {
        guard case .array(let array)? = value else { return nil }
        var result: [String] = []
        for element in array {
            guard let text = string(element) else { return nil }
            result.append(text)
        }
        return result
    }

    static func jsonInt(_ value: JSONValue?) -> Int? {
        if case .number(let number)? = value, let intValue = number.intValue {
            return Int(intValue)
        }
        return nil
    }

    static func intJSON(_ value: Int) -> JSONValue {
        .number(.int(Int64(value)))
    }

    /// 碳键码热键对象 → Hotkey；null 表示清除（返回 .some(nil) 由调用方区分 absent）。
    static func hotkey(from value: JSONValue?) -> Hotkey?? {
        guard let value else { return nil }
        if case .null = value { return .some(nil) }
        guard case .object(let object) = value,
              let key = jsonInt(object["key"]),
              let modifiers = jsonInt(object["modifiers"]),
              key >= 0, key <= 127, modifiers >= 0 else { return nil }
        return .some(Hotkey.imported(key: UInt32(key), modifiers: UInt32(modifiers)))
    }

    static func hotkeyJSON(_ hotkey: Hotkey?) -> JSONValue {
        guard let hotkey else { return .null }
        return .object([
            "key": intJSON(Int(hotkey.key)),
            "modifiers": intJSON(Int(hotkey.modifiers)),
        ])
    }
}

// InputChord 的 JSON 转换位于滚动 Feature 库（Features/Scroll/InputChordJSON.swift），
// 本文件只保留与具体 Feature 无关的通用字段转换。
