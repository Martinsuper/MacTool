//
// StatusMenuCustomization.swift
// MacTool App · PluginPlatform（应用组装面，不引用业务 Controller）
//
// 状态栏菜单的用户自定义（宿主设置页「状态栏菜单」页维护）：
// - 菜单栏图标：showStatusItem 三态（nil=从未设置，默认显示；显式
//   true/false 按用户选择持久化）。旧版单体应用遗留键
//   （feature.menuBar.enabled / hideStatusItem）不参与解析——其值由已
//   移除的代码路径写入，遵循会让图标永久消失（见 MacToolAppDelegate）；
// - 是否折叠：全局默认（defaultCollapsed）+ 每插件覆盖（collapsedOverrides），
//   覆盖值与全局默认相同时自动清除覆盖，回到「跟随全局」；
// - 是否展示：每插件（hiddenPluginIDs）与每命令（hiddenCommandIDs）两级，
//   插件被隐藏时其下命令的开关在设置页一并禁用；
// - 展示顺序：pluginOrder 为用户拖拽后的插件 ID 序列，未列入的插件
//   （新装）按快照原序追加在其后，不改变既有相对顺序；commandOrder
//   为每插件内菜单项的用户顺序（拖拽排序），未列入的命令同理追加；
// - 标题槽：titleSlotPluginID/StatusKey/Style 选定占用状态项标题的插件、状态行
//   与呈现样式（文字/圆环/圆环+文字），数值行见 AppDelegate 的刷新与绘制。
// 本配置是宿主界面偏好而非插件业务数据：只存 UserDefaults 单个 JSON 键，
// 不进插件管理存储 / 声明式设置存储（避免与插件进程的设置缝隙耦合，
// 也避免卸载插件时连带丢失其菜单偏好——重装后自动恢复）。
// 菜单每次打开时由 PluginMenuBuilder 实时读取，设置修改下一次
// 打开状态栏菜单即生效，无需重启或通知。
//

import Foundation
import PluginSDK

/// 菜单栏标题槽呈现样式（原始值持久化）：仅文字 / 仅圆环 / 圆环+文字（缺省）/
/// 多圆环+文字（并排多枚嵌套层圆环，行数取描述中带 fractions 的前三行，右侧跟随
/// 所选行文本）/ 多圆环+贴身数字（每枚环右侧紧贴该环最紧层百分比，无标题文本）。
enum TitleSlotStyle: String, CaseIterable {
    case textOnly
    case ringOnly
    case ringWithText
    case multiRingWithText
    case multiRingWithPercents

    var displayName: String {
        switch self {
        case .textOnly: "仅文字"
        case .ringOnly: "仅圆环"
        case .ringWithText: "圆环+文字"
        case .multiRingWithText: "多圆环+文字"
        case .multiRingWithPercents: "多圆环+贴身数字"
        }
    }
}

/// 状态栏菜单自定义值（Codable 值类型；缺省即现状行为：多命令折叠、全部展示、快照原序）。
struct StatusMenuCustomization: Codable, Equatable {
    /// 全局默认：多命令插件是否折叠为子菜单（缺省 true）。
    var defaultCollapsed = true
    /// 每插件折叠覆盖（插件 ID 原始字符串 → 是否折叠）；与全局默认相同的值不保留。
    var collapsedOverrides: [String: Bool] = [:]
    /// 被隐藏的插件 ID 原始字符串（排序去重存储，保证编码确定）。
    var hiddenPluginIDs: [String] = []
    /// 被隐藏的命令 ID 原始字符串（排序去重存储）。
    var hiddenCommandIDs: [String] = []
    /// 用户排序后的插件 ID 原始字符串序列（仅相对顺序有意义）。
    var pluginOrder: [String] = []
    /// 每插件内的用户命令顺序（插件 ID 原始字符串 → 命令 ID 原始字符串序列）。
    var commandOrder: [String: [String]] = [:]
    /// 菜单栏图标显隐：nil 表示从未设置（默认显示），仅由设置页开关写入。
    var showStatusItem: Bool?
    /// 菜单栏标题槽插件 ID（原始字符串）：该插件占用状态项标题显示其管理状态，
    /// nil 表示不显示（图标旁无文本）。仅宿主设置页写入，插件卸载后失效自动清空。
    var titleSlotPluginID: String?
    /// 标题槽状态行 key（插件 manage 描述 status 行的 key）；nil 取首行。
    var titleSlotStatusKey: String?
    /// 标题槽呈现样式原始值（见 TitleSlotStyle）；nil 按缺省样式（圆环+文字）。
    var titleSlotStyle: String?

    init(
        defaultCollapsed: Bool = true,
        collapsedOverrides: [String: Bool] = [:],
        hiddenPluginIDs: [String] = [],
        hiddenCommandIDs: [String] = [],
        pluginOrder: [String] = [],
        commandOrder: [String: [String]] = [:],
        showStatusItem: Bool? = nil,
        titleSlotPluginID: String? = nil,
        titleSlotStatusKey: String? = nil,
        titleSlotStyle: String? = nil
    ) {
        self.defaultCollapsed = defaultCollapsed
        self.collapsedOverrides = collapsedOverrides
        self.hiddenPluginIDs = hiddenPluginIDs
        self.hiddenCommandIDs = hiddenCommandIDs
        self.pluginOrder = pluginOrder
        self.commandOrder = commandOrder
        self.showStatusItem = showStatusItem
        self.titleSlotPluginID = titleSlotPluginID
        self.titleSlotStatusKey = titleSlotStatusKey
        self.titleSlotStyle = titleSlotStyle
    }

    /// 宽容解码：字段缺失（旧版本/手工编辑）时逐项取缺省，不因单字段缺失整份丢失。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        defaultCollapsed = try container.decodeIfPresent(Bool.self, forKey: .defaultCollapsed) ?? true
        collapsedOverrides = try container.decodeIfPresent([String: Bool].self, forKey: .collapsedOverrides) ?? [:]
        hiddenPluginIDs = try container.decodeIfPresent([String].self, forKey: .hiddenPluginIDs) ?? []
        hiddenCommandIDs = try container.decodeIfPresent([String].self, forKey: .hiddenCommandIDs) ?? []
        pluginOrder = try container.decodeIfPresent([String].self, forKey: .pluginOrder) ?? []
        commandOrder = try container.decodeIfPresent([String: [String]].self, forKey: .commandOrder) ?? [:]
        showStatusItem = try container.decodeIfPresent(Bool.self, forKey: .showStatusItem)
        titleSlotPluginID = try container.decodeIfPresent(String.self, forKey: .titleSlotPluginID)
        titleSlotStatusKey = try container.decodeIfPresent(String.self, forKey: .titleSlotStatusKey)
        titleSlotStyle = try container.decodeIfPresent(String.self, forKey: .titleSlotStyle)
    }

    // MARK: - 有效值查询

    /// 菜单栏图标是否显示：显式设置优先，缺失（从未设置/旧配置升级）默认显示。
    var showsStatusItem: Bool { showStatusItem ?? true }

    /// 标题槽生效样式：缺失/非法值按缺省样式（圆环+文字）。
    var titleSlotStyleValue: TitleSlotStyle {
        titleSlotStyle.flatMap { TitleSlotStyle(rawValue: $0) } ?? .ringWithText
    }

    /// 该插件是否折叠为子菜单：优先插件覆盖，缺省跟随全局默认。
    func isCollapsed(_ pluginID: PluginID) -> Bool {
        collapsedOverrides[pluginID.rawValue] ?? defaultCollapsed
    }

    /// 该插件是否设了折叠覆盖（设置页据此显示「跟随全局默认」恢复入口）。
    func hasCollapsedOverride(_ pluginID: PluginID) -> Bool {
        collapsedOverrides[pluginID.rawValue] != nil
    }

    /// 该插件是否在状态栏菜单中展示。
    func isPluginVisible(_ pluginID: PluginID) -> Bool {
        !hiddenPluginIDs.contains(pluginID.rawValue)
    }

    /// 该命令是否在状态栏菜单中展示（与所属插件的可见性独立判定）。
    func isCommandVisible(_ commandID: CommandID) -> Bool {
        !hiddenCommandIDs.contains(commandID.rawValue)
    }

    /// 按用户顺序重排插件 ID：pluginOrder 中已存在的在先（按其序），
    /// 其余按入参原序追加；pluginOrder 中的失效 ID（已卸载）忽略。
    func orderedPluginIDs(_ pluginIDs: [PluginID]) -> [PluginID] {
        Self.orderedRawValues(preferred: pluginOrder, present: pluginIDs.map(\.rawValue))
            .compactMap { try? PluginID($0) }
    }

    /// 按用户顺序重排某插件内的命令 ID（口径同 orderedPluginIDs）。
    func orderedCommandIDs(_ commandIDs: [CommandID], pluginID: PluginID) -> [CommandID] {
        Self.orderedRawValues(
            preferred: commandOrder[pluginID.rawValue] ?? [],
            present: commandIDs.map(\.rawValue)
        )
        .compactMap { try? CommandID($0) }
    }

    /// 顺序合成（插件/命令共用）：preferred 中 present 者在先（按其序去重），
    /// present 其余者按原序追加；preferred 中的失效原始值忽略。
    private static func orderedRawValues(preferred: [String], present: [String]) -> [String] {
        let presentSet = Set(present)
        var result: [String] = []
        var seen: Set<String> = []
        for rawValue in preferred where presentSet.contains(rawValue) && seen.insert(rawValue).inserted {
            result.append(rawValue)
        }
        for rawValue in present where seen.insert(rawValue).inserted {
            result.append(rawValue)
        }
        return result
    }

    // MARK: - 修改

    /// 写入折叠覆盖；与全局默认相同即清除覆盖（恢复跟随全局）。
    mutating func setCollapsed(_ collapsed: Bool, pluginID: PluginID) {
        if collapsed == defaultCollapsed {
            collapsedOverrides.removeValue(forKey: pluginID.rawValue)
        } else {
            collapsedOverrides[pluginID.rawValue] = collapsed
        }
    }

    /// 清除折叠覆盖，恢复跟随全局默认。
    mutating func clearCollapsedOverride(pluginID: PluginID) {
        collapsedOverrides.removeValue(forKey: pluginID.rawValue)
    }

    /// 设置插件可见性（隐藏即记入 hiddenPluginIDs，显示即移除）。
    mutating func setPluginVisible(_ visible: Bool, pluginID: PluginID) {
        hiddenPluginIDs = Self.updated(hiddenPluginIDs, rawValue: pluginID.rawValue, visible: visible)
    }

    /// 设置命令可见性。
    mutating func setCommandVisible(_ visible: Bool, commandID: CommandID) {
        hiddenCommandIDs = Self.updated(hiddenCommandIDs, rawValue: commandID.rawValue, visible: visible)
    }

    /// 保存用户排序后的插件序列。
    mutating func setPluginOrder(_ pluginIDs: [PluginID]) {
        pluginOrder = pluginIDs.map(\.rawValue)
    }

    /// 保存某插件内用户排序后的命令序列（组内菜单顺序）。
    mutating func setCommandOrder(_ commandIDs: [CommandID], pluginID: PluginID) {
        commandOrder[pluginID.rawValue] = commandIDs.map(\.rawValue)
    }

    /// 隐藏集合的增删（保持排序去重，编码结果确定）。
    private static func updated(_ values: [String], rawValue: String, visible: Bool) -> [String] {
        var set = Set(values)
        if visible {
            set.remove(rawValue)
        } else {
            set.insert(rawValue)
        }
        return set.sorted()
    }
}

/// 状态栏菜单自定义的持久化缝隙（UserDefaults 单键 JSON）。菜单构建与
/// 设置页共用同一缝隙、同一键，保证两边看到同一份配置；测试可注入
/// 独立 suite 的 UserDefaults 互不干扰。
struct StatusMenuCustomizationStore {
    /// 持久化键（带版本后缀，未来 schema 升级走新键迁移而不破坏旧偏好）。
    static let defaultsKey = "host.statusMenuCustomization.v1"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// 读取当前配置；无键或解码失败（损坏/被手工编辑坏）时返回缺省值，不抛错。
    func load() -> StatusMenuCustomization {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let customization = try? JSONDecoder().decode(StatusMenuCustomization.self, from: data)
        else { return StatusMenuCustomization() }
        return customization
    }

    /// 保存配置（编码失败仅静默放弃本次保存，下次菜单构建仍按旧值/缺省值运行）。
    func save(_ customization: StatusMenuCustomization) {
        guard let data = try? JSONEncoder().encode(customization) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
