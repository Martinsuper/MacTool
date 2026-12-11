//
// LauncherPluginTypes.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/Launcher
//
// 启动器插件领域值类型（T44，docs/plugin-implementation-tasks.md T44）：
// - 本域只以自建值类型建模应用条目与启动目标，不导入 PlatformServices
//   的应用原语类型；宿主装配层负责 T27-05 后端与本域类型之间的映射；
// - 搜索语义纯函数：查询归一化（去全部空白、大小写不敏感）后按
//   「名称前缀 > 名称包含 > bundle ID 包含 > 字符子序模糊」质量分层，
//   同层按显示名小写 → bundle ID 确定性排序；空查询走最近使用序；
// - 条目/目标构造全校验（bundle ID 去首尾空白后非空且不含空白、
//   显示名非空、进程标识为正数），非法以 PluginError 结构化拒绝。
//

import Foundation
import PluginSDK

// MARK: - 额度与缺省

/// 启动器搜索额度常量：结果上限可注入，缺省 20（与设置 schema 默认一致），
/// 设置与领域两端共同执行的合法域为 1...100；查询文本最长 256 码点。
public enum LauncherPluginLimits {
    /// 结果条数下限。
    public static let minimumMaxResults = 1
    /// 结果条数上限（设置 schema maximum 与领域校验共用单点来源）。
    public static let maximumMaxResults = 100
    /// 缺省结果上限（设置缺字段时应用）。
    public static let defaultMaxResults = 20
    /// 查询文本最大码点数（输入 schema maxLength 与处理器校验共用）。
    public static let maxQueryCodePoints = 256
    /// bundle ID 最大码点数（输入/输出 schema 与领域校验共用）。
    public static let maxBundleIDCodePoints = 256
    /// 显示名最大码点数（输出 schema 与领域校验共用）。
    public static let maxDisplayNameCodePoints = 256
}

// MARK: - 共享校验

/// 本域共享的标识校验（口径与 T27-05 应用原语一致：bundle ID 去首尾
/// 空白后非空且不含空白字符，进程标识必须为正数）。
enum LauncherPluginValidation {
    /// 规范化并校验 bundle ID：去除首尾空白后非空、不含空白、长度受限。
    static func validatedBundleID(_ value: String, label: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            trimmed.unicodeScalars.count <= LauncherPluginLimits.maxBundleIDCodePoints,
            trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw PluginError.invalidState(
                "\(label)不能为空、不能包含空白字符且最长 "
                    + "\(LauncherPluginLimits.maxBundleIDCodePoints) 码点"
            )
        }
        return trimmed
    }

    /// 校验显示名：去除首尾空白后非空且长度受限，返回规范化值。
    static func validatedDisplayName(_ value: String, label: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            trimmed.unicodeScalars.count <= LauncherPluginLimits.maxDisplayNameCodePoints else {
            throw PluginError.invalidState(
                "\(label)不能为空且最长 "
                    + "\(LauncherPluginLimits.maxDisplayNameCodePoints) 码点"
            )
        }
        return trimmed
    }

    /// 校验进程标识：必须为正数。
    static func validatedProcessIdentifier(_ value: Int32, label: String) throws -> Int32 {
        guard value > 0 else {
            throw PluginError.invalidState("\(label)必须为正数（processIdentifier: \(value)）")
        }
        return value
    }

    /// 复核已构造条目（后端经 Codable 等旁路交付时在此拦截畸形元数据）。
    static func validateEntry(_ entry: LauncherApplicationEntry) throws {
        _ = try validatedBundleID(entry.bundleID, label: "应用 bundleID")
        _ = try validatedDisplayName(entry.displayName, label: "应用显示名")
        if let processIdentifier = entry.processIdentifier {
            _ = try validatedProcessIdentifier(
                processIdentifier, label: "应用进程标识"
            )
        }
    }

    /// 复核启动目标（直接以枚举用例构造的畸形值在此拒绝，不触达后端）。
    static func validateTarget(_ target: LauncherLaunchTarget) throws {
        switch target {
        case .bundleID(let bundleID):
            _ = try validatedBundleID(bundleID, label: "启动目标 bundleID")
        case .processIdentifier(let processIdentifier):
            _ = try validatedProcessIdentifier(
                processIdentifier, label: "启动目标进程标识"
            )
        }
    }
}

// MARK: - 应用条目

/// 应用条目快照：bundle ID、显示名、进程标识（可空）与是否运行中，
/// 不含应用路径、窗口标题等隐私信息（形态对齐 T27-05 应用信息）。
public struct LauncherApplicationEntry: Sendable, Hashable, Codable {
    /// 应用 bundle 标识（已规范化：无首尾空白）。
    public let bundleID: String
    /// 应用显示名（已规范化：无首尾空白，非空）。
    public let displayName: String
    /// 进程标识；未运行（或后端无进程）时为 nil，非空时为正数。
    public let processIdentifier: Int32?
    /// 是否正在运行。
    public let isRunning: Bool

    /// 公开构造：逐项校验，非法抛 `PluginError`（kind: invalidState）。
    public init(
        bundleID: String,
        displayName: String,
        processIdentifier: Int32? = nil,
        isRunning: Bool = false
    ) throws {
        self.bundleID = try LauncherPluginValidation.validatedBundleID(
            bundleID, label: "应用 bundleID"
        )
        self.displayName = try LauncherPluginValidation.validatedDisplayName(
            displayName, label: "应用显示名"
        )
        if let processIdentifier {
            self.processIdentifier = try LauncherPluginValidation
                .validatedProcessIdentifier(processIdentifier, label: "应用进程标识")
        } else {
            self.processIdentifier = nil
        }
        self.isRunning = isRunning
    }
}

// MARK: - 启动目标

/// 启动目标：按 bundle ID 或按进程标识二选一（形态对齐 T27-05 激活目标）。
public enum LauncherLaunchTarget: Sendable, Hashable {
    /// 按 bundle 标识定位。
    case bundleID(String)
    /// 按进程标识定位。
    case processIdentifier(Int32)

    /// 校验构造（按 bundle ID）：去除首尾空白后非空且不含空白字符，
    /// 否则抛 `PluginError`（kind: invalidState）。
    public init(bundleID: String) throws {
        self = .bundleID(
            try LauncherPluginValidation.validatedBundleID(
                bundleID, label: "启动目标 bundleID"
            )
        )
    }

    /// 校验构造（按进程标识）：必须为正数，
    /// 否则抛 `PluginError`（kind: invalidState）。
    public init(processIdentifier: Int32) throws {
        self = .processIdentifier(
            try LauncherPluginValidation.validatedProcessIdentifier(
                processIdentifier, label: "启动目标进程标识"
            )
        )
    }

    /// 目标类型名（bundleID / processIdentifier），用于结构化错误注明类型。
    public var kindName: String {
        switch self {
        case .bundleID: return "bundleID"
        case .processIdentifier: return "processIdentifier"
        }
    }

    /// 目标标识值（字符串形式）：bundle ID 原值或进程标识十进制值。
    public var identifierValue: String {
        switch self {
        case .bundleID(let bundleID): return bundleID
        case .processIdentifier(let processIdentifier): return "\(processIdentifier)"
        }
    }

    /// bundle ID 型目标的标识值；进程型目标为 nil。
    public var targetBundleID: String? {
        if case .bundleID(let bundleID) = self { return bundleID }
        return nil
    }

    /// 进程型目标的标识值；bundle ID 型目标为 nil。
    public var targetProcessIdentifier: Int32? {
        if case .processIdentifier(let processIdentifier) = self {
            return processIdentifier
        }
        return nil
    }
}

// MARK: - 搜索结果与排序键

/// 匹配质量层级（排序键）：字面值即线上排序键字符串。
/// 非空查询按 `sortOrder` 升序；`recent` 仅出现在空查询结果中，
/// 该路径下层级相同、顺序由最近使用记录决定。
public enum LauncherMatchTier: String, Sendable, Hashable, Codable, CaseIterable {
    /// 名称前缀命中（归一化显示名以查询开头）。
    case namePrefix
    /// 名称包含命中（归一化显示名包含查询子串，非前缀）。
    case nameContains
    /// bundle ID 包含命中（归一化 bundle ID 包含查询子串）。
    case bundleIDContains
    /// 字符子序模糊命中（查询字符按序出现于名称或 bundle ID）。
    case fuzzySubsequence
    /// 空查询最近使用序条目（无文本匹配层级）。
    case recent

    /// 层级排序值（越小越优先）。
    public var sortOrder: Int {
        switch self {
        case .namePrefix: return 0
        case .nameContains: return 1
        case .bundleIDContains: return 2
        case .fuzzySubsequence: return 3
        case .recent: return 4
        }
    }
}

/// 搜索结果条目：应用快照与其匹配质量层级（排序键）。
public struct LauncherSearchResult: Sendable, Hashable, Codable {
    /// 命中应用快照。
    public let application: LauncherApplicationEntry
    /// 匹配质量层级（排序键）。
    public let tier: LauncherMatchTier

    /// 公开构造（应用条目本身已在构造时校验）。
    public init(application: LauncherApplicationEntry, tier: LauncherMatchTier) {
        self.application = application
        self.tier = tier
    }
}

// MARK: - 搜索范围与选项

/// 搜索范围：全部已安装应用，或仅运行中应用。
public enum LauncherSearchScope: String, Sendable, Hashable, Codable, CaseIterable {
    /// 全部应用（缺省）。
    case all
    /// 仅运行中应用。
    case runningOnly
}

/// 一次搜索的生效选项（设置解码结果 + 注入的最近使用记录）。
public struct LauncherSearchOptions: Sendable, Equatable {
    /// 结果条数上限（1...100）。
    public let maxResults: Int
    /// 是否启用字符子序模糊层（关闭时该层条目不进入结果）。
    public let fuzzyMatchingEnabled: Bool
    /// 搜索范围。
    public let searchScope: LauncherSearchScope
    /// 最近使用记录（bundle ID 序列，最近在前；空表示无记录）。
    public let recentlyUsedBundleIDs: [String]

    /// 缺省选项：上限 20、模糊启用、范围全部、无最近记录。
    public static let defaults = LauncherSearchOptions(
        uncheckedMaxResults: LauncherPluginLimits.defaultMaxResults,
        fuzzyMatchingEnabled: true,
        searchScope: .all,
        recentlyUsedBundleIDs: []
    )

    /// 未校验构造（仅供已校验常量使用）。
    private init(
        uncheckedMaxResults: Int,
        fuzzyMatchingEnabled: Bool,
        searchScope: LauncherSearchScope,
        recentlyUsedBundleIDs: [String]
    ) {
        self.maxResults = uncheckedMaxResults
        self.fuzzyMatchingEnabled = fuzzyMatchingEnabled
        self.searchScope = searchScope
        self.recentlyUsedBundleIDs = recentlyUsedBundleIDs
    }

    /// 公开构造：结果上限必须在合法域内，否则抛 `PluginError`。
    public init(
        maxResults: Int = LauncherPluginLimits.defaultMaxResults,
        fuzzyMatchingEnabled: Bool = true,
        searchScope: LauncherSearchScope = .all,
        recentlyUsedBundleIDs: [String] = []
    ) throws {
        guard maxResults >= LauncherPluginLimits.minimumMaxResults,
            maxResults <= LauncherPluginLimits.maximumMaxResults else {
            throw PluginError.invalidState(
                "结果上限必须在 \(LauncherPluginLimits.minimumMaxResults)"
                    + "...\(LauncherPluginLimits.maximumMaxResults) 内（maxResults: \(maxResults)）",
                details: .object([
                    "maxResults": .number(.int(Int64(maxResults)))
                ])
            )
        }
        self.init(
            uncheckedMaxResults: maxResults,
            fuzzyMatchingEnabled: fuzzyMatchingEnabled,
            searchScope: searchScope,
            recentlyUsedBundleIDs: recentlyUsedBundleIDs
        )
    }
}

// MARK: - 设置值类型

/// 启动器设置：搜索范围、结果上限、模糊匹配开关。
/// schema 与缺省值冻结在清单工厂；缺字段时以缺省值补齐，
/// 字段类型错误、枚举越域、数值越界或未知键一律拒绝（非法值拒绝执行）。
public struct LauncherPluginSettings: Sendable, Equatable {
    /// 设置键：搜索范围。
    public static let searchScopeSettingKey = "searchScope"
    /// 设置键：结果上限。
    public static let maxResultsSettingKey = "maxResults"
    /// 设置键：模糊匹配开关。
    public static let fuzzyMatchingEnabledSettingKey = "fuzzyMatchingEnabled"

    /// 全部已知设置键集合（解码时校验无未知键）。
    static let knownKeys: Set<String> = [
        searchScopeSettingKey, maxResultsSettingKey, fuzzyMatchingEnabledSettingKey
    ]

    /// 搜索范围（缺省：全部）。
    public let searchScope: LauncherSearchScope
    /// 结果上限（缺省：20）。
    public let maxResults: Int
    /// 模糊匹配开关（缺省：启用）。
    public let fuzzyMatchingEnabled: Bool

    /// schema 缺省值对应的设置。
    public static let defaults = LauncherPluginSettings(
        uncheckedSearchScope: .all,
        uncheckedMaxResults: LauncherPluginLimits.defaultMaxResults,
        uncheckedFuzzyMatchingEnabled: true
    )

    /// 未校验构造（仅供已校验常量使用）。
    private init(
        uncheckedSearchScope: LauncherSearchScope,
        uncheckedMaxResults: Int,
        uncheckedFuzzyMatchingEnabled: Bool
    ) {
        self.searchScope = uncheckedSearchScope
        self.maxResults = uncheckedMaxResults
        self.fuzzyMatchingEnabled = uncheckedFuzzyMatchingEnabled
    }

    /// 公开构造：结果上限必须在合法域内，否则抛 `PluginError`。
    public init(
        searchScope: LauncherSearchScope = .all,
        maxResults: Int = LauncherPluginLimits.defaultMaxResults,
        fuzzyMatchingEnabled: Bool = true
    ) throws {
        guard maxResults >= LauncherPluginLimits.minimumMaxResults,
            maxResults <= LauncherPluginLimits.maximumMaxResults else {
            throw PluginError.invalidState(
                "启动器设置 maxResults 必须在 "
                    + "\(LauncherPluginLimits.minimumMaxResults)"
                    + "...\(LauncherPluginLimits.maximumMaxResults) 内（实际: \(maxResults)）",
                details: .object([
                    "key": .string(Self.maxResultsSettingKey),
                    "maxResults": .number(.int(Int64(maxResults)))
                ])
            )
        }
        self.init(
            uncheckedSearchScope: searchScope,
            uncheckedMaxResults: maxResults,
            uncheckedFuzzyMatchingEnabled: fuzzyMatchingEnabled
        )
    }

    /// 由配置快照值对象解码：缺字段取缺省值；任一字段非法或出现
    /// 未知键抛 `PluginError`（kind: invalidState，details 仅含键名）。
    public static func decode(values: JSONValue) throws -> LauncherPluginSettings {
        guard case .object(let object) = values else {
            throw PluginError.invalidState("启动器设置快照必须为 JSON 对象")
        }
        func rejected(_ key: String) -> PluginError {
            PluginError.invalidState(
                "启动器设置非法值（键: \(key)）",
                details: .object(["key": .string(key)])
            )
        }
        for key in object.keys.sorted() where !knownKeys.contains(key) {
            throw rejected(key)
        }

        var scope = LauncherSearchScope.all
        if let raw = object[searchScopeSettingKey] {
            guard case .string(let text) = raw,
                let parsed = LauncherSearchScope(rawValue: text) else {
                throw rejected(searchScopeSettingKey)
            }
            scope = parsed
        }

        var maxResults = LauncherPluginLimits.defaultMaxResults
        if let raw = object[maxResultsSettingKey] {
            guard case .number(let number) = raw,
                let value = number.intValue,
                value >= Int64(LauncherPluginLimits.minimumMaxResults),
                value <= Int64(LauncherPluginLimits.maximumMaxResults) else {
                throw rejected(maxResultsSettingKey)
            }
            maxResults = Int(value)
        }

        var fuzzyMatchingEnabled = true
        if let raw = object[fuzzyMatchingEnabledSettingKey] {
            guard case .bool(let value) = raw else {
                throw rejected(fuzzyMatchingEnabledSettingKey)
            }
            fuzzyMatchingEnabled = value
        }

        return LauncherPluginSettings(
            uncheckedSearchScope: scope,
            uncheckedMaxResults: maxResults,
            uncheckedFuzzyMatchingEnabled: fuzzyMatchingEnabled
        )
    }
}

// MARK: - 搜索领域逻辑

/// 启动器搜索纯逻辑：归一化、质量分层、确定性排序与上限截断。
/// 无系统依赖，同一输入恒产出同一输出（确定性可测）。
public enum LauncherSearchDomain {
    /// 匹配归一化：去除全部空白字符并转小写。
    public static func normalizedMatchingText(_ raw: String) -> String {
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars
        where !CharacterSet.whitespacesAndNewlines.contains(scalar) {
            scalars.append(scalar)
        }
        return String(String.UnicodeScalarView(scalars)).lowercased()
    }

    /// 查询归一化（与候选文本同口径）。
    public static func normalizedQuery(_ raw: String) -> String {
        normalizedMatchingText(raw)
    }

    /// 字符子序判定：针串字符在干串中按序出现（不要求连续）。
    public static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var iterator = haystack.makeIterator()
        for character in needle {
            var found = false
            while let next = iterator.next() {
                if next == character {
                    found = true
                    break
                }
            }
            if !found { return false }
        }
        return true
    }

    /// 计算单个条目相对已归一化查询的最高匹配层级；无命中返回 nil。
    /// 查询必须非空（空查询走最近使用序，不经本函数）。
    public static func matchTier(
        forNormalizedQuery normalizedQuery: String,
        application: LauncherApplicationEntry,
        fuzzyMatchingEnabled: Bool
    ) -> LauncherMatchTier? {
        let name = normalizedMatchingText(application.displayName)
        let bundle = normalizedMatchingText(application.bundleID)
        if name.hasPrefix(normalizedQuery) {
            return .namePrefix
        }
        if name.contains(normalizedQuery) {
            return .nameContains
        }
        if bundle.contains(normalizedQuery) {
            return .bundleIDContains
        }
        if fuzzyMatchingEnabled,
            isSubsequence(normalizedQuery, of: name)
                || isSubsequence(normalizedQuery, of: bundle) {
            return .fuzzySubsequence
        }
        return nil
    }

    /// 执行搜索：先按范围过滤，再分层/最近序排序，最后按上限截断。
    public static func search(
        applications: [LauncherApplicationEntry],
        query: String,
        options: LauncherSearchOptions
    ) -> [LauncherSearchResult] {
        let scoped: [LauncherApplicationEntry]
        switch options.searchScope {
        case .all:
            scoped = applications
        case .runningOnly:
            scoped = applications.filter(\.isRunning)
        }

        let normalized = normalizedQuery(query)
        let ordered: [LauncherSearchResult]
        if normalized.isEmpty {
            ordered = recentOrderResults(scoped: scoped, options: options)
        } else {
            var ranked: [(tier: LauncherMatchTier, application: LauncherApplicationEntry)] = []
            ranked.reserveCapacity(scoped.count)
            for application in scoped {
                if let tier = matchTier(
                    forNormalizedQuery: normalized,
                    application: application,
                    fuzzyMatchingEnabled: options.fuzzyMatchingEnabled
                ) {
                    ranked.append((tier: tier, application: application))
                }
            }
            ranked.sort { lhs, rhs in
                if lhs.tier.sortOrder != rhs.tier.sortOrder {
                    return lhs.tier.sortOrder < rhs.tier.sortOrder
                }
                return comesBeforeInSearchOrder(lhs.application, rhs.application)
            }
            ordered = ranked.map {
                LauncherSearchResult(application: $0.application, tier: $0.tier)
            }
        }
        return Array(ordered.prefix(options.maxResults))
    }

    /// 同层确定性次序：显示名小写升序 → bundle ID 升序 → 进程标识升序
    /// （nil 进程标识殿后），保证任意输入顺序下输出全等。
    private static func comesBeforeInSearchOrder(
        _ lhs: LauncherApplicationEntry,
        _ rhs: LauncherApplicationEntry
    ) -> Bool {
        let leftName = lhs.displayName.lowercased()
        let rightName = rhs.displayName.lowercased()
        if leftName != rightName { return leftName < rightName }
        if lhs.bundleID != rhs.bundleID { return lhs.bundleID < rhs.bundleID }
        return (lhs.processIdentifier ?? Int32.max) < (rhs.processIdentifier ?? Int32.max)
    }

    /// 空查询最近使用序：最近记录命中的条目按记录顺序在前，其余按
    /// 运行中优先（同组内显示名小写 → bundle ID）。无任何记录时
    /// 全部条目走运行中优先序。层级恒为 `recent`。
    private static func recentOrderResults(
        scoped: [LauncherApplicationEntry],
        options: LauncherSearchOptions
    ) -> [LauncherSearchResult] {
        var seenBundleIDs: Set<String> = []
        var ordered: [LauncherApplicationEntry] = []
        for rawBundleID in options.recentlyUsedBundleIDs {
            let bundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bundleID.isEmpty, seenBundleIDs.insert(bundleID).inserted else { continue }
            if let entry = scoped.first(where: { $0.bundleID == bundleID }) {
                ordered.append(entry)
            }
        }
        let remaining = scoped.filter { !seenBundleIDs.contains($0.bundleID) }
        let sortedRemaining = remaining.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning && !rhs.isRunning }
            return comesBeforeInSearchOrder(lhs, rhs)
        }
        ordered.append(contentsOf: sortedRemaining)
        return ordered.map { LauncherSearchResult(application: $0, tier: .recent) }
    }
}
