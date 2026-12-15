//
// PluginManagementPageModels.swift
// MacTool 插件平台 · PluginUI 模块 · ManagementPage
//
// 插件管理页面模型（T42，docs/plugin-implementation-tasks.md T42；
// docs/plugin-architecture.md 第 8、10、12 节）：
// - 条目为纯值类型，由 App 接线层从管理记录（T31）、描述目录、诊断
//   快照（T28）与保留存储（T34）映射而来；只允许导入 PluginSDK 与
//   Foundation，不导入 AppKit/SwiftUI，不接触存储、目录与运行句柄；
// - 条目绝不包含配置正文、凭据与运行句柄：授权仅为能力 ID 列表，
//   健康/信任仅为类别标签，版本仅为语义版本值；
// - 分组、检索、排序与动作可用性均为可单测纯函数，排序确定性由
//   「显示名（小写）→ 插件 ID」双键保证，组序恒为已启用/已停用/
//   仅保留数据。
//

import Foundation
import PluginSDK

// MARK: - 健康与信任标签

/// 健康标签：与诊断层 PluginHealthState 原始值同口径，但本模块
/// 不依赖 PlatformServices，由 App 接线层以原始值令牌映射传入。
public enum PluginManagementHealthLabel: String, Sendable, Equatable, CaseIterable {
    /// 尚未观测到任何运行记录。
    case unknown
    /// 未被暂停或隔离，可正常激活。
    case healthy
    /// 窗口内连续异常崩溃达到阈值，已暂停，需显式恢复。
    case pausedCrashLoop
    /// 原生残留隔离：仅宿主重启可清除，普通恢复不可放行。
    case quarantinedNativeResidual

    /// 由诊断原始值令牌映射；无法识别（含 nil）归 unknown。
    public init(token: String?) {
        self = token.flatMap { PluginManagementHealthLabel(rawValue: $0) } ?? .unknown
    }

    /// 是否允许激活（暂停/隔离均拒绝激活，与诊断层 canActivate 同口径）。
    public var canActivate: Bool {
        self == .unknown || self == .healthy
    }
}

/// 信任标签：完整性与发布者信任的类别化呈现，绝不冒充已验签状态。
public enum PluginManagementTrustLabel: String, Sendable, Equatable, CaseIterable {
    /// 无可用信任信息。
    case unknown
    /// 已由信任策略判定可信。
    case trusted
    /// 完整性通过但需宿主确认后方可安装。
    case confirmationRequired
    /// 已被信任策略拒绝。
    case rejected
    /// 开发模式未签名（完整性通过，明确标记，不冒充已验签）。
    case unsignedDevelopment

    /// 由信任/签名原始值令牌映射；无法识别（含 nil）归 unknown。
    public init(token: String?) {
        self = token.flatMap { PluginManagementTrustLabel(rawValue: $0) } ?? .unknown
    }
}

// MARK: - 管理页条目

/// 管理页列表条目：由 App 接线层映射的只读快照值，不含配置正文、
/// 凭据与任何运行句柄。
public struct PluginManagementEntry: Sendable, Hashable, Identifiable {
    /// 插件稳定命名空间 ID（条目身份）。
    public var id: PluginID { pluginID }

    /// 插件稳定命名空间 ID。
    public let pluginID: PluginID
    /// 展示名称（来自目录清单；无清单时由接线层以插件 ID 填充）。
    public let displayName: String
    public let summary: String
    public let declaredCapabilities: [CapabilityID]
    /// 声明了插件自有设置命令（settings 命令存在；行内「设置」走插件窗口时用）。
    public let hasSettings: Bool
    /// 在宿主统一设置页有详情入口（声明了设置贡献/settings 命令/manage 命令
    /// 任一；行内「设置」优先直达宿主设置页 tab）。缺省 false，旧构造免改。
    public let hasHostSettings: Bool
    /// 是否存在管理记录（T31）。无记录条目不可启停、更新或卸载，
    /// 仅保留数据条目只对恢复动作开放。
    public let hasManagementRecord: Bool
    public let isBundled: Bool
    /// 活动版本；无记录无保留条目为 nil。
    public let activeVersion: SemanticVersion?
    /// 启用意图（用户意图，非运行状态）；无记录恒为 false。
    public let enabledIntent: Bool
    /// 是否已激活（运行态观测值，由宿主启动报告与管理页动作维护）。
    public let isActivated: Bool
    /// 已授权能力 ID 快照（排序后；不含任何凭据值）。
    public let grantedCapabilities: [CapabilityID]
    /// 健康标签（类别令牌，不回显诊断正文）。
    public let healthLabel: PluginManagementHealthLabel
    /// 信任标签（类别令牌，不回显签名细节）。
    public let trustLabel: PluginManagementTrustLabel
    /// 是否存在可恢复的保留数据（T34 独立保留存储）。
    public let hasRetainedData: Bool
    /// 是否检出更高候选版本（由接线层按包目录扫描填充）。
    public let updateAvailable: Bool
    /// 可用候选版本；与 updateAvailable 同步，无候选为 nil。
    public let availableUpdateVersion: SemanticVersion?
    /// 是否运行于共享 Extension Host（TypeScript 插件）；缺省 false，旧构造免改。
    public let isExtensionHost: Bool
    /// 运行模式中文标签（如「TypeScript (Extension Host)」）；无清单时为 nil。
    public let executionModeLabel: String?
    /// 清单声明的 MCP 工具名（按声明顺序；无工具为空数组）。
    public let mcpToolNames: [String]

    /// 公开构造（纯组装；一致性口径见字段注释）。
    public init(
        pluginID: PluginID,
        displayName: String,
        hasManagementRecord: Bool,
        activeVersion: SemanticVersion?,
        enabledIntent: Bool,
        isActivated: Bool,
        grantedCapabilities: [CapabilityID],
        healthLabel: PluginManagementHealthLabel,
        trustLabel: PluginManagementTrustLabel,
        hasRetainedData: Bool,
        updateAvailable: Bool,
        availableUpdateVersion: SemanticVersion? = nil,
        isBundled: Bool = false,
        summary: String = "",
        declaredCapabilities: [CapabilityID] = [],
        hasSettings: Bool = false,
        hasHostSettings: Bool = false,
        isExtensionHost: Bool = false,
        executionModeLabel: String? = nil,
        mcpToolNames: [String] = []
    ) {
        self.pluginID = pluginID
        self.displayName = displayName
        self.summary = summary
        self.declaredCapabilities = declaredCapabilities
        self.hasSettings = hasSettings
        self.hasHostSettings = hasHostSettings
        self.hasManagementRecord = hasManagementRecord
        self.isBundled = isBundled
        self.activeVersion = activeVersion
        self.enabledIntent = enabledIntent
        self.isActivated = isActivated
        self.grantedCapabilities = grantedCapabilities
        self.healthLabel = healthLabel
        self.trustLabel = trustLabel
        self.hasRetainedData = hasRetainedData
        self.updateAvailable = updateAvailable
        self.availableUpdateVersion = availableUpdateVersion
        self.isExtensionHost = isExtensionHost
        self.executionModeLabel = executionModeLabel
        self.mcpToolNames = mcpToolNames
    }

    /// 所属分组：无记录且有保留数据归仅保留数据组；其余（有管理记录）归
    /// 已安装组——启停不改变分组与位置，列表按名称固定顺序呈现。
    public var group: PluginManagementGroup {
        if !hasManagementRecord && hasRetainedData {
            return .retainedOnly
        }
        return .installed
    }

    /// 动作可用性纯判定（见 PluginManagementAction 规则表）。
    public func isActionAvailable(_ action: PluginManagementAction) -> Bool {
        PluginManagementActionAvailability.isAvailable(action, for: self)
    }
}

// MARK: - 分组

/// 管理页分组：组序恒定（已安装 → 仅保留数据）。有管理记录的插件
/// 不再按启用意图分组：启停只改状态与开关、不改变行位置，避免禁用
/// 后条目跳到底部的列表不稳定感。
public enum PluginManagementGroup: String, Sendable, Equatable, CaseIterable {
    /// 已安装（有管理记录，含已启用与已停用意图）。
    case installed
    /// 仅保留数据（已卸载、无管理记录、有保留条目）。
    case retainedOnly

    /// 组标题。
    public var title: String {
        switch self {
        case .installed: return "已安装"
        case .retainedOnly: return "仅保留数据"
        }
    }

    /// 组间排序键（越小越靠前）。
    public var order: Int {
        switch self {
        case .installed: return 0
        case .retainedOnly: return 1
        }
    }
}

/// 一个分组节：组内条目已按确定性规则排序。
public struct PluginManagementSection: Sendable, Hashable {
    /// 分组。
    public let group: PluginManagementGroup
    /// 组内条目（显示名小写 → 插件 ID 双键排序）。
    public let entries: [PluginManagementEntry]

    /// 公开构造。
    public init(group: PluginManagementGroup, entries: [PluginManagementEntry]) {
        self.group = group
        self.entries = entries
    }

    /// 分组 + 检索 + 排序纯函数：搜索文本经空白裁剪与小写归一化后
    /// 按插件 ID 原始值或显示名子串过滤（空文本不过滤）；组内按
    /// 「显示名（小写）→ 插件 ID」排序；空组省略，组序恒定。启用意图
    /// 不参与排序，启停时行位置恒定（状态变化只改条目字段）。
    public static func grouped(
        entries: [PluginManagementEntry],
        searchText: String
    ) -> [PluginManagementSection] {
        let needle = searchText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let filtered = needle.isEmpty
            ? entries
            : entries.filter { entry in
                entry.pluginID.rawValue.lowercased().contains(needle)
                    || entry.displayName.lowercased().contains(needle)
            }
        return PluginManagementGroup.allCases
            .sorted { $0.order < $1.order }
            .compactMap { group in
                let members = filtered
                    .filter { $0.group == group }
                    .sorted(by: Self.entryOrder)
                return members.isEmpty
                    ? nil
                    : PluginManagementSection(group: group, entries: members)
            }
    }

    /// 组内确定性排序：显示名小写升序，插件 ID 原始值升序兜底。
    private static func entryOrder(
        _ left: PluginManagementEntry, _ right: PluginManagementEntry
    ) -> Bool {
        let leftName = left.displayName.lowercased()
        let rightName = right.displayName.lowercased()
        if leftName != rightName { return leftName < rightName }
        return left.pluginID.rawValue < right.pluginID.rawValue
    }
}

// MARK: - 动作与可用性

/// 管理页动作：行内动作携带目标插件 ID；安装入口为占位动作
/// （选择包目录，真实选择器归后续装配）。
public enum PluginManagementAction: Sendable, Equatable, Hashable {
    /// 启用（落启用意图；首次授权门禁由接线层经 T32 处理）。
    case enable(PluginID)
    /// 停用（先停激活态再落停用意图）。
    case disable(PluginID)
    /// 激活（仅运行态启动，不改启用意图）。
    case activate(PluginID)
    /// 更新到已检出候选版本（走既有更新事务）。
    case update(PluginID)
    /// 卸载并保留数据（一步动作）。
    case uninstallRetainData(PluginID)
    /// 卸载并清除数据（须经 Presenter 两步确认后执行）。
    case uninstallPurgeData(PluginID)
    /// 恢复保留数据（接线层 T34 入口要求尚无管理记录）。
    case restoreRetainedData(PluginID)
    /// 安装入口占位（选择包目录；本波次无选择即无操作）。
    case installPlaceholder
    case openSettings(PluginID)

    /// 动作目标插件（占位动作为 nil）。
    public var pluginID: PluginID? {
        switch self {
        case .openSettings(let pluginID), .enable(let pluginID), .disable(let pluginID),
             .activate(let pluginID), .update(let pluginID),
             .uninstallRetainData(let pluginID), .uninstallPurgeData(let pluginID),
             .restoreRetainedData(let pluginID):
            return pluginID
        case .installPlaceholder:
            return nil
        }
    }
}

/// 动作可用性纯判定：无记录不可启停/更新/卸载；已激活不可重复
/// 启用或激活；保留数据不存在不可恢复；无更新标记不可更新；
/// 健康暂停/隔离不可激活。
public enum PluginManagementActionAvailability {
    /// 判定动作对条目是否可用。携带插件 ID 的动作须与条目一致；
    /// 安装占位动作恒可用。
    public static func isAvailable(
        _ action: PluginManagementAction,
        for entry: PluginManagementEntry
    ) -> Bool {
        if let target = action.pluginID, target != entry.pluginID {
            return false
        }
        switch action {
        case .openSettings:
            return entry.isActivated && entry.hasSettings
        case .installPlaceholder:
            return true
        case .enable:
            return entry.hasManagementRecord
                && !entry.enabledIntent
                && !entry.isActivated
        case .disable:
            return entry.hasManagementRecord
                && (entry.enabledIntent || entry.isActivated)
        case .activate:
            return entry.hasManagementRecord
                && entry.enabledIntent
                && !entry.isActivated
                && entry.healthLabel.canActivate
        case .update:
            return entry.hasManagementRecord && !entry.isBundled && entry.updateAvailable
        case .uninstallRetainData, .uninstallPurgeData:
            return entry.hasManagementRecord && !entry.isBundled
        case .restoreRetainedData:
            return entry.hasRetainedData && !entry.hasManagementRecord
        }
    }
}

// MARK: - 错误类别令牌

/// 错误类别令牌：只承载类别，绝不回显底层错误正文、路径或凭据。
public enum PluginManagementErrorCategory: String, Sendable, Equatable, CaseIterable {
    case invalidState
    case permissionDenied
    case dependencyUnavailable
    case cancelled
    case deadlineExceeded
    case resourceExpired
    case quotaExceeded
    case outcomeUnknown
    case staleGeneration
    case businessFailure
    case revisionConflict
    /// 非结构化错误兜底（不回显原文）。
    case unknown

    /// 由任意错误映射为类别令牌：PluginError 取其平台类别原始值
    /// （应用错误归 businessFailure），取消归 cancelled，其余归 unknown。
    public static func token(for error: Error) -> PluginManagementErrorCategory {
        if error is CancellationError {
            return .cancelled
        }
        guard let pluginError = error as? PluginError else {
            return .unknown
        }
        guard let kind = pluginError.kind else {
            return .businessFailure
        }
        return PluginManagementErrorCategory(rawValue: kind.rawValue) ?? .unknown
    }
}

// MARK: - 处理协议

/// 卸载数据处置（页面侧枚举）：与内核处置枚举一一对应，由 App
/// 接线层映射，本模块不依赖内核类型。
public enum PluginManagementUninstallDisposition: String, Sendable, Equatable, CaseIterable {
    /// 保留数据。
    case retainData
    /// 清除数据。
    case purgeData
}

/// 管理页处理协议（注入缝隙）：生产实现由 App 接线层装配既有
/// 存储与事务服务；测试以假实现注入。本模块只定义页面口径。
public protocol PluginManagementPageHandling: Sendable {
    /// 加载全量条目（已映射为页面值类型）。
    func loadEntries() async throws -> [PluginManagementEntry]

    /// 启用指定插件（落启用意图，含首次授权门禁）。
    func enable(pluginID: PluginID) async throws

    /// 停用指定插件。
    func disable(pluginID: PluginID) async throws

    /// 激活指定插件（运行态启动）。
    func activate(pluginID: PluginID) async throws

    /// 更新指定插件到已检出候选版本。
    func update(pluginID: PluginID) async throws

    /// 卸载指定插件（保留/清除由处置枚举决定）。
    func uninstall(
        pluginID: PluginID,
        disposition: PluginManagementUninstallDisposition
    ) async throws

    /// 恢复保留数据。
    func restoreRetainedData(pluginID: PluginID) async throws

    /// 安装入口占位动作（选择包目录；未选择时无操作语义）。
    func installPlaceholder() async throws
    func install(from source: URL) async throws
    func openSettings(pluginID: PluginID) async throws
}

public extension PluginManagementPageHandling {
    func install(from source: URL) async throws { throw PluginError.invalidState("不支持文件安装") }
    func openSettings(pluginID: PluginID) async throws { throw PluginError.invalidState("插件没有设置入口") }
}
