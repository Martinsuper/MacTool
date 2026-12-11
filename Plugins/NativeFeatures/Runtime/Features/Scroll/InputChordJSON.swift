#if MACTOOL_FEATURE_SCROLL || MACTOOL_UI_TEST_HOST
import Foundation
import PluginSDK

extension PluginManagementSupport {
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

#endif
