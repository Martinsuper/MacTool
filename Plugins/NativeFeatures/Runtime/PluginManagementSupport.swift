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

    /// 输入绑定组合对象 → InputChord。
    static func chord(from value: JSONValue?) -> InputChord?? {
        guard let value else { return nil }
        if case .null = value { return .some(nil) }
        guard case .object(let object) = value,
              case .object(let keyObject)? = object["key"],
              let type = string(keyObject["type"]),
              let code = jsonInt(keyObject["code"]), code >= 0, code <= 65535,
              type == "keyboard" || type == "mouse" else { return nil }
        let modifiers = jsonInt(object["modifiers"]) ?? 0
        guard modifiers >= 0 else { return nil }
        return .some(InputChord(
            key: InputKey(kind: type == "mouse" ? .mouse : .keyboard, code: UInt16(code)),
            modifiers: UInt64(modifiers)
        ))
    }

    static func chordJSON(_ chord: InputChord?) -> JSONValue {
        guard let chord else { return .null }
        return .object([
            "key": .object([
                "type": .string(chord.key.kind.rawValue),
                "code": intJSON(Int(chord.key.code)),
            ]),
            "modifiers": .number(.int(Int64(clamping: chord.modifiers))),
        ])
    }
}
