//
// PluginManagementPagePresenter.swift
// MacTool 插件平台 · PluginUI 模块 · ManagementPage
//
// 管理页 Presenter 状态机（T42）：
// - 状态：加载中 / 已加载 / 空 / 失败（失败仅携带类别令牌）；
// - 动作经注入处理协议异步执行：单飞守卫拒绝并发新动作；动作
//   失败回到已加载态并保留上次列表与类别化错误；动作成功后
//   自动刷新列表；
// - 卸载清除走两步确认（请求 → 确认）：取消即清除待确认标记并
//   回到原状态，零副作用（未确认不调用处理协议）；
// - 纯逻辑：只导入 PluginSDK 与 Foundation，不导入 AppKit/
//   SwiftUI；不读写任何存储或目录。
//

import Foundation
import Observation
import PluginSDK

/// 管理页状态机。
public enum PluginManagementPageState: Sendable, Equatable {
    /// 加载中（首次加载或刷新在途且无列表可展示）。
    case loading
    /// 已加载：持有全量条目（分组/检索由计算属性派生）。
    case loaded(entries: [PluginManagementEntry])
    /// 已加载但无任何条目（空态，与失败严格区分）。
    case empty
    /// 加载失败：仅错误类别令牌，不回显底层错误正文。
    case failed(category: PluginManagementErrorCategory)
}

/// 管理页 Presenter：持有页面状态、检索文本与待确认标记，
/// 全部副作用经注入处理协议执行。
@MainActor
@Observable
public final class PluginManagementPagePresenter {
    /// 注入处理协议（生产由 App 接线层装配，测试注入假实现）。
    public let handler: any PluginManagementPageHandling

    /// 当前状态。
    public private(set) var state: PluginManagementPageState = .loading
    /// 进行中动作标记（单飞守卫；为 true 时拒绝一切并发新动作）。
    public private(set) var isActionInFlight = false
    public private(set) var currentAction: PluginManagementAction?
    public private(set) var failedPluginID: PluginID?
    public private(set) var retryAction: PluginManagementAction?
    public private(set) var notice: String?
    /// 最近一次动作/刷新失败的类别令牌；成功路径清除。
    public private(set) var actionErrorCategory: PluginManagementErrorCategory?
    /// 两步确认中待清除卸载的插件；nil 表示无待确认请求。
    public private(set) var pendingPurgeConfirmation: PluginID?

    /// 检索文本（按 ID/显示名过滤，见 PluginManagementSection.grouped）。
    public var searchText = ""

    /// 上次成功加载的条目（失败回退与可用性判定来源）。
    private var lastLoadedEntries: [PluginManagementEntry] = []

    /// 公开构造（注入处理协议）。
    public init(handler: any PluginManagementPageHandling) {
        self.handler = handler
    }

    // MARK: - 派生展示

    /// 当前条目全量（加载中/失败无列表时为空）。
    public var entries: [PluginManagementEntry] {
        switch state {
        case .loaded(let entries):
            return entries
        case .loading, .empty, .failed:
            return lastLoadedEntries.isEmpty ? [] : lastLoadedEntries
        }
    }

    /// 分组 + 检索后的节（空组省略、组序与组内排序确定）。
    public var sections: [PluginManagementSection] {
        PluginManagementSection.grouped(entries: entries, searchText: searchText)
    }

    /// 指定动作对指定插件是否可用（先查条目，再跑纯可用性判定）。
    public func isAvailable(_ action: PluginManagementAction) -> Bool {
        guard let pluginID = action.pluginID else { return true }
        guard let entry = entries.first(where: { $0.pluginID == pluginID }) else {
            return false
        }
        return entry.isActionAvailable(action)
    }

    // MARK: - 加载与刷新

    /// 加载/刷新列表。单飞约束与动作共享：进行中动作拒绝加载。
    /// 成功：空 → .empty，非空 → .loaded，并清除动作错误；
    /// 失败：已有列表保留并记录类别；无列表 → .failed(类别)。
    public func load() async {
        guard !isActionInFlight else { return }
        await performLoad()
    }

    /// 刷新别名（语义同 load）。
    public func refresh() async {
        await load()
    }

    /// 实际加载（成功路径自动刷新在单飞标记内调用，不绕守卫语义）。
    private func performLoad() async {
        isActionInFlight = true
        if lastLoadedEntries.isEmpty {
            state = .loading
        }
        defer { isActionInFlight = false }
        do {
            let fetched = try await handler.loadEntries()
            lastLoadedEntries = fetched
            actionErrorCategory = nil
            failedPluginID = nil
            retryAction = nil
            state = fetched.isEmpty ? .empty : .loaded(entries: fetched)
        } catch {
            let category = PluginManagementErrorCategory.token(for: error)
            actionErrorCategory = category
            if lastLoadedEntries.isEmpty {
                state = .failed(category: category)
            } else {
                state = .loaded(entries: lastLoadedEntries)
            }
        }
    }

    // MARK: - 单步动作

    /// 启用指定插件。
    @discardableResult
    public func enable(pluginID: PluginID) async -> Bool {
        if entries.first(where: { $0.id == pluginID })?.enabledIntent == true {
            return await activate(pluginID: pluginID)
        }
        return await perform(action: .enable(pluginID)) {
            try await handler.enable(pluginID: pluginID)
        }
    }

    /// 停用指定插件。
    @discardableResult
    public func disable(pluginID: PluginID) async -> Bool {
        await perform(action: .disable(pluginID)) {
            try await handler.disable(pluginID: pluginID)
        }
    }

    /// 激活指定插件。
    @discardableResult
    public func activate(pluginID: PluginID) async -> Bool {
        await perform(action: .activate(pluginID)) {
            try await handler.activate(pluginID: pluginID)
        }
    }

    /// 更新指定插件。
    @discardableResult
    public func update(pluginID: PluginID) async -> Bool {
        await perform(action: .update(pluginID)) {
            try await handler.update(pluginID: pluginID)
        }
    }

    /// 卸载并保留数据（一步动作）。
    @discardableResult
    public func uninstallRetainingData(pluginID: PluginID) async -> Bool {
        await perform(action: .uninstallRetainData(pluginID)) {
            try await handler.uninstall(
                pluginID: pluginID, disposition: .retainData
            )
        }
    }

    /// 恢复保留数据。
    @discardableResult
    public func restoreRetainedData(pluginID: PluginID) async -> Bool {
        await perform(action: .restoreRetainedData(pluginID)) {
            try await handler.restoreRetainedData(pluginID: pluginID)
        }
    }

    /// 安装入口占位动作（选择包目录；未选择时无操作）。
    @discardableResult
    public func installPlaceholder() async -> Bool {
        await perform(action: .installPlaceholder) {
            try await handler.installPlaceholder()
        }
    }

    public func install(from source: URL) async -> Bool {
        await perform(action: .installPlaceholder) { try await handler.install(from: source) }
    }

    public func openSettings(pluginID: PluginID) async -> Bool {
        await perform(action: .openSettings(pluginID)) { try await handler.openSettings(pluginID: pluginID) }
    }

    public func retry() async {
        guard let action = retryAction else { await load(); return }
        switch action {
        case .enable(let id): _ = await enable(pluginID: id)
        case .activate(let id): _ = await activate(pluginID: id)
        case .disable(let id): _ = await disable(pluginID: id)
        case .update(let id): _ = await update(pluginID: id)
        case .openSettings(let id): _ = await openSettings(pluginID: id)
        case .installPlaceholder: _ = await installPlaceholder()
        default: await load()
        }
    }

    // MARK: - 卸载清除两步确认

    /// 第一步：请求清除卸载确认。仅登记待确认标记，不调用处理
    /// 协议、不改状态；不可用或动作在途时拒绝并记录类别。
    @discardableResult
    public func requestPurgeConfirmation(pluginID: PluginID) -> Bool {
        guard !isActionInFlight else {
            actionErrorCategory = .invalidState
            return false
        }
        guard isAvailable(.uninstallPurgeData(pluginID)) else {
            actionErrorCategory = .invalidState
            return false
        }
        pendingPurgeConfirmation = pluginID
        return true
    }

    /// 取消清除确认：清除待确认标记即回状态，零副作用
    /// （处理协议零调用、列表与错误态不变）。
    public func cancelPurgeConfirmation() {
        pendingPurgeConfirmation = nil
    }

    /// 第二步：确认清除卸载。无待确认请求时拒绝（不调用处理协议）；
    /// 有则清除标记并单步执行卸载清除，成功后自动刷新。
    @discardableResult
    public func confirmPurgeUninstall() async -> Bool {
        guard let pluginID = pendingPurgeConfirmation else {
            actionErrorCategory = .invalidState
            return false
        }
        pendingPurgeConfirmation = nil
        return await perform(action: .uninstallPurgeData(pluginID)) {
            try await handler.uninstall(
                pluginID: pluginID, disposition: .purgeData
            )
        }
    }

    // MARK: - 动作管线

    /// 动作单飞管线：守卫 → 可用性 → 执行 → 成功自动刷新 /
    /// 失败回列表态并保留上次列表与类别。返回是否成功执行。
    private func perform(
        action: PluginManagementAction,
        operation: () async throws -> Void
    ) async -> Bool {
        guard !isActionInFlight else {
            actionErrorCategory = .invalidState
            return false
        }
        if action.pluginID != nil && !isAvailable(action) {
            actionErrorCategory = .invalidState
            return false
        }
        isActionInFlight = true
        currentAction = action
        actionErrorCategory = nil
        notice = nil
        defer { isActionInFlight = false; currentAction = nil }
        do {
            try await operation()
            failedPluginID = nil
            retryAction = nil
            notice = action == .installPlaceholder ? "安装操作已完成。新插件默认停用，可在列表中启用。" : "操作已完成。"
        } catch {
            if error is CancellationError { actionErrorCategory = nil; return false }
            actionErrorCategory = PluginManagementErrorCategory.token(for: error)
            failedPluginID = action.pluginID
            retryAction = action
            // Enabling may have committed intent before the process failed to start.
            // Refresh to expose the true state so retry uses the activation path.
            if let fetched = try? await handler.loadEntries() { lastLoadedEntries = fetched }
            if !lastLoadedEntries.isEmpty {
                state = .loaded(entries: lastLoadedEntries)
            }
            return false
        }
        // 成功后自动刷新；刷新失败保留上次列表并记录类别，
        // 动作本身仍记成功（副作用已提交，不伪装失败）。
        do {
            let fetched = try await handler.loadEntries()
            lastLoadedEntries = fetched
            actionErrorCategory = nil
            state = fetched.isEmpty ? .empty : .loaded(entries: fetched)
        } catch {
            actionErrorCategory = PluginManagementErrorCategory.token(for: error)
            if !lastLoadedEntries.isEmpty {
                state = .loaded(entries: lastLoadedEntries)
            } else {
                state = .failed(category: actionErrorCategory ?? .unknown)
            }
        }
        return true
    }
}
