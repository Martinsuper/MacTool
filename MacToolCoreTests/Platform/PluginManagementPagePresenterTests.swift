//
// PluginManagementPagePresenterTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// 插件管理页面 Presenter 单元测试（T42）：
// - 状态机：加载中/已加载/空/失败（仅类别令牌），刷新成功替换列表，
//   刷新失败保留上次列表并记录类别；
// - 动作门禁：单飞拒绝并发（任务屏障，无真实等待）、卸载清除两步
//   确认（未确认不执行、取消零调用、确认后执行）、动作不可用矩阵；
// - 分组/检索/排序确定性；动作失败列表保持、成功后自动刷新；
// - 全部经假处理实现注入，严禁真实 Task.sleep；每个用例结尾资源
//   计数归零。
//

import Foundation
import PluginSDK
import PluginUI
import XCTest

// MARK: - 测试替身（T42 前缀，避免跨文件耦合）

/// 非结构化哨兵错误：验证类别映射兜底 unknown 且不回显原文。
private struct T42SentinelError: Error, Equatable {
    let marker: String
}

/// 记录型假处理实现：记录全部调用，可注入错误、屏障挂起与
/// 成功后条目变更（供自动刷新断言）。
private final class T42FakeHandler: PluginManagementPageHandling,
    @unchecked Sendable {
    private let lock = NSLock()
    private var entriesStorage: [PluginManagementEntry] = []
    private var loadErrorStorage: Error?
    private var actionErrorsStorage: [String: Error] = [:]
    private var callsStorage: [String] = []

    /// 指定方法进入时挂起的屏障（nil 不挂起）。
    var barrier: TaskBarrier?
    /// 需要挂起的方法名（enable/disable/...）。
    var barrierMethod: String?
    /// 动作成功后的副作用钩子（方法名回调，供测试变更条目）。
    var onActionSuccess: (@Sendable (String) -> Void)?

    /// 当前条目快照（线程安全读写）。
    var currentEntries: [PluginManagementEntry] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return entriesStorage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            entriesStorage = newValue
        }
    }

    /// 加载错误注入（nil 为不失败）。
    var loadError: Error? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return loadErrorStorage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            loadErrorStorage = newValue
        }
    }

    /// 全部调用记录（顺序敏感断言）。
    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return callsStorage
    }

    /// 注入指定动作方法的错误。
    func setActionError(_ error: Error?, forMethod method: String) {
        lock.lock()
        defer { lock.unlock() }
        if let error {
            actionErrorsStorage[method] = error
        } else {
            actionErrorsStorage.removeValue(forKey: method)
        }
    }

    /// 指定调用的次数。
    func callCount(_ prefix: String) -> Int {
        calls.filter { $0 == prefix || $0.hasPrefix(prefix + ":") }.count
    }

    private func record(_ call: String) {
        lock.lock()
        defer { lock.unlock() }
        callsStorage.append(call)
    }

    private func error(forMethod method: String) -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return actionErrorsStorage[method]
    }

    /// 动作前置：记录调用 → 屏障挂起（可选）→ 错误注入（可选）。
    private func performPreflight(
        method: String, pluginID: PluginID?
    ) async throws {
        let label = pluginID.map { "\(method):\($0.rawValue)" } ?? method
        record(label)
        if barrierMethod == method, let barrier {
            try await barrier.arriveAndWait(at: "t42-action")
        }
        if let error = error(forMethod: method) {
            throw error
        }
    }

    /// 动作成功后钩子。
    private func performSucceeded(method: String) {
        onActionSuccess?(method)
    }

    func loadEntries() async throws -> [PluginManagementEntry] {
        record("load")
        if let loadError {
            throw loadError
        }
        return currentEntries
    }

    func enable(pluginID: PluginID) async throws {
        try await performPreflight(method: "enable", pluginID: pluginID)
        performSucceeded(method: "enable")
    }

    func disable(pluginID: PluginID) async throws {
        try await performPreflight(method: "disable", pluginID: pluginID)
        performSucceeded(method: "disable")
    }

    func activate(pluginID: PluginID) async throws {
        try await performPreflight(method: "activate", pluginID: pluginID)
        performSucceeded(method: "activate")
    }

    func update(pluginID: PluginID) async throws {
        try await performPreflight(method: "update", pluginID: pluginID)
        performSucceeded(method: "update")
    }

    func uninstall(
        pluginID: PluginID,
        disposition: PluginManagementUninstallDisposition
    ) async throws {
        let method = disposition == .retainData
            ? "uninstall-retain"
            : "uninstall-purge"
        try await performPreflight(method: method, pluginID: pluginID)
        performSucceeded(method: method)
    }

    func restoreRetainedData(pluginID: PluginID) async throws {
        try await performPreflight(method: "restore", pluginID: pluginID)
        performSucceeded(method: "restore")
    }

    func installPlaceholder() async throws {
        try await performPreflight(method: "install-placeholder", pluginID: nil)
        performSucceeded(method: "install-placeholder")
    }
}

// MARK: - 条目工厂

/// 构造测试条目（默认值与真实映射口径一致）。
private func t42Entry(
    id rawID: String,
    name: String? = nil,
    hasRecord: Bool = true,
    version: String? = "1.0.0",
    enabled: Bool = false,
    activated: Bool = false,
    capabilities: [String] = [],
    health: PluginManagementHealthLabel = .healthy,
    trust: PluginManagementTrustLabel = .unknown,
    retained: Bool = false,
    updateAvailable: Bool = false
) throws -> PluginManagementEntry {
    PluginManagementEntry(
        pluginID: try PluginID(rawID),
        displayName: name ?? rawID,
        hasManagementRecord: hasRecord,
        activeVersion: try version.map { try SemanticVersion(parsing: $0) },
        enabledIntent: enabled,
        isActivated: activated,
        grantedCapabilities: try capabilities.map { try CapabilityID($0) },
        healthLabel: health,
        trustLabel: trust,
        hasRetainedData: retained,
        updateAvailable: updateAvailable,
        availableUpdateVersion: updateAvailable
            ? try SemanticVersion(parsing: "2.0.0")
            : nil
    )
}

// MARK: - 测试用例

@MainActor
final class PluginManagementPagePresenterTests: XCTestCase {
    // MARK: 状态机

    /// 初始加载中 → 加载成功进入已加载态并持有列表。
    func testLoadSuccessEntersLoadedState() async throws {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        let entry = try t42Entry(id: "com.example.alpha", enabled: true)
        handler.currentEntries = [entry]
        let presenter = PluginManagementPagePresenter(handler: handler)

        let initial = await presenter.state
        XCTAssertEqual(initial, .loading)

        await presenter.load()
        let state = await presenter.state
        XCTAssertEqual(state, .loaded(entries: [entry]))
        let errorCategory = await presenter.actionErrorCategory
        XCTAssertNil(errorCategory)
        assertNoLeaks(counter)
    }

    /// 空列表进入空态（与失败严格区分）。
    func testLoadEmptyEntersEmptyState() async {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        let presenter = PluginManagementPagePresenter(handler: handler)

        await presenter.load()
        let state = await presenter.state
        XCTAssertEqual(state, .empty)
        assertNoLeaks(counter)
    }

    /// 加载失败进入失败态：仅类别令牌，不回显底层错误正文。
    func testLoadFailureShowsCategoryOnly() async {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        handler.loadError = PluginError(
            kind: .dependencyUnavailable,
            message: "底层秘密正文不应回显 token=secret-value"
        )
        let presenter = PluginManagementPagePresenter(handler: handler)

        await presenter.load()
        let state = await presenter.state
        XCTAssertEqual(state, .failed(category: .dependencyUnavailable))
        let described = String(describing: state)
        XCTAssertFalse(described.contains("secret-value"))
        XCTAssertFalse(described.contains("底层秘密正文"))
        assertNoLeaks(counter)
    }

    /// 刷新成功替换列表；刷新失败保留上次列表并记录类别。
    func testRefreshReplacesAndFailureKeepsList() async throws {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        let first = try t42Entry(id: "com.example.first")
        let second = try t42Entry(id: "com.example.second", enabled: true)
        handler.currentEntries = [first]
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()

        handler.currentEntries = [first, second]
        await presenter.refresh()
        var state = await presenter.state
        XCTAssertEqual(state, .loaded(entries: [first, second]))

        handler.loadError = PluginError.invalidState("刷新哨兵正文")
        await presenter.refresh()
        state = await presenter.state
        XCTAssertEqual(state, .loaded(entries: [first, second]))
        let category = await presenter.actionErrorCategory
        XCTAssertEqual(category, .invalidState)
        assertNoLeaks(counter)
    }

    // MARK: 动作门禁

    /// 单飞守卫：进行中动作拒绝并发新动作（屏障挂起，无真实等待）。
    func testSingleFlightRejectsConcurrentAction() async throws {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        let entry = try t42Entry(id: "com.example.alpha")
        handler.currentEntries = [entry]
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()

        let barrier = TaskBarrier(name: "t42-single-flight")
        handler.barrier = barrier
        handler.barrierMethod = "enable"
        counter.acquire(.task, identifier: "enable-in-flight")

        let enableTask = Task { await presenter.enable(pluginID: entry.pluginID) }
        try await barrier.waitForArrivals(1, at: "t42-action")
        let inFlight = await presenter.isActionInFlight
        XCTAssertTrue(inFlight)
        XCTAssertEqual(presenter.currentAction, .enable(entry.pluginID))

        // 并发新动作被拒绝：返回 false 且处理协议零调用。
        let rejected = await presenter.disable(pluginID: entry.pluginID)
        XCTAssertFalse(rejected)
        XCTAssertEqual(handler.callCount("disable"), 0)
        XCTAssertEqual(handler.callCount("enable"), 1)

        barrier.release(phase: "t42-action")
        let enableResult = await enableTask.value
        XCTAssertTrue(enableResult)
        counter.release(.task, identifier: "enable-in-flight")
        assertNoLeaks(counter)
    }

    /// 卸载清除两步确认：请求仅登记，取消零调用且回状态，
    /// 确认后才执行清除卸载。
    func testPurgeTwoStepConfirmationFlow() async throws {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        let entry = try t42Entry(id: "com.example.alpha", enabled: true)
        handler.currentEntries = [entry]
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()

        // 第一步：仅登记待确认，不执行。
        let requested = await presenter.requestPurgeConfirmation(
            pluginID: entry.pluginID
        )
        XCTAssertTrue(requested)
        let pendingAfterRequest = await presenter.pendingPurgeConfirmation
        XCTAssertEqual(pendingAfterRequest, entry.pluginID)
        XCTAssertEqual(handler.callCount("uninstall-purge"), 0)

        // 取消：零副作用回状态。
        await presenter.cancelPurgeConfirmation()
        let pendingAfterCancel = await presenter.pendingPurgeConfirmation
        XCTAssertNil(pendingAfterCancel)
        XCTAssertEqual(handler.callCount("uninstall-purge"), 0)
        let stateAfterCancel = await presenter.state
        XCTAssertEqual(stateAfterCancel, .loaded(entries: [entry]))

        // 再请求并确认：执行清除卸载。
        let requestedAgain = await presenter.requestPurgeConfirmation(
            pluginID: entry.pluginID
        )
        XCTAssertTrue(requestedAgain)
        let confirmed = await presenter.confirmPurgeUninstall()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(handler.callCount("uninstall-purge"), 1)
        let pendingAfterConfirm = await presenter.pendingPurgeConfirmation
        XCTAssertNil(pendingAfterConfirm)
        assertNoLeaks(counter)
    }

    /// 未经请求直接确认被拒绝，处理协议零调用。
    func testConfirmWithoutRequestRejected() async throws {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        let entry = try t42Entry(id: "com.example.alpha", enabled: true)
        handler.currentEntries = [entry]
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()

        let confirmed = await presenter.confirmPurgeUninstall()
        XCTAssertFalse(confirmed)
        XCTAssertEqual(handler.callCount("uninstall-purge"), 0)
        assertNoLeaks(counter)
    }

    /// 不可用动作矩阵（纯判定）：无记录不可启停/更新/卸载；
    /// 已激活不可重复启用/激活；无保留数据不可恢复；无更新标记
    /// 不可更新；暂停健康不可激活；动作目标不符不可用。
    func testActionAvailabilityMatrix() throws {
        let retainedOnly = try t42Entry(
            id: "com.example.retained", hasRecord: false, retained: true
        )
        XCTAssertFalse(retainedOnly.isActionAvailable(.enable(retainedOnly.pluginID)))
        XCTAssertFalse(retainedOnly.isActionAvailable(.disable(retainedOnly.pluginID)))
        XCTAssertFalse(retainedOnly.isActionAvailable(.activate(retainedOnly.pluginID)))
        XCTAssertFalse(retainedOnly.isActionAvailable(.update(retainedOnly.pluginID)))
        XCTAssertFalse(retainedOnly.isActionAvailable(.uninstallRetainData(retainedOnly.pluginID)))
        XCTAssertFalse(retainedOnly.isActionAvailable(.uninstallPurgeData(retainedOnly.pluginID)))
        XCTAssertTrue(retainedOnly.isActionAvailable(.restoreRetainedData(retainedOnly.pluginID)))

        let noRetained = try t42Entry(
            id: "com.example.gone", hasRecord: false, retained: false
        )
        XCTAssertFalse(noRetained.isActionAvailable(.restoreRetainedData(noRetained.pluginID)))

        let activated = try t42Entry(
            id: "com.example.live", enabled: true, activated: true
        )
        XCTAssertFalse(activated.isActionAvailable(.enable(activated.pluginID)))
        XCTAssertFalse(activated.isActionAvailable(.activate(activated.pluginID)))
        XCTAssertTrue(activated.isActionAvailable(.disable(activated.pluginID)))
        XCTAssertTrue(activated.isActionAvailable(.uninstallRetainData(activated.pluginID)))

        let dormant = try t42Entry(id: "com.example.dormant", enabled: true)
        XCTAssertFalse(dormant.isActionAvailable(.enable(dormant.pluginID)))
        XCTAssertTrue(dormant.isActionAvailable(.activate(dormant.pluginID)))

        let disabled = try t42Entry(id: "com.example.off")
        XCTAssertTrue(disabled.isActionAvailable(.enable(disabled.pluginID)))
        XCTAssertFalse(disabled.isActionAvailable(.activate(disabled.pluginID)))
        XCTAssertFalse(disabled.isActionAvailable(.disable(disabled.pluginID)))
        XCTAssertFalse(disabled.isActionAvailable(.update(disabled.pluginID)))

        let updatable = try t42Entry(
            id: "com.example.upd", updateAvailable: true
        )
        XCTAssertTrue(updatable.isActionAvailable(.update(updatable.pluginID)))

        let paused = try t42Entry(
            id: "com.example.paused", enabled: true,
            health: .pausedCrashLoop
        )
        XCTAssertFalse(paused.isActionAvailable(.activate(paused.pluginID)))

        // 动作目标与条目不符不可用；安装占位恒可用。
        let otherID = try PluginID("com.example.other")
        XCTAssertFalse(disabled.isActionAvailable(.enable(otherID)))
        XCTAssertTrue(disabled.isActionAvailable(.installPlaceholder))
    }

    /// Presenter 层不可用动作：不调用处理协议并记录 invalidState。
    func testPresenterRejectsUnavailableActionWithoutCallingHandler() async throws {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        let entry = try t42Entry(
            id: "com.example.live", enabled: true, activated: true
        )
        handler.currentEntries = [entry]
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()

        let result = await presenter.enable(pluginID: entry.pluginID)
        XCTAssertFalse(result)
        XCTAssertEqual(handler.callCount("enable"), 0)
        let category = await presenter.actionErrorCategory
        XCTAssertEqual(category, .invalidState)
        assertNoLeaks(counter)
    }

    // MARK: 分组/检索/排序

    /// 分组（已安装/仅保留数据）+ 检索（ID/显示名）+ 确定性排序。
    func testGroupingSearchAndSortingDeterministic() async throws {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        let beta = try t42Entry(
            id: "com.example.beta", name: "Beta", enabled: true
        )
        let alpha = try t42Entry(
            id: "com.example.alpha", name: "alpha", enabled: true
        )
        let gamma = try t42Entry(id: "com.example.gamma", name: "Gamma")
        let sameZeta = try t42Entry(
            id: "com.example.zeta", name: "Same"
        )
        let sameOmega = try t42Entry(
            id: "com.example.omega", name: "Same"
        )
        let retained = try t42Entry(
            id: "com.example.delta", name: "Delta", hasRecord: false,
            retained: true
        )
        // 故意乱序喂入，排序须确定性收敛（同名以插件 ID 兜底）。
        handler.currentEntries = [beta, sameZeta, retained, alpha, sameOmega, gamma]
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()

        let sections = await presenter.sections
        XCTAssertEqual(sections.map(\.group), [.installed, .retainedOnly])
        // 已安装组不再按启用意图拆组：全部按显示名固定排序，启停不换位。
        XCTAssertEqual(
            sections[0].entries.map(\.pluginID.rawValue),
            ["com.example.alpha", "com.example.beta", "com.example.gamma",
             "com.example.omega", "com.example.zeta"]
        )
        XCTAssertEqual(sections[1].entries, [retained])

        // 按显示名检索（大小写不敏感）。
        await MainActor.run { presenter.searchText = "ALPHA" }
        var filtered = await presenter.sections
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered[0].entries, [alpha])

        // 按插件 ID 子串检索（同名双条目仅命中目标 ID）。
        await MainActor.run { presenter.searchText = "zeta" }
        filtered = await presenter.sections
        XCTAssertEqual(filtered.flatMap(\.entries), [sameZeta])

        // 纯空白检索视为未过滤。
        await MainActor.run { presenter.searchText = "   " }
        filtered = await presenter.sections
        XCTAssertEqual(filtered.flatMap(\.entries).count, 6)
        assertNoLeaks(counter)
    }

    // MARK: 动作失败与成功刷新

    /// 动作失败：回已加载态、列表保持、类别呈现，且不回显正文。
    func testActionFailureKeepsListAndCategory() async throws {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        let entry = try t42Entry(id: "com.example.alpha", enabled: true)
        handler.currentEntries = [entry]
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()

        handler.setActionError(
            PluginError.permissionDenied("底层秘密正文不应回显"),
            forMethod: "disable"
        )
        let result = await presenter.disable(pluginID: entry.pluginID)
        XCTAssertFalse(result)
        let state = await presenter.state
        XCTAssertEqual(state, .loaded(entries: [entry]))
        let category = await presenter.actionErrorCategory
        XCTAssertEqual(category, .permissionDenied)
        XCTAssertFalse(String(describing: state).contains("不应回显"))
        assertNoLeaks(counter)
    }

    func testRetryAfterCommittedEnableUsesActivationAndClearsError() async throws {
        let handler = T42FakeHandler()
        let entry = try t42Entry(id: "com.example.retry")
        handler.currentEntries = [entry]
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()
        // The host committed intent, but the process did not start.
        handler.currentEntries = [try t42Entry(id: "com.example.retry", enabled: true)]
        handler.setActionError(PluginError.deadlineExceeded("private diagnostic"), forMethod: "enable")
        let enabled = await presenter.enable(pluginID: entry.id)
        XCTAssertFalse(enabled)
        XCTAssertTrue(presenter.entries[0].enabledIntent)
        XCTAssertEqual(presenter.failedPluginID, entry.id)
        await presenter.retry()
        XCTAssertEqual(handler.callCount("activate"), 1)
        XCTAssertNil(presenter.actionErrorCategory)
        XCTAssertNil(presenter.currentAction)
    }

    func testCancelledInstallHasNoSuccessOrErrorBanner() async {
        let handler = T42FakeHandler()
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()
        handler.setActionError(CancellationError(), forMethod: "install-placeholder")
        let installed = await presenter.installPlaceholder()
        XCTAssertFalse(installed)
        XCTAssertNil(presenter.notice)
        XCTAssertNil(presenter.actionErrorCategory)
        XCTAssertFalse(presenter.isActionInFlight)
    }

    /// 动作成功自动刷新列表：条目变更经刷新反映，错误清除。
    func testActionSuccessAutoRefreshesList() async throws {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        let before = try t42Entry(id: "com.example.alpha")
        let after = try t42Entry(id: "com.example.alpha", enabled: true)
        handler.currentEntries = [before]
        handler.onActionSuccess = { [weak handler] method in
            if method == "enable" {
                handler?.currentEntries = [after]
            }
        }
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()
        let loadCallsBefore = handler.callCount("load")

        let result = await presenter.enable(pluginID: before.pluginID)
        XCTAssertTrue(result)
        let state = await presenter.state
        XCTAssertEqual(state, .loaded(entries: [after]))
        XCTAssertEqual(handler.callCount("load"), loadCallsBefore + 1)
        let category = await presenter.actionErrorCategory
        XCTAssertNil(category)
        assertNoLeaks(counter)
    }

    /// 安装占位动作：转发处理协议（本波次无选择即无操作）。
    func testInstallPlaceholderDelegates() async throws {
        let counter = ResourceCounter()
        let handler = T42FakeHandler()
        handler.currentEntries = [try t42Entry(id: "com.example.alpha")]
        let presenter = PluginManagementPagePresenter(handler: handler)
        await presenter.load()

        let result = await presenter.installPlaceholder()
        XCTAssertTrue(result)
        XCTAssertEqual(handler.callCount("install-placeholder"), 1)
        assertNoLeaks(counter)
    }

    // MARK: 错误类别映射

    /// 类别令牌映射：结构化类别直取、应用错误归 businessFailure、
    /// 取消归 cancelled、非结构化错误兜底 unknown；全部不回显原文。
    func testErrorCategoryTokenMapping() throws {
        XCTAssertEqual(
            PluginManagementErrorCategory.token(
                for: PluginError.cancelled("取消正文")
            ),
            .cancelled
        )
        XCTAssertEqual(
            PluginManagementErrorCategory.token(for: CancellationError()),
            .cancelled
        )
        XCTAssertEqual(
            PluginManagementErrorCategory.token(for: T42SentinelError(marker: "x")),
            .unknown
        )
        let applicationCode = try ApplicationErrorCode(4242)
        XCTAssertEqual(
            PluginManagementErrorCategory.token(
                for: PluginError(applicationCode: applicationCode, message: "业务正文")
            ),
            .businessFailure
        )
    }
}
