//
// InputEnhancerSettings.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/InputEnhancer
//
// 输入增强设置贡献解码面（T45）：
// - 冻结设置形态：{"enabled": Bool, "rules": [规则对象]}，经
//   PluginSettingsStore 快照读取后整体解码；enabled 缺省 true、
//   rules 缺省空数组（与清单设置 schema default 一致，由配置层
//   显式应用，本解码器同样容缺省）；
// - 规则对象：{"matcher": {...}, "action": {...}}，matcher.kind 取
//   key / mouse / scroll，action.kind 取 remapKey / shortcut /
//   scrollScale / suppress；修饰键以名字符串数组表达；
// - 整单拒绝：任一规则非法即整体抛 invalidState，details 含
//   ruleIndex（首个非法规则索引）与 reason，绝不部分接受；
// - 本文件仅导入 Foundation 与 PluginSDK。//

import Foundation
import PluginSDK

// MARK: - 设置值

/// 输入增强设置：总开关 + 有序规则集（引擎首命中语义按数组序）。
public struct InputEnhancerSettings: Sendable, Hashable {
    /// 总开关；关闭时引擎不激活（直通）。
    public let enabled: Bool
    /// 规则集（有序）。
    public let rules: [InputEnhancerRule]

    /// 公开构造（规则均为已校验值类型）。
    public init(enabled: Bool, rules: [InputEnhancerRule]) {
        self.enabled = enabled
        self.rules = rules
    }

    /// 缺省设置（启用、空规则），与清单 schema default 对应。
    public static let defaults = InputEnhancerSettings(enabled: true, rules: [])

    /// 设置 JSON 表示（解码的逆操作，供往返与存储对照）。
    public var jsonValue: JSONValue {
        .object([
            "enabled": .bool(enabled),
            "rules": .array(rules.map(\.jsonValue))
        ])
    }
}

// MARK: - 规则 JSON 表示

extension InputEnhancerRule {
    /// 规则 JSON 表示：{"matcher": {...}, "action": {...}}。
    public var jsonValue: JSONValue {
        .object([
            "matcher": matcher.jsonValue,
            "action": action.jsonValue
        ])
    }
}

extension InputEnhancerMatcher {
    /// 匹配器 JSON 表示（kind 区分三形态，modifiers 为名字符串数组）。
    public var jsonValue: JSONValue {
        let modifierValues: JSONValue = .array(
            InputEnhancerModifierNames.names(for: modifiers).map { .string($0) }
        )
        switch kind {
        case .key(let keyCode, _):
            return .object([
                "kind": .string("key"),
                "keyCode": .number(.int(keyCode)),
                "modifiers": modifierValues
            ])
        case .mouse(let button, let phase, _):
            var object: [String: JSONValue] = [
                "kind": .string("mouse"),
                "button": .string(button.name),
                "phase": .string(phase.rawValue),
                "modifiers": modifierValues
            ]
            if button.code >= 3 {
                object["buttonCode"] = .number(.int(button.code))
            }
            return .object(object)
        case .scroll(let direction, _):
            return .object([
                "kind": .string("scroll"),
                "direction": .string(direction.rawValue),
                "modifiers": modifierValues
            ])
        }
    }
}

extension InputEnhancerAction {
    /// 动作 JSON 表示（kind 区分四形态）。
    public var jsonValue: JSONValue {
        switch kind {
        case .remapKey(let keyCode, let modifiers):
            return .object([
                "kind": .string("remapKey"),
                "keyCode": .number(.int(keyCode)),
                "modifiers": .array(
                    InputEnhancerModifierNames.names(for: modifiers).map { .string($0) }
                )
            ])
        case .shortcut(let keyCode, let modifiers):
            return .object([
                "kind": .string("shortcut"),
                "keyCode": .number(.int(keyCode)),
                "modifiers": .array(
                    InputEnhancerModifierNames.names(for: modifiers).map { .string($0) }
                )
            ])
        case .scrollScale(let multiplier, let clampMin, let clampMax):
            return .object([
                "kind": .string("scrollScale"),
                "multiplier": InputEnhancerJSONNumbers.value(forDouble: multiplier),
                "clampMin": InputEnhancerJSONNumbers.value(forDouble: clampMin),
                "clampMax": InputEnhancerJSONNumbers.value(forDouble: clampMax)
            ])
        case .suppress:
            return .object(["kind": .string("suppress")])
        }
    }
}

// MARK: - 设置解码

extension InputEnhancerSettings {
    /// 设置解码：顶层必须为对象，未知字段拒绝；enabled 非布尔、rules
    /// 非数组、任一规则非法均整单抛 invalidState，规则错误定位到
    /// details.ruleIndex（首个非法规则）。
    public init(json: JSONValue) throws {
        guard case .object(let object) = json else {
            throw PluginError.invalidState("输入增强设置顶层必须是 JSON 对象")
        }
        let allowedKeys: Set<String> = ["enabled", "rules"]
        if let unknown = object.keys.sorted().first(where: { !allowedKeys.contains($0) }) {
            throw PluginError.invalidState(
                "输入增强设置含未知字段 \(unknown)",
                details: .object(["field": .string(unknown)])
            )
        }

        var enabled = true
        if let enabledValue = object["enabled"] {
            guard case .bool(let flag) = enabledValue else {
                throw PluginError.invalidState(
                    "设置字段 enabled 必须是布尔值",
                    details: .object(["field": .string("enabled")])
                )
            }
            enabled = flag
        }

        var rules: [InputEnhancerRule] = []
        if let rulesValue = object["rules"] {
            guard case .array(let entries) = rulesValue else {
                throw PluginError.invalidState(
                    "设置字段 rules 必须是数组",
                    details: .object(["field": .string("rules")])
                )
            }
            rules.reserveCapacity(entries.count)
            for (index, entry) in entries.enumerated() {
                do {
                    rules.append(try InputEnhancerSettingsCoding.decodeRule(entry))
                } catch let error as PluginError {
                    throw PluginError.invalidState(
                        "输入增强设置规则[\(index)]非法：\(error.message)",
                        details: .object([
                            "ruleIndex": .number(.int(Int64(index))),
                            "reason": .string(error.message)
                        ])
                    )
                }
            }
        }

        self.enabled = enabled
        self.rules = rules
    }
}

/// 设置逐项解码细节：字段级严格校验，错误一律 PluginError。
enum InputEnhancerSettingsCoding {
    static func decodeRule(_ json: JSONValue) throws -> InputEnhancerRule {
        let object = try objectValue(json, field: "规则")
        try rejectUnknownKeys(object, allowed: ["matcher", "action"], field: "规则")
        guard let matcherValue = object["matcher"] else {
            throw PluginError.invalidState("规则缺少 matcher 字段")
        }
        guard let actionValue = object["action"] else {
            throw PluginError.invalidState("规则缺少 action 字段")
        }
        let matcher = try decodeMatcher(matcherValue)
        let action = try decodeAction(actionValue)
        return try InputEnhancerRule(matcher: matcher, action: action)
    }

    static func decodeMatcher(_ json: JSONValue) throws -> InputEnhancerMatcher {
        let object = try objectValue(json, field: "matcher")
        let kind = try stringValue(object["kind"], field: "matcher.kind")
        switch kind {
        case "key":
            try rejectUnknownKeys(
                object, allowed: ["kind", "keyCode", "modifiers"], field: "matcher(key)"
            )
            let keyCode = try InputEnhancerJSONNumbers.integer(
                object["keyCode"], field: "matcher.keyCode"
            )
            let modifiers = try decodeModifiers(object["modifiers"])
            return try .key(keyCode: keyCode, modifiers: modifiers)
        case "mouse":
            try rejectUnknownKeys(
                object,
                allowed: ["kind", "button", "buttonCode", "phase", "modifiers"],
                field: "matcher(mouse)"
            )
            let button = try decodeMouseButton(object)
            let phaseRaw = try stringValue(object["phase"], field: "matcher.phase")
            guard let phase = InputEnhancerMousePhase(rawValue: phaseRaw) else {
                throw PluginError.invalidState(
                    "matcher.phase 只允许 down / up，实际 \(phaseRaw)"
                )
            }
            let modifiers = try decodeModifiers(object["modifiers"])
            return try .mouse(button: button, phase: phase, modifiers: modifiers)
        case "scroll":
            try rejectUnknownKeys(
                object,
                allowed: ["kind", "direction", "modifiers"],
                field: "matcher(scroll)"
            )
            let directionRaw = try stringValue(
                object["direction"], field: "matcher.direction"
            )
            guard let direction = InputEnhancerScrollDirection(rawValue: directionRaw) else {
                throw PluginError.invalidState(
                    "matcher.direction 非法：\(directionRaw)"
                )
            }
            let modifiers = try decodeModifiers(object["modifiers"])
            return try .scroll(direction: direction, modifiers: modifiers)
        default:
            throw PluginError.invalidState("未知 matcher.kind：\(kind)")
        }
    }

    static func decodeAction(_ json: JSONValue) throws -> InputEnhancerAction {
        let object = try objectValue(json, field: "action")
        let kind = try stringValue(object["kind"], field: "action.kind")
        switch kind {
        case "remapKey":
            try rejectUnknownKeys(
                object, allowed: ["kind", "keyCode", "modifiers"], field: "action(remapKey)"
            )
            let keyCode = try InputEnhancerJSONNumbers.integer(
                object["keyCode"], field: "action.keyCode"
            )
            let modifiers = try decodeModifiers(object["modifiers"])
            return try .remapKey(keyCode: keyCode, modifiers: modifiers)
        case "shortcut":
            try rejectUnknownKeys(
                object, allowed: ["kind", "keyCode", "modifiers"], field: "action(shortcut)"
            )
            let keyCode = try InputEnhancerJSONNumbers.integer(
                object["keyCode"], field: "action.keyCode"
            )
            let modifiers = try decodeModifiers(object["modifiers"])
            return try .shortcut(keyCode: keyCode, modifiers: modifiers)
        case "scrollScale":
            try rejectUnknownKeys(
                object,
                allowed: ["kind", "multiplier", "clampMin", "clampMax"],
                field: "action(scrollScale)"
            )
            let multiplier = try InputEnhancerJSONNumbers.double(
                object["multiplier"], field: "action.multiplier"
            )
            let clampMin = try InputEnhancerJSONNumbers.double(
                object["clampMin"], field: "action.clampMin"
            )
            let clampMax = try InputEnhancerJSONNumbers.double(
                object["clampMax"], field: "action.clampMax"
            )
            return try .scrollScale(
                multiplier: multiplier, clampMin: clampMin, clampMax: clampMax
            )
        case "suppress":
            try rejectUnknownKeys(object, allowed: ["kind"], field: "action(suppress)")
            return .suppress
        default:
            throw PluginError.invalidState("未知动作种类 action.kind：\(kind)")
        }
    }

    static func decodeMouseButton(_ object: [String: JSONValue]) throws -> InputEnhancerMouseButton {
        let buttonName = try stringValue(object["button"], field: "matcher.button")
        switch buttonName {
        case "left":
            try rejectButtonCode(object, buttonName: buttonName)
            return .left
        case "right":
            try rejectButtonCode(object, buttonName: buttonName)
            return .right
        case "middle":
            try rejectButtonCode(object, buttonName: buttonName)
            return .middle
        case "other":
            let code = try InputEnhancerJSONNumbers.integer(
                object["buttonCode"], field: "matcher.buttonCode"
            )
            guard code >= 3 else {
                throw PluginError.invalidState(
                    "matcher.button 为 other 时 buttonCode 必须 ≥ 3，实际 \(code)"
                )
            }
            return try InputEnhancerMouseButton(code: code)
        default:
            throw PluginError.invalidState("未知 matcher.button：\(buttonName)")
        }
    }

    static func rejectButtonCode(
        _ object: [String: JSONValue], buttonName: String
    ) throws {
        guard object["buttonCode"] == nil else {
            throw PluginError.invalidState(
                "matcher.button 为 \(buttonName) 时不得携带 buttonCode"
            )
        }
    }

    static func decodeModifiers(_ json: JSONValue?) throws -> HotkeyModifiers {
        guard let json else { return [] }
        guard case .array(let entries) = json else {
            throw PluginError.invalidState("modifiers 必须是字符串数组")
        }
        var result: HotkeyModifiers = []
        for entry in entries {
            guard case .string(let name) = entry else {
                throw PluginError.invalidState("modifiers 元素必须是字符串")
            }
            guard let flag = InputEnhancerModifierNames.flag(forName: name) else {
                throw PluginError.invalidState("未知修饰键名：\(name)")
            }
            result.formUnion(flag)
        }
        return result
    }

    static func objectValue(
        _ json: JSONValue, field: String
    ) throws -> [String: JSONValue] {
        guard case .object(let object) = json else {
            throw PluginError.invalidState("\(field) 必须是 JSON 对象")
        }
        return object
    }

    static func stringValue(_ json: JSONValue?, field: String) throws -> String {
        guard let json, case .string(let value) = json else {
            throw PluginError.invalidState("字段 \(field) 必须是字符串")
        }
        return value
    }

    static func rejectUnknownKeys(
        _ object: [String: JSONValue], allowed: Set<String>, field: String
    ) throws {
        if let unknown = object.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw PluginError.invalidState(
                "\(field) 含未知字段 \(unknown)",
                details: .object(["field": .string(unknown)])
            )
        }
    }
}
