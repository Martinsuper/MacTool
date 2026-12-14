//
// CommandPaletteModel.swift
// MacTool 插件平台 · PluginUI 模块 · CommandPalette
//
// 命令面板纯逻辑层（docs/unified-ts-plugin-platform-design.md 第 5 节）：
// - 条目模型：插件命令 / 本机应用 / 动作三类，携带标题、副标题、
//   keywords、插件名与命令 ID，供模糊匹配打分与排序；
// - 模糊打分在 `CommandPaletteFuzzyMatcher` 中以纯函数实现（标题/
//   关键词/插件名加权 + 子序列兜底），MRU（最近使用）权重参与同分
//   排序与空查询默认序；
// - 视图导航栈（pushView/replaceTopView/popView）与键盘选中状态
//   （上/下/回车/Cmd+K 动作面板/Esc 先退栈再收窗）全部封装在模型内，
//   宿主执行经注入的异步闭包回调完成，本文件不依赖任何宿主模块。
//

import Foundation
import PluginSDK

// MARK: - 条目

/// 命令面板条目种类。
public enum CommandPaletteEntryKind: String, Sendable, Hashable, CaseIterable {
    /// 插件命令（经命令 ID 调用插件）。
    case pluginCommand
    /// 本机应用（经 bundleID / 路径打开）。
    case localApplication
    /// 宿主动作（无插件归属的内置动作）。
    case action
}

/// 命令面板条目：纯值类型，可直接喂给模糊匹配与视图渲染。
public struct CommandPaletteEntry: Sendable, Hashable, Identifiable {
    /// 条目稳定标识（结果集内唯一，MRU 以此记账）。
    public let id: String
    /// 条目种类。
    public let kind: CommandPaletteEntryKind
    /// 主标题。
    public let title: String
    /// 副标题（命令说明 / 应用路径等）。
    public let subtitle: String?
    /// 检索关键词（来自清单 keywords 与派生词）。
    public let keywords: [String]
    /// 归属插件 ID（插件命令类填写）。
    public let pluginID: String?
    /// 归属插件展示名（插件命令类填写，参与匹配与行尾标签）。
    public let pluginName: String?
    /// 命令 ID（插件命令类填写）。
    public let commandID: String?
    /// 本机应用 bundleID（本机应用类填写）。
    public let bundleID: String?
    /// 快捷键展示串（如 "⌘P"；nil 时不显示）。
    public let shortcut: String?
    /// Cmd+K 动作面板中可触发的动作集（缺省为空）。
    public let actions: [InteractiveAction]

    /// 公开构造（纯组装）。
    public init(
        id: String,
        kind: CommandPaletteEntryKind,
        title: String,
        subtitle: String? = nil,
        keywords: [String] = [],
        pluginID: String? = nil,
        pluginName: String? = nil,
        commandID: String? = nil,
        bundleID: String? = nil,
        shortcut: String? = nil,
        actions: [InteractiveAction] = []
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.pluginID = pluginID
        self.pluginName = pluginName
        self.commandID = commandID
        self.bundleID = bundleID
        self.shortcut = shortcut
        self.actions = actions
    }

    /// 插件命令条目工厂：id 缺省取 commandID。
    public static func pluginCommand(
        title: String,
        subtitle: String? = nil,
        keywords: [String] = [],
        pluginID: String,
        pluginName: String? = nil,
        commandID: String,
        shortcut: String? = nil,
        actions: [InteractiveAction] = []
    ) -> CommandPaletteEntry {
        CommandPaletteEntry(
            id: commandID,
            kind: .pluginCommand,
            title: title,
            subtitle: subtitle,
            keywords: keywords,
            pluginID: pluginID,
            pluginName: pluginName,
            commandID: commandID,
            shortcut: shortcut,
            actions: actions
        )
    }

    /// 本机应用条目工厂：id 缺省取 bundleID 或应用路径。
    public static func localApplication(
        title: String,
        subtitle: String? = nil,
        keywords: [String] = [],
        bundleID: String? = nil,
        applicationPath: String? = nil,
        shortcut: String? = nil
    ) -> CommandPaletteEntry {
        CommandPaletteEntry(
            id: bundleID ?? applicationPath ?? title,
            kind: .localApplication,
            title: title,
            subtitle: subtitle ?? applicationPath,
            keywords: keywords,
            bundleID: bundleID,
            shortcut: shortcut
        )
    }

    /// 宿主动作条目工厂。
    public static func action(
        id: String,
        title: String,
        subtitle: String? = nil,
        keywords: [String] = [],
        shortcut: String? = nil,
        actions: [InteractiveAction] = []
    ) -> CommandPaletteEntry {
        CommandPaletteEntry(
            id: id,
            kind: .action,
            title: title,
            subtitle: subtitle,
            keywords: keywords,
            shortcut: shortcut,
            actions: actions
        )
    }
}

// MARK: - 模糊匹配

/// 命令面板模糊匹配打分（纯函数）：查询按空白分词，每词须在任一字段
/// 命中才计分；字段权重为标题 > keywords > 插件名 > 副标题 > 标识，
/// 命中强度为整字段相等 > 前缀 > 词界子串 > 子串 > 子序列。
public enum CommandPaletteFuzzyMatcher {
    /// 字段权重表（与打分口径一一对应，测试可锚定相对序）。
    public enum FieldWeight {
        /// 标题权重。
        public static let title: Double = 3
        /// keywords 权重（取最优关键词）。
        public static let keywords: Double = 2
        /// 插件名权重。
        public static let pluginName: Double = 1.5
        /// 副标题权重。
        public static let subtitle: Double = 1
        /// 标识（commandID/id/bundleID）权重。
        public static let identifier: Double = 0.75
    }

    /// 命中强度基数（整字段相等 / 前缀 / 词界子串 / 子串 / 子序列）。
    private enum Strength {
        static let wholeField: Double = 100
        static let prefix: Double = 80
        static let wordBoundary: Double = 65
        static let substring: Double = 45
        static let subsequence: Double = 25
    }

    /// 查询对单条目的总分；任一查询词无命中返回 nil（条目被过滤）。
    /// 空查询返回 0（不额外加权，排序由调用方注入 MRU 决定）。
    public static func score(query: String, entry: CommandPaletteEntry) -> Double? {
        let tokens = normalizedTokens(query)
        guard !tokens.isEmpty else { return 0 }
        var total: Double = 0
        for token in tokens {
            guard let best = bestTokenScore(token, entry: entry) else { return nil }
            total += best
        }
        return total
    }

    /// 按查询过滤并排序：分数降序，MRU 最近优先（同分决胜），
    /// 其余保持输入序（稳定）。
    public static func sortedEntries(
        _ entries: [CommandPaletteEntry],
        query: String,
        recentEntryIDs: [String] = []
    ) -> [CommandPaletteEntry] {
        let recency = recencyRanks(recentEntryIDs)
        struct Scored {
            let offset: Int
            let entry: CommandPaletteEntry
            let score: Double
        }
        let scored = entries.enumerated().compactMap { index, entry -> Scored? in
            guard let value = score(query: query, entry: entry) else { return nil }
            return Scored(offset: index, entry: entry, score: value)
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let lhsRank = recency[lhs.entry.id] ?? Int.max
            let rhsRank = recency[rhs.entry.id] ?? Int.max
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            return lhs.offset < rhs.offset
        }.map(\.entry)
    }

    /// MRU 名次表（0 = 最近使用）。
    static func recencyRanks(_ recentEntryIDs: [String]) -> [String: Int] {
        var ranks: [String: Int] = [:]
        for (index, id) in recentEntryIDs.enumerated() where ranks[id] == nil {
            ranks[id] = index
        }
        return ranks
    }

    /// 查询归一化分词：小写、按空白切分、丢弃空词。
    static func normalizedTokens(_ query: String) -> [String] {
        query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    /// 单个查询词在条目全部字段上的最优加权分；全无命中返回 nil。
    private static func bestTokenScore(
        _ token: String, entry: CommandPaletteEntry
    ) -> Double? {
        var best: Double?
        func consider(_ field: String?, weight: Double) {
            guard let field, let strength = fieldStrength(token: token, field: field) else { return }
            let weighted = strength * weight
            if best.map({ weighted > $0 }) ?? true { best = weighted }
        }
        consider(entry.title, weight: FieldWeight.title)
        consider(entry.pluginName, weight: FieldWeight.pluginName)
        consider(entry.subtitle, weight: FieldWeight.subtitle)
        consider(entry.commandID, weight: FieldWeight.identifier)
        consider(entry.bundleID, weight: FieldWeight.identifier)
        consider(entry.id, weight: FieldWeight.identifier)
        for keyword in entry.keywords {
            consider(keyword, weight: FieldWeight.keywords)
        }
        return best
    }

    /// 查询词对单字段的命中强度；字段已小写化比较，不命中返回 nil。
    static func fieldStrength(token: String, field: String) -> Double? {
        let haystack = field.lowercased()
        if haystack == token { return Strength.wholeField }
        if haystack.hasPrefix(token) { return Strength.prefix }
        if hasWordBoundaryMatch(token: token, field: haystack) { return Strength.wordBoundary }
        if haystack.contains(token) { return Strength.substring }
        if isSubsequence(token: token, field: haystack) { return Strength.subsequence }
        return nil
    }

    /// 词界命中：以非字母数字为界切分字段，任一词以查询词开头即命中。
    private static func hasWordBoundaryMatch(token: String, field: String) -> Bool {
        field.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .contains { $0.hasPrefix(token) }
    }

    /// 子序列命中（经典模糊）：查询词字符按序出现在字段中。
    static func isSubsequence(token: String, field: String) -> Bool {
        var iterator = field.makeIterator()
        for needle in token {
            var found = false
            while let haystackCharacter = iterator.next() {
                if haystackCharacter == needle {
                    found = true
                    break
                }
            }
            if !found { return false }
        }
        return true
    }
}

// MARK: - Esc 裁决

/// `Esc` 键裁决结果：动作面板优先，其次退栈，最后收窗。
public enum CommandPaletteEscapeOutcome: Sendable, Equatable {
    /// 已关闭动作面板（仍停留在当前视图）。
    case dismissedActionPanel
    /// 已弹出栈顶视图（回到上一层）。
    case poppedView
    /// 无可退层，调用方应收起面板。
    case shouldClose
}

// MARK: - 面板模型

/// 命令面板模型：查询/结果/选中、MRU、视图导航栈与动作面板状态。
/// 全部宿主执行经注入闭包发出（`onInvokeEntry` 异步命令回调；
/// `onEvent` 交互视图事件回调），本模型不执行任何命令本身。
@MainActor
public final class CommandPaletteModel: ObservableObject {
    /// 当前查询串（变更即重算结果并重置选中到首项）。
    @Published public var query: String = "" {
        didSet { refreshResults() }
    }

    /// 过滤排序后的结果集。
    @Published public private(set) var results: [CommandPaletteEntry] = []
    /// 当前选中下标（结果集非空时恒在界内；空结果为 0）。
    @Published public private(set) var selectedIndex: Int = 0
    /// 已推入的交互视图栈（栈底为初次推入层）。
    @Published public private(set) var viewStack: [InteractiveUIView] = []
    /// Cmd+K 动作面板是否展开。
    @Published public private(set) var isActionPanelPresented: Bool = false
    /// MRU 序（最近使用在前，按条目 id 记账）。
    @Published public private(set) var recentEntryIDs: [String]

    /// 条目确认回调（回车时触发；异步，宿主负责命令执行）。
    public let onInvokeEntry: (@MainActor (CommandPaletteEntry) async -> Void)?
    /// 交互视图事件回调（推入视图内的事件转发到宿主）。
    public let onEvent: (@MainActor (InteractiveUIEvent) -> Void)?

    private var allEntries: [CommandPaletteEntry]

    /// 以条目集与注入回调构造。
    public init(
        entries: [CommandPaletteEntry],
        recentEntryIDs: [String] = [],
        onInvokeEntry: (@MainActor (CommandPaletteEntry) async -> Void)? = nil,
        onEvent: (@MainActor (InteractiveUIEvent) -> Void)? = nil
    ) {
        self.allEntries = entries
        self.recentEntryIDs = recentEntryIDs
        self.onInvokeEntry = onInvokeEntry
        self.onEvent = onEvent
        self.results = CommandPaletteFuzzyMatcher.sortedEntries(
            entries, query: "", recentEntryIDs: recentEntryIDs
        )
    }

    /// 全量条目（未过滤）。
    public var entries: [CommandPaletteEntry] { allEntries }

    /// 替换条目集并按当前查询刷新。
    public func setEntries(_ entries: [CommandPaletteEntry]) {
        allEntries = entries
        refreshResults()
    }

    // MARK: 选中状态

    /// 当前选中条目（结果集为空时为 nil）。
    public var selectedEntry: CommandPaletteEntry? {
        guard results.indices.contains(selectedIndex) else { return nil }
        return results[selectedIndex]
    }

    /// 是否有结果可确认。
    public var hasSelection: Bool { selectedEntry != nil }

    /// 下移选中（末尾回绕到首项）。
    public func moveSelectionDown() {
        moveSelection(by: 1)
    }

    /// 上移选中（首项回绕到末尾）。
    public func moveSelectionUp() {
        moveSelection(by: -1)
    }

    /// 按偏移移动选中（回绕语义；空结果无操作）。
    public func moveSelection(by offset: Int) {
        guard !results.isEmpty, offset != 0 else { return }
        let count = results.count
        selectedIndex = ((selectedIndex + offset) % count + count) % count
    }

    /// 按条目 id 选中（不在当前结果集中时无操作）。
    public func selectEntry(id: String) {
        guard let index = results.firstIndex(where: { $0.id == id }) else { return }
        selectedIndex = index
    }

    /// 回车确认：记入 MRU 并经注入回调执行；返回被确认条目（无选中为 nil）。
    @discardableResult
    public func confirmSelection() async -> CommandPaletteEntry? {
        guard let entry = selectedEntry else { return nil }
        recordUse(entryID: entry.id)
        if let onInvokeEntry {
            await onInvokeEntry(entry)
        }
        return entry
    }

    /// 记入 MRU（置顶并去重）。
    public func recordUse(entryID: String) {
        recentEntryIDs.removeAll { $0 == entryID }
        recentEntryIDs.insert(entryID, at: 0)
        if query.isEmpty {
            refreshResults(keepingSelectionID: entryID)
        }
    }

    // MARK: 视图导航栈

    /// 当前栈顶视图（栈空时为 nil，即面板展示结果列表层）。
    public var currentView: InteractiveUIView? { viewStack.last }
    /// 是否正展示已推入视图层。
    public var isShowingPushedView: Bool { !viewStack.isEmpty }
    /// 能否再退一栈。
    public var canPopView: Bool { !viewStack.isEmpty }

    /// 推入新视图层（关闭动作面板）。
    public func pushView(_ view: InteractiveUIView) {
        viewStack.append(view)
        isActionPanelPresented = false
    }

    /// 替换栈顶视图层（栈空时等价于推入）。
    public func replaceTopView(_ view: InteractiveUIView) {
        if viewStack.isEmpty {
            viewStack.append(view)
        } else {
            viewStack[viewStack.count - 1] = view
        }
        isActionPanelPresented = false
    }

    /// 弹出栈顶视图层并返回被弹层（栈空返回 nil，不发 viewClosed）。
    @discardableResult
    public func popView() -> InteractiveUIView? {
        defer { isActionPanelPresented = false }
        return viewStack.popLast()
    }

    /// 清空导航栈回到结果列表层。
    public func resetNavigation() {
        viewStack.removeAll()
        isActionPanelPresented = false
    }

    // MARK: 动作面板（Cmd+K）

    /// 选中条目的可触发动作集（无选中或无动作时为空）。
    public var selectedEntryActions: [InteractiveAction] {
        selectedEntry?.actions ?? []
    }

    /// 切换动作面板（无选中条目或其动作集为空时为无操作且保持关闭）。
    public func toggleActionPanel() {
        if isActionPanelPresented {
            isActionPanelPresented = false
        } else if selectedEntry != nil, !selectedEntryActions.isEmpty {
            isActionPanelPresented = true
        }
    }

    /// 展开动作面板（无可选动作时无操作）。
    public func presentActionPanel() {
        guard selectedEntry != nil, !selectedEntryActions.isEmpty else { return }
        isActionPanelPresented = true
    }

    /// 关闭动作面板。
    public func dismissActionPanel() {
        isActionPanelPresented = false
    }

    /// 触发动作面板第 index 项：经事件回调发出 actionTriggered 并关闭面板。
    @discardableResult
    public func triggerActionPanelItem(at index: Int) -> InteractiveAction? {
        let actions = selectedEntryActions
        guard actions.indices.contains(index) else { return nil }
        let action = actions[index]
        isActionPanelPresented = false
        onEvent?(.actionTriggered(actionID: action.id, itemID: selectedEntry?.id, values: nil))
        return action
    }

    // MARK: Esc 裁决

    /// `Esc` 处理：动作面板展开时先关面板，否则退栈，都无则交调用方收窗。
    @discardableResult
    public func handleEscape() -> CommandPaletteEscapeOutcome {
        if isActionPanelPresented {
            isActionPanelPresented = false
            return .dismissedActionPanel
        }
        if popView() != nil {
            return .poppedView
        }
        return .shouldClose
    }

    /// 交互视图事件入口：转发宿主回调（推入视图的事件经此发出）。
    public func dispatch(event: InteractiveUIEvent) {
        onEvent?(event)
    }

    // MARK: 结果刷新

    /// 按当前查询与 MRU 重算结果；选中重置到首项，
    /// 或（keepingSelectionID 非 nil 时）尽量保持该条目选中。
    private func refreshResults(keepingSelectionID: String? = nil) {
        results = CommandPaletteFuzzyMatcher.sortedEntries(
            allEntries, query: query, recentEntryIDs: recentEntryIDs
        )
        if let keepingSelectionID,
            let index = results.firstIndex(where: { $0.id == keepingSelectionID }) {
            selectedIndex = index
        } else {
            selectedIndex = 0
        }
        if isActionPanelPresented, selectedEntryActions.isEmpty {
            isActionPanelPresented = false
        }
    }
}
