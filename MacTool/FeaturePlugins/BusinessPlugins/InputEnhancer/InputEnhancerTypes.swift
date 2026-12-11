//
// InputEnhancerTypes.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/InputEnhancer
//
// 输入增强规则引擎值类型与设置解码面（T45，
// docs/plugin-implementation-tasks.md T45）：
// - 本域自建事件值类型（按键 / 鼠标 / 滚动三类，携带合成标记与单调
//   毫秒时间戳），形态对齐 T27-03 InputTapEvent 但不导入其类型，宿主
//   装配层负责 T27-03 投递面与本域类型之间的映射；
// - 规则 = 匹配器 + 动作：匹配器键码 / 鼠标键 / 滚动方向三选一，
//   修饰键集合精确匹配口径；动作四种（按键重映射、快捷键组合、滚动
//   缩放含钳制界、抑制原事件）。规则与动作构造全校验（目标键码非负、
//   倍率正数域、钳制界有限且有序、匹配器与动作组合合法）；
// - 设置贡献冻结形态：{enabled, rules[]} JSON 数组经本文件解码为
//   规则值类型，非法规则整单拒绝并以 details.ruleIndex 定位索引；
// - 本文件仅导入 Foundation 与 PluginSDK，不导入 PlatformServices、
//   不导入生产滚动业务源（概念只读参照：首次命中胜出、合成标记
//   防反馈、滚动增益钳制）。//

import Foundation
import PluginSDK

// MARK: - 鼠标键与相位

/// 鼠标按键：以平台键码表达（0 左键 / 1 右键 / 2 中键 / ≥3 其他键）。
/// 构造校验键码非负；命名常量由内部已校验通路构造。
public struct InputEnhancerMouseButton: Sendable, Hashable {
    /// 平台键码（≥ 0）。
    public let code: Int64

    /// 公开构造：键码非负，否则抛 `PluginError`（kind: invalidState）。
    public init(code: Int64) throws {
        guard code >= 0 else {
            throw PluginError.invalidState(
                "鼠标键码不能为负数",
                details: .object(["buttonCode": .number(.int(code))])
            )
        }
        self.code = code
    }

    /// 内部已校验构造（命名常量与引擎内部使用）。
    init(uncheckedCode: Int64) {
        self.code = uncheckedCode
    }

    /// 左键（键码 0）。
    public static let left = InputEnhancerMouseButton(uncheckedCode: 0)
    /// 右键（键码 1）。
    public static let right = InputEnhancerMouseButton(uncheckedCode: 1)
    /// 中键（键码 2）。
    public static let middle = InputEnhancerMouseButton(uncheckedCode: 2)

    /// 设置 JSON 中的键名（left / right / middle / other）。
    public var name: String {
        switch code {
        case 0: return "left"
        case 1: return "right"
        case 2: return "middle"
        default: return "other"
        }
    }
}

/// 鼠标事件相位：按下 / 释放。
public enum InputEnhancerMousePhase: String, CaseIterable, Sendable, Hashable, Codable {
    /// 按下。
    case down
    /// 释放。
    case up
}

/// 滚动方向匹配口径：按增量符号选轴匹配；`any` 不限方向。
public enum InputEnhancerScrollDirection: String, CaseIterable, Sendable, Hashable, Codable {
    /// 不限方向（含零增量）。
    case any
    /// 纵向增量为正。
    case verticalPositive
    /// 纵向增量为负。
    case verticalNegative
    /// 横向增量为正。
    case horizontalPositive
    /// 横向增量为负。
    case horizontalNegative

    /// 该方向是否命中给定的横 / 纵增量。对应轴增量必须非零且符号
    /// 相符；`any` 恒命中（含双轴零增量事件）。
    public func matches(deltaX: Double, deltaY: Double) -> Bool {
        switch self {
        case .any: return true
        case .verticalPositive: return deltaY > 0
        case .verticalNegative: return deltaY < 0
        case .horizontalPositive: return deltaX > 0
        case .horizontalNegative: return deltaX < 0
        }
    }
}

// MARK: - 事件值类型

/// 输入事件载荷：按键（键码 + 修饰键）、鼠标（键 + 相位 + 修饰键）、
/// 滚动（横 / 纵增量 + 修饰键）三类。不携带任何文本输入内容。
public enum InputEnhancerEventPayload: Sendable, Hashable {
    /// 按键事件：虚拟键码与修饰键集合。
    case key(keyCode: Int64, modifiers: HotkeyModifiers)
    /// 鼠标事件：按键、相位与修饰键集合。
    case mouse(
        button: InputEnhancerMouseButton,
        phase: InputEnhancerMousePhase,
        modifiers: HotkeyModifiers
    )
    /// 滚动事件：横 / 纵增量与修饰键集合。
    case scroll(deltaX: Double, deltaY: Double, modifiers: HotkeyModifiers)
}

/// 输入增强事件：载荷 + 注入时钟时间戳 + 合成标记。
/// `isSynthetic == true` 表示本插件自发输出的事件回流：引擎绝不再次
/// 对其匹配规则（防反馈循环），只计数过滤并原样直通。
public struct InputEnhancerEvent: Sendable, Hashable {
    /// 事件载荷。
    public let payload: InputEnhancerEventPayload
    /// 时间戳（注入时钟的单调毫秒，由事件源在捕获时刻写入）。
    public let timestampMilliseconds: Int64
    /// 是否为本插件自发输出的合成事件。
    public let isSynthetic: Bool

    /// 公开构造：校验载荷（键码非负、滚动增量有限），非法抛
    /// `PluginError`（kind: invalidState）。
    public init(
        payload: InputEnhancerEventPayload,
        timestampMilliseconds: Int64,
        isSynthetic: Bool = false
    ) throws {
        switch payload {
        case .key(let keyCode, _):
            guard keyCode >= 0 else {
                throw PluginError.invalidState(
                    "按键事件键码不能为负数",
                    details: .object(["keyCode": .number(.int(keyCode))])
                )
            }
        case .mouse:
            // 按键已由 InputEnhancerMouseButton 构造校验键码非负。
            break
        case .scroll(let deltaX, let deltaY, _):
            guard deltaX.isFinite, deltaY.isFinite else {
                throw PluginError.invalidState(
                    "滚动增量必须是有限数字",
                    details: .object([
                        "deltaX": .number((try? JSONNumber(deltaX)) ?? .double(deltaX)),
                        "deltaY": .number((try? JSONNumber(deltaY)) ?? .double(deltaY))
                    ])
                )
            }
        }
        self.payload = payload
        self.timestampMilliseconds = timestampMilliseconds
        self.isSynthetic = isSynthetic
    }

    /// 内部已校验构造：引擎输出通路使用（载荷已由规则校验保证合法）。
    init(validatedPayload payload: InputEnhancerEventPayload,
         timestampMilliseconds: Int64, isSynthetic: Bool) {
        self.payload = payload
        self.timestampMilliseconds = timestampMilliseconds
        self.isSynthetic = isSynthetic
    }

    /// 按键事件工厂。
    public static func key(
        keyCode: Int64, modifiers: HotkeyModifiers = [],
        timestampMilliseconds: Int64, isSynthetic: Bool = false
    ) throws -> InputEnhancerEvent {
        try InputEnhancerEvent(
            payload: .key(keyCode: keyCode, modifiers: modifiers),
            timestampMilliseconds: timestampMilliseconds,
            isSynthetic: isSynthetic
        )
    }

    /// 鼠标事件工厂。
    public static func mouse(
        button: InputEnhancerMouseButton, phase: InputEnhancerMousePhase,
        modifiers: HotkeyModifiers = [],
        timestampMilliseconds: Int64, isSynthetic: Bool = false
    ) throws -> InputEnhancerEvent {
        try InputEnhancerEvent(
            payload: .mouse(button: button, phase: phase, modifiers: modifiers),
            timestampMilliseconds: timestampMilliseconds,
            isSynthetic: isSynthetic
        )
    }

    /// 滚动事件工厂。
    public static func scroll(
        deltaX: Double, deltaY: Double, modifiers: HotkeyModifiers = [],
        timestampMilliseconds: Int64, isSynthetic: Bool = false
    ) throws -> InputEnhancerEvent {
        try InputEnhancerEvent(
            payload: .scroll(deltaX: deltaX, deltaY: deltaY, modifiers: modifiers),
            timestampMilliseconds: timestampMilliseconds,
            isSynthetic: isSynthetic
        )
    }

    /// 事件携带的修饰键集合（三类事件均有）。
    public var modifiers: HotkeyModifiers {
        switch payload {
        case .key(_, let modifiers): return modifiers
        case .mouse(_, _, let modifiers): return modifiers
        case .scroll(_, _, let modifiers): return modifiers
        }
    }
}

// MARK: - 匹配器

/// 规则匹配器：键码精确 / 鼠标键 + 相位 / 滚动方向三选一，
/// 一律含修饰键集合精确匹配（事件修饰集合必须与匹配器逐位相等）。
/// 只能经工厂构造（全校验通路），内部成员不可绕过校验。
public struct InputEnhancerMatcher: Sendable, Hashable {
    /// 匹配种类。
    public enum Kind: Sendable, Hashable {
        /// 按键：键码精确 + 修饰集合精确。
        case key(keyCode: Int64, modifiers: HotkeyModifiers)
        /// 鼠标：键码 + 相位 + 修饰集合精确。
        case mouse(
            button: InputEnhancerMouseButton,
            phase: InputEnhancerMousePhase,
            modifiers: HotkeyModifiers
        )
        /// 滚动：方向 + 修饰集合精确。
        case scroll(direction: InputEnhancerScrollDirection, modifiers: HotkeyModifiers)
    }

    /// 匹配种类。
    public let kind: Kind

    /// 内部构造（工厂已校验后使用）。
    init(kind: Kind) {
        self.kind = kind
    }

    /// 按键匹配器：键码非负。
    public static func key(keyCode: Int64, modifiers: HotkeyModifiers = []) throws -> InputEnhancerMatcher {
        guard keyCode >= 0 else {
            throw PluginError.invalidState(
                "匹配器键码不能为负数",
                details: .object(["keyCode": .number(.int(keyCode))])
            )
        }
        return InputEnhancerMatcher(kind: .key(keyCode: keyCode, modifiers: modifiers))
    }

    /// 鼠标匹配器：键已由按键类型校验，修饰集合精确匹配。
    public static func mouse(
        button: InputEnhancerMouseButton,
        phase: InputEnhancerMousePhase,
        modifiers: HotkeyModifiers = []
    ) throws -> InputEnhancerMatcher {
        InputEnhancerMatcher(kind: .mouse(button: button, phase: phase, modifiers: modifiers))
    }

    /// 滚动匹配器：方向 + 修饰集合精确匹配。
    public static func scroll(
        direction: InputEnhancerScrollDirection,
        modifiers: HotkeyModifiers = []
    ) throws -> InputEnhancerMatcher {
        InputEnhancerMatcher(kind: .scroll(direction: direction, modifiers: modifiers))
    }

    /// 匹配器携带的修饰键集合。
    public var modifiers: HotkeyModifiers {
        switch kind {
        case .key(_, let modifiers): return modifiers
        case .mouse(_, _, let modifiers): return modifiers
        case .scroll(_, let modifiers): return modifiers
        }
    }

    /// 是否为滚动匹配器。
    public var isScroll: Bool {
        if case .scroll = kind { return true }
        return false
    }

    /// 事件匹配判定：种类必须相同，键码 / 鼠标键 + 相位 / 滚动方向
    /// 按各自口径精确一致，修饰键集合必须逐位相等。
    public func matches(_ event: InputEnhancerEvent) -> Bool {
        switch (kind, event.payload) {
        case let (.key(keyCode, modifiers), .key(eventKeyCode, eventModifiers)):
            return keyCode == eventKeyCode && modifiers == eventModifiers
        case let (.mouse(button, phase, modifiers),
                  .mouse(eventButton, eventPhase, eventModifiers)):
            return button == eventButton && phase == eventPhase && modifiers == eventModifiers
        case let (.scroll(direction, modifiers),
                  .scroll(deltaX, deltaY, eventModifiers)):
            return modifiers == eventModifiers
                && direction.matches(deltaX: deltaX, deltaY: deltaY)
        default:
            return false
        }
    }
}

// MARK: - 动作

/// 规则动作：按键重映射、快捷键组合、滚动缩放（倍率 + 钳制界）、
/// 抑制原事件四种。只能经工厂构造（全校验通路）。
public struct InputEnhancerAction: Sendable, Hashable {
    /// 动作种类。
    public enum Kind: Sendable, Hashable {
        /// 按键重映射：以新键码与修饰集合输出单键事件。
        case remapKey(keyCode: Int64, modifiers: HotkeyModifiers)
        /// 快捷键组合：输出键 + 修饰组合事件。
        case shortcut(keyCode: Int64, modifiers: HotkeyModifiers)
        /// 滚动缩放：双轴增量乘倍率后按钳制界饱和。
        case scrollScale(multiplier: Double, clampMin: Double, clampMax: Double)
        /// 抑制原事件：不产出任何输出事件。
        case suppress
    }

    /// 动作种类。
    public let kind: Kind

    /// 内部构造（工厂已校验后使用）。
    init(kind: Kind) {
        self.kind = kind
    }

    /// 按键重映射动作：目标键码非负。
    public static func remapKey(keyCode: Int64, modifiers: HotkeyModifiers = []) throws -> InputEnhancerAction {
        guard keyCode >= 0 else {
            throw PluginError.invalidState(
                "重映射目标键码不能为负数",
                details: .object(["keyCode": .number(.int(keyCode))])
            )
        }
        return InputEnhancerAction(kind: .remapKey(keyCode: keyCode, modifiers: modifiers))
    }

    /// 快捷键组合动作：目标键码非负。
    public static func shortcut(keyCode: Int64, modifiers: HotkeyModifiers = []) throws -> InputEnhancerAction {
        guard keyCode >= 0 else {
            throw PluginError.invalidState(
                "快捷键目标键码不能为负数",
                details: .object(["keyCode": .number(.int(keyCode))])
            )
        }
        return InputEnhancerAction(kind: .shortcut(keyCode: keyCode, modifiers: modifiers))
    }

    /// 滚动缩放动作：倍率必须为正有限数；钳制界必须有限且
    /// clampMin ≤ clampMax。
    public static func scrollScale(
        multiplier: Double, clampMin: Double, clampMax: Double
    ) throws -> InputEnhancerAction {
        guard multiplier.isFinite, multiplier > 0 else {
            throw PluginError.invalidState(
                "滚动倍率必须是正有限数",
                details: .object([
                    "multiplier": .number((try? JSONNumber(multiplier)) ?? .double(multiplier))
                ])
            )
        }
        guard clampMin.isFinite, clampMax.isFinite else {
            throw PluginError.invalidState(
                "滚动钳制界必须是有限数字",
                details: .object([
                    "clampMin": .number((try? JSONNumber(clampMin)) ?? .double(clampMin)),
                    "clampMax": .number((try? JSONNumber(clampMax)) ?? .double(clampMax))
                ])
            )
        }
        guard clampMin <= clampMax else {
            throw PluginError.invalidState(
                "滚动钳制界非法：clampMin 必须小于等于 clampMax",
                details: .object([
                    "clampMin": .number((try? JSONNumber(clampMin)) ?? .double(clampMin)),
                    "clampMax": .number((try? JSONNumber(clampMax)) ?? .double(clampMax))
                ])
            )
        }
        return InputEnhancerAction(
            kind: .scrollScale(multiplier: multiplier, clampMin: clampMin, clampMax: clampMax)
        )
    }

    /// 抑制原事件动作。
    public static var suppress: InputEnhancerAction {
        InputEnhancerAction(kind: .suppress)
    }

    /// 是否为滚动缩放动作。
    public var isScrollScale: Bool {
        if case .scrollScale = kind { return true }
        return false
    }

    /// 动作种类名（设置 JSON 的 kind 取值）。
    public var kindName: String {
        switch kind {
        case .remapKey: return "remapKey"
        case .shortcut: return "shortcut"
        case .scrollScale: return "scrollScale"
        case .suppress: return "suppress"
        }
    }
}

// MARK: - 规则

/// 输入增强规则：匹配器 + 动作。构造校验组合合法性：
/// 滚动匹配器只配滚动缩放 / 抑制动作；按键与鼠标匹配器只配按键类
/// 输出（重映射 / 快捷键）与抑制动作。规则集有序，首命中胜出由
/// 引擎保证（本类型保持纯值语义）。
public struct InputEnhancerRule: Sendable, Hashable {
    /// 规则匹配器。
    public let matcher: InputEnhancerMatcher
    /// 命中后的动作。
    public let action: InputEnhancerAction

    /// 公开构造：校验匹配器与动作组合合法，否则抛 `PluginError`
    /// （kind: invalidState）。
    public init(matcher: InputEnhancerMatcher, action: InputEnhancerAction) throws {
        if matcher.isScroll {
            guard action.isScrollScale || action.kindName == "suppress" else {
                throw PluginError.invalidState(
                    "滚动匹配器只允许滚动缩放或抑制动作，实际动作 \(action.kindName)"
                )
            }
        } else {
            guard !action.isScrollScale else {
                throw PluginError.invalidState(
                    "按键 / 鼠标匹配器不允许滚动缩放动作"
                )
            }
        }
        self.matcher = matcher
        self.action = action
    }

    /// 匹配判定（委托匹配器）。
    public func matches(_ event: InputEnhancerEvent) -> Bool {
        matcher.matches(event)
    }
}

// MARK: - 健康快照

/// 引擎启停与降级状态：未激活直通 / 激活中 / 权限撤回降级直通。
public enum InputEnhancerEngineStatus: String, CaseIterable, Sendable, Hashable {
    /// 未激活（停用或从未激活）：事件原样直通。
    case inactive
    /// 已激活且订阅中：规则生效。
    case active
    /// 权限运行中撤回：已自动降级直通，待重新激活恢复。
    case degraded
}

/// 健康快照：规则数、命中计数、合成过滤计数、抑制计数、钳制溢出
/// 计数、迟到丢弃计数、当前订阅数、启停状态与诊断类别。
/// 命令输出直接以本类型 Codable 输出（diagnosticCategory 为空时
/// 省略该键，不输出 null）。
public struct InputEnhancerHealthSnapshot: Sendable, Hashable {
    /// 当前规则数。
    public let ruleCount: Int
    /// 命中计数（激活态下匹配到规则的事件数，每事件至多计 1）。
    public let hitCount: Int64
    /// 合成事件过滤计数（防反馈：合成事件从不匹配规则）。
    public let filteredSyntheticCount: Int64
    /// 抑制动作计数（命中抑制规则的事件数）。
    public let suppressedEventCount: Int64
    /// 滚动钳制溢出计数（按轴计：缩放后越界的轴各计 1）。
    public let clampOverflowCount: Int64
    /// 停用 / 降级后经投递通路到达并丢弃的迟到事件数。
    public let droppedLateEventCount: Int64
    /// 当前事件订阅数（0 或 1）。
    public let subscriptionCount: Int
    /// 启停与降级状态。
    public let status: InputEnhancerEngineStatus
    /// 最近诊断类别（permissionRevoked / permissionDenied）；无故障为 nil。
    public let diagnosticCategory: String?

    /// 公开构造。
    public init(
        ruleCount: Int,
        hitCount: Int64,
        filteredSyntheticCount: Int64,
        suppressedEventCount: Int64,
        clampOverflowCount: Int64,
        droppedLateEventCount: Int64,
        subscriptionCount: Int,
        status: InputEnhancerEngineStatus,
        diagnosticCategory: String? = nil
    ) {
        self.ruleCount = ruleCount
        self.hitCount = hitCount
        self.filteredSyntheticCount = filteredSyntheticCount
        self.suppressedEventCount = suppressedEventCount
        self.clampOverflowCount = clampOverflowCount
        self.droppedLateEventCount = droppedLateEventCount
        self.subscriptionCount = subscriptionCount
        self.status = status
        self.diagnosticCategory = diagnosticCategory
    }
}

extension InputEnhancerHealthSnapshot: Codable {
    private enum CodingKeys: String, CodingKey {
        case ruleCount, hitCount, filteredSyntheticCount, suppressedEventCount
        case clampOverflowCount, droppedLateEventCount, subscriptionCount
        case status, diagnosticCategory
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ruleCount = try container.decode(Int.self, forKey: .ruleCount)
        self.hitCount = try container.decode(Int64.self, forKey: .hitCount)
        self.filteredSyntheticCount = try container.decode(
            Int64.self, forKey: .filteredSyntheticCount
        )
        self.suppressedEventCount = try container.decode(
            Int64.self, forKey: .suppressedEventCount
        )
        self.clampOverflowCount = try container.decode(
            Int64.self, forKey: .clampOverflowCount
        )
        self.droppedLateEventCount = try container.decode(
            Int64.self, forKey: .droppedLateEventCount
        )
        self.subscriptionCount = try container.decode(Int.self, forKey: .subscriptionCount)
        let statusRaw = try container.decode(String.self, forKey: .status)
        guard let status = InputEnhancerEngineStatus(rawValue: statusRaw) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "未知引擎状态 status：\(statusRaw)"
            ))
        }
        self.status = status
        self.diagnosticCategory = try container.decodeIfPresent(
            String.self, forKey: .diagnosticCategory
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ruleCount, forKey: .ruleCount)
        try container.encode(hitCount, forKey: .hitCount)
        try container.encode(filteredSyntheticCount, forKey: .filteredSyntheticCount)
        try container.encode(suppressedEventCount, forKey: .suppressedEventCount)
        try container.encode(clampOverflowCount, forKey: .clampOverflowCount)
        try container.encode(droppedLateEventCount, forKey: .droppedLateEventCount)
        try container.encode(subscriptionCount, forKey: .subscriptionCount)
        try container.encode(status.rawValue, forKey: .status)
        // 诊断类别为空时省略该键（输出 schema 不含 null 形态）。
        try container.encodeIfPresent(diagnosticCategory, forKey: .diagnosticCategory)
    }
}

// MARK: - 修饰键名映射与 JSON 数字工具

/// 修饰键名 ↔ HotkeyModifiers 的确定性映射（编码顺序固定）。
enum InputEnhancerModifierNames {
    static let orderedPairs: [(name: String, flag: HotkeyModifiers)] = [
        ("command", .command),
        ("option", .option),
        ("control", .control),
        ("shift", .shift),
        ("function", .function)
    ]

    static func flag(forName name: String) -> HotkeyModifiers? {
        orderedPairs.first { $0.name == name }?.flag
    }

    static func names(for modifiers: HotkeyModifiers) -> [String] {
        orderedPairs.filter { modifiers.contains($0.flag) }.map(\.name)
    }
}

/// 本域 JSON 数字小工具：整数位 / 双精度位统一抽取与表示。
enum InputEnhancerJSONNumbers {
    /// 有限双精度 → JSONValue 数字（整数值规范化为 int 表示）。
    static func value(forDouble value: Double) -> JSONValue {
        .number((try? JSONNumber(value)) ?? .double(value))
    }

    /// JSONValue → Int64：接受 int 与整数值 double（安全整数域内），
    /// 其余形态抛 invalidState。
    static func integer(_ value: JSONValue?, field: String) throws -> Int64 {
        guard let value, case .number(let number) = value else {
            throw PluginError.invalidState("字段 \(field) 必须是整数")
        }
        switch number {
        case .int(let intValue):
            return intValue
        case .double(let doubleValue):
            guard doubleValue.isFinite,
                  doubleValue.rounded(.toNearestOrAwayFromZero) == doubleValue,
                  abs(doubleValue) <= Double(JSONNumber.maxSafeInteger) else {
                throw PluginError.invalidState("字段 \(field) 必须是整数")
            }
            return Int64(doubleValue)
        }
    }

    /// JSONValue → Double：接受 int 与 double（均有限），其余抛错。
    static func double(_ value: JSONValue?, field: String) throws -> Double {
        guard let value, case .number(let number) = value else {
            throw PluginError.invalidState("字段 \(field) 必须是数字")
        }
        let result = number.doubleValue
        guard result.isFinite else {
            throw PluginError.invalidState("字段 \(field) 必须是有限数字")
        }
        return result
    }
}
