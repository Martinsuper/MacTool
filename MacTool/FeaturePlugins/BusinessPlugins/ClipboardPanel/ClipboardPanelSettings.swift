//
// ClipboardPanelSettings.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/ClipboardPanel
//
// 剪贴板面板设置贡献（T47）：冻结三项 schema ——
// - collectionEnabled：采集开关（缺省开启）；关闭时控制器不订阅
//   变化，停用同样取消订阅而存储数据保留；
// - panelHotkeyHint：面板快捷键提示位，仅展示用字符串，真实热键
//   注册归 T27-02 面，本插件不注册任何热键；
// - maxDisplayCount：搜索摘要最大展示条数（合法域 1...500，缺省 50）。
// 缺字段由解码器补缺省（与清单 schema default 同源）；类型错误、
// 数值越界、超长提示串或未知键一律整单结构化拒绝（非法值拒绝执行）。
//

import Foundation
import PluginSDK

// MARK: - 额度与缺省

/// 面板设置与命令额度常量（设置 schema 与领域校验共用单点来源）。
public enum ClipboardPanelLimits {
    /// 最大展示条数下限。
    public static let minimumMaxDisplayCount = 1
    /// 最大展示条数上限。
    public static let maximumMaxDisplayCount = 500
    /// 缺省最大展示条数（设置缺字段时应用）。
    public static let defaultMaxDisplayCount = 50
    /// 快捷键提示串最大码点数（仅展示用）。
    public static let maxHotkeyHintCodePoints = 64
    /// 缺省快捷键提示串（仅展示用，不注册热键）。
    public static let defaultHotkeyHint = "⌘⇧V"
    /// 搜索查询文本最大码点数（输入 schema 与处理器共用）。
    public static let maxQueryCodePoints = 256
    /// 条目标识字符串最大码点数（输入 schema 与处理器共用）。
    public static let maxEntryIDCodePoints = 256
    /// 归档 Base64 字符串最大码点数（进出口 schema 与处理器共用）。
    public static let maxArchiveBase64CodePoints = 16_777_216
    /// 搜索摘要文本预览最大字符数（截断口径）。
    public static let maxTextPreviewCharacters = 80
}

// MARK: - 设置值类型

/// 剪贴板面板设置：采集开关、快捷键提示串与最大展示条数。
public struct ClipboardPanelSettings: Sendable, Equatable {
    /// 设置键：采集开关。
    public static let collectionEnabledSettingKey = "collectionEnabled"
    /// 设置键：快捷键提示串（仅展示用）。
    public static let panelHotkeyHintSettingKey = "panelHotkeyHint"
    /// 设置键：最大展示条数。
    public static let maxDisplayCountSettingKey = "maxDisplayCount"

    /// 全部已知设置键集合（解码时校验无未知键）。
    static let knownKeys: Set<String> = [
        collectionEnabledSettingKey, panelHotkeyHintSettingKey, maxDisplayCountSettingKey
    ]

    /// 是否开启采集（缺省：开启）。关闭时不订阅剪贴板变化。
    public let collectionEnabled: Bool
    /// 快捷键提示串（仅展示用，非空且不超长）。
    public let panelHotkeyHint: String
    /// 最大展示条数（1...500，缺省 50）。
    public let maxDisplayCount: Int

    /// schema 缺省值对应的设置（采集开启、提示 ⌘⇧V、展示 50 条）。
    public static let defaults = ClipboardPanelSettings(
        uncheckedCollectionEnabled: true,
        uncheckedPanelHotkeyHint: ClipboardPanelLimits.defaultHotkeyHint,
        uncheckedMaxDisplayCount: ClipboardPanelLimits.defaultMaxDisplayCount
    )

    /// 未校验构造（仅供已校验常量使用）。
    private init(
        uncheckedCollectionEnabled: Bool,
        uncheckedPanelHotkeyHint: String,
        uncheckedMaxDisplayCount: Int
    ) {
        self.collectionEnabled = uncheckedCollectionEnabled
        self.panelHotkeyHint = uncheckedPanelHotkeyHint
        self.maxDisplayCount = uncheckedMaxDisplayCount
    }

    /// 公开构造：提示串非空且不超长、最大展示条数在合法域内，
    /// 否则抛 `PluginError`（kind: invalidState）。
    public init(
        collectionEnabled: Bool = true,
        panelHotkeyHint: String = ClipboardPanelLimits.defaultHotkeyHint,
        maxDisplayCount: Int = ClipboardPanelLimits.defaultMaxDisplayCount
    ) throws {
        guard !panelHotkeyHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            panelHotkeyHint.unicodeScalars.count
                <= ClipboardPanelLimits.maxHotkeyHintCodePoints else {
            throw PluginError.invalidState(
                "剪贴板面板快捷键提示串不能为空且最长 "
                    + "\(ClipboardPanelLimits.maxHotkeyHintCodePoints) 码点",
                details: .object(["key": .string(Self.panelHotkeyHintSettingKey)])
            )
        }
        guard maxDisplayCount >= ClipboardPanelLimits.minimumMaxDisplayCount,
            maxDisplayCount <= ClipboardPanelLimits.maximumMaxDisplayCount else {
            throw PluginError.invalidState(
                "剪贴板面板设置 maxDisplayCount 必须在 "
                    + "\(ClipboardPanelLimits.minimumMaxDisplayCount)"
                    + "...\(ClipboardPanelLimits.maximumMaxDisplayCount) 内"
                    + "（实际: \(maxDisplayCount)）",
                details: .object([
                    "key": .string(Self.maxDisplayCountSettingKey),
                    "maxDisplayCount": .number(.int(Int64(maxDisplayCount)))
                ])
            )
        }
        self.init(
            uncheckedCollectionEnabled: collectionEnabled,
            uncheckedPanelHotkeyHint: panelHotkeyHint,
            uncheckedMaxDisplayCount: maxDisplayCount
        )
    }

    /// 由配置快照值对象解码：缺字段取缺省值；任一字段非法或出现
    /// 未知键抛 `PluginError`（kind: invalidState，details 仅含键名）。
    public static func decode(values: JSONValue) throws -> ClipboardPanelSettings {
        guard case .object(let object) = values else {
            throw PluginError.invalidState("剪贴板面板设置快照必须为 JSON 对象")
        }
        func rejected(_ key: String) -> PluginError {
            PluginError.invalidState(
                "剪贴板面板设置非法值（键: \(key)）",
                details: .object(["key": .string(key)])
            )
        }
        for key in object.keys.sorted() where !knownKeys.contains(key) {
            throw rejected(key)
        }

        var collectionEnabled = true
        if let raw = object[collectionEnabledSettingKey] {
            guard case .bool(let value) = raw else {
                throw rejected(collectionEnabledSettingKey)
            }
            collectionEnabled = value
        }

        var panelHotkeyHint = ClipboardPanelLimits.defaultHotkeyHint
        if let raw = object[panelHotkeyHintSettingKey] {
            guard case .string(let value) = raw,
                !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                value.unicodeScalars.count
                    <= ClipboardPanelLimits.maxHotkeyHintCodePoints else {
                throw rejected(panelHotkeyHintSettingKey)
            }
            panelHotkeyHint = value
        }

        var maxDisplayCount = ClipboardPanelLimits.defaultMaxDisplayCount
        if let raw = object[maxDisplayCountSettingKey] {
            guard case .number(let number) = raw,
                let value = number.intValue,
                value >= Int64(ClipboardPanelLimits.minimumMaxDisplayCount),
                value <= Int64(ClipboardPanelLimits.maximumMaxDisplayCount) else {
                throw rejected(maxDisplayCountSettingKey)
            }
            maxDisplayCount = Int(value)
        }

        return ClipboardPanelSettings(
            uncheckedCollectionEnabled: collectionEnabled,
            uncheckedPanelHotkeyHint: panelHotkeyHint,
            uncheckedMaxDisplayCount: maxDisplayCount
        )
    }
}
