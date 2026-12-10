//
// ClipboardPanelPluginTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T47 剪贴板面板插件单元测试（docs/plugin-implementation-tasks.md T47）：
// - 采集：开启时新快照入存储且变更计数不变不重复记录、关闭采集
//   设置时不订阅、停用后推送零记录且存储数据保留、内容去重时
//   收藏标记保留；
// - 粘贴：条目存在时写入缝隙收到整表格式集、不存在 / 畸形结构化
//   拒绝且写入零调用、收藏标记不影响粘贴内容；
// - 归档进出口与 T46 往返一致、导入模式语义（整替 / 合并）、模式
//   参数显式必填、非法 Base64 拒绝且现状不变；
// - 迟到隔离：面板关闭后在途搜索结果丢弃计数、代次切换后旧粘贴
//   不写入剪贴板；
// - 清单 ManifestValidator 通过、菜单贡献引用一致、设置 schema
//   缺省与非法值拒绝；结尾资源计数归零。
// 全部经假观察 / 假写入 / 假呈现缝隙与 VirtualClock 驱动：手动推送
// 快照、不使用真实剪贴板读写与真实等待。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import PluginUI
import XCTest

// MARK: - 测试替身（T47 前缀，避免跨文件耦合）

/// T07 VirtualClock 到 OperationClock 的适配器（advance 驱动）。
private struct T47VirtualClockAdapter: OperationClock {
    let virtualClock: VirtualClock

    var nowMilliseconds: Int64 { virtualClock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T47VirtualDeadlineHandle(timer: virtualClock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

private struct T47VirtualDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// 假变化观察缝隙：手动推送快照；退订后保留回调以模拟在途迟到投递
/// （控制器必须自行丢弃，不得记录）。可选与 ResourceCounter 联动。
private final class T47FakeObserver: ClipboardPanelObserving, @unchecked Sendable {
    private let lock = NSLock()
    private let counter: ResourceCounter?
    private var handler: (@Sendable (ClipboardPanelSnapshot) -> Void)?
    private var subscribes = 0
    private var cancels = 0

    init(counter: ResourceCounter? = nil) {
        self.counter = counter
    }

    var subscribeCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return subscribes
    }

    var cancelCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cancels
    }

    func subscribeToChanges(
        handler: @escaping @Sendable (ClipboardPanelSnapshot) -> Void
    ) throws -> ClipboardPanelSubscription {
        lock.lock()
        self.handler = handler
        subscribes += 1
        lock.unlock()
        counter?.acquire(.subscription, identifier: "clipboard-panel-subscription")
        return ClipboardPanelSubscription(cancellation: { [weak self] in
            self?.noteCancelled()
        })
    }

    private func noteCancelled() {
        lock.lock()
        cancels += 1
        lock.unlock()
        counter?.release(.subscription, identifier: "clipboard-panel-subscription")
    }

    /// 手动推送快照（订阅中或退订后均可，用于迟到场景）。
    func push(_ snapshot: ClipboardPanelSnapshot) {
        lock.lock()
        let currentHandler = handler
        lock.unlock()
        currentHandler?(snapshot)
    }
}

/// 假写入缝隙：记录每次整表写入的格式集，可注入失败。
private final class T47FakeWriter: ClipboardPanelWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var writes: [[ClipboardFormatData]] = []
    private var attempts = 0
    private var injectedError: PluginError?

    var writeCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return writes.count
    }

    var attemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return attempts
    }

    var lastWrittenFormats: [ClipboardFormatData]? {
        lock.lock()
        defer { lock.unlock() }
        return writes.last
    }

    func setInjectedError(_ error: PluginError?) {
        lock.lock()
        injectedError = error
        lock.unlock()
    }

    func writeFormats(_ formats: [ClipboardFormatData]) throws {
        lock.lock()
        attempts += 1
        let error = injectedError
        if error == nil {
            writes.append(formats)
        }
        lock.unlock()
        if let error { throw error }
    }
}

/// 假呈现缝隙：计数呈现 / 隐藏调用，可注入失败，可模拟用户关闭。
private final class T47FakePresenter: ClipboardPanelPresenting, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var presentCount = 0
    private var dismissCount = 0
    private var presentInjectedError: PluginError?
    private var dismissInjectedError: PluginError?

    var presentCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return presentCount
    }

    var dismissCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return dismissCount
    }

    func setPresentError(_ error: PluginError?) {
        lock.lock()
        presentInjectedError = error
        lock.unlock()
    }

    func setDismissError(_ error: PluginError?) {
        lock.lock()
        dismissInjectedError = error
        lock.unlock()
    }

    func presentPanel() throws {
        lock.lock()
        presentCount += 1
        let error = presentInjectedError
        lock.unlock()
        if let error { throw error }
    }

    func dismissPanel() throws {
        lock.lock()
        dismissCount += 1
        let error = dismissInjectedError
        lock.unlock()
        if let error { throw error }
    }

    func setCloseHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    /// 模拟用户关闭面板（触发已登记的关闭回调）。
    func simulateUserClose() {
        lock.lock()
        let currentHandler = handler
        lock.unlock()
        currentHandler?()
    }
}

// MARK: - 测试主体

@MainActor
final class ClipboardPanelPluginTests: XCTestCase {
    // MARK: 夹具辅助

    private struct PanelFixture {
        let controller: ClipboardPanelController
        let store: ClipboardDomainStore
        let observer: T47FakeObserver
        let writer: T47FakeWriter
        let presenter: T47FakePresenter
        let clock: VirtualClock
    }

    private func makeFixture(counter: ResourceCounter? = nil) -> PanelFixture {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let store = ClipboardDomainStore(
            backend: InMemoryClipboardDomainBackend(),
            clock: T47VirtualClockAdapter(virtualClock: clock)
        )
        let observer = T47FakeObserver(counter: counter)
        let writer = T47FakeWriter()
        let presenter = T47FakePresenter()
        let controller = ClipboardPanelController(
            store: store, observer: observer, writer: writer, presenter: presenter
        )
        return PanelFixture(
            controller: controller, store: store, observer: observer,
            writer: writer, presenter: presenter, clock: clock
        )
    }

    private func entryID(_ rawValue: String) throws -> ClipboardEntryID {
        try ClipboardEntryID(rawValue)
    }

    private func htmlFormat(_ html: String) throws -> ClipboardFormatData {
        try ClipboardFormatData(uniformTypeIdentifier: "public.html", data: Data(html.utf8))
    }

    private func pngFormat(_ bytes: [UInt8]) throws -> ClipboardFormatData {
        try ClipboardFormatData(uniformTypeIdentifier: "public.png", data: Data(bytes))
    }

    private func snapshot(
        _ changeCount: Int64, texts: [String]
    ) throws -> ClipboardPanelSnapshot {
        ClipboardPanelSnapshot(
            changeCount: changeCount,
            formats: try texts.map { try ClipboardFormatData.plainText($0) }
        )
    }

    private func panelContext(
        settingsValues: JSONValue, isCancelled: Bool = false
    ) throws -> StaticOperationContext {
        let route = try SettingsRoute(ClipboardPanelManifestFactory.settingsRouteRaw)
        let settings = SettingsDouble(route: route, revision: 1, values: settingsValues)
        return try OperationContextFixture.makeContext(
            isCancelled: isCancelled, settings: settings
        )
    }

    private func settingsValues(
        collectionEnabled: Bool? = nil,
        maxDisplayCount: Int? = nil,
        panelHotkeyHint: String? = nil
    ) -> JSONValue {
        var object: [String: JSONValue] = [:]
        if let collectionEnabled {
            object["collectionEnabled"] = .bool(collectionEnabled)
        }
        if let maxDisplayCount {
            object["maxDisplayCount"] = .number(.int(Int64(maxDisplayCount)))
        }
        if let panelHotkeyHint {
            object["panelHotkeyHint"] = .string(panelHotkeyHint)
        }
        return .object(object)
    }

    private func assertThrowsKind(
        _ kind: PlatformErrorKind,
        _ operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("必须抛出 \(kind.rawValue) 错误", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, kind, file: file, line: line)
        } catch {
            XCTFail("必须抛出 PluginError，实际为 \(error)", file: file, line: line)
        }
    }

    // MARK: - 采集

    func testCollectionRecordsNewSnapshotAndSameChangeCountFiltered() async throws {
        let fixture = makeFixture()
        try fixture.controller.activate(collectionEnabled: true)
        XCTAssertEqual(fixture.observer.subscribeCallCount, 1)
        XCTAssertTrue(fixture.controller.diagnostics().isCollecting)

        fixture.observer.push(try snapshot(1, texts: ["Alpha"]))
        await fixture.controller.flushPendingRecordings()
        var entries = try await fixture.store.allEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.textContents, ["Alpha"])
        XCTAssertEqual(entries.first?.useCount, 1)

        // 同一变更计数、不同内容：去重过滤，不重复记录。
        fixture.observer.push(try snapshot(1, texts: ["Beta"]))
        await fixture.controller.flushPendingRecordings()
        entries = try await fixture.store.allEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.textContents, ["Alpha"])
        var diagnostics = fixture.controller.diagnostics()
        XCTAssertEqual(diagnostics.filteredDuplicateSnapshotCount, 1)
        XCTAssertEqual(diagnostics.recordedSnapshotCount, 1)
        XCTAssertEqual(diagnostics.lastSeenChangeCount, 1)

        fixture.observer.push(try snapshot(2, texts: ["Beta"]))
        await fixture.controller.flushPendingRecordings()
        entries = try await fixture.store.allEntries()
        XCTAssertEqual(entries.count, 2)
        diagnostics = fixture.controller.diagnostics()
        XCTAssertEqual(diagnostics.recordedSnapshotCount, 2)
        XCTAssertEqual(diagnostics.lastSeenChangeCount, 2)

        await fixture.controller.deactivate()
        XCTAssertEqual(fixture.controller.diagnostics().activeSubscriptionCount, 0)
    }

    func testCollectionDisabledSettingsDoesNotSubscribe() async throws {
        let fixture = makeFixture()
        try fixture.controller.activate(collectionEnabled: false)
        XCTAssertEqual(fixture.observer.subscribeCallCount, 0, "采集关闭时不得订阅")
        XCTAssertFalse(fixture.controller.diagnostics().isCollecting)
        XCTAssertTrue(fixture.controller.diagnostics().isActive)

        fixture.observer.push(try snapshot(1, texts: ["Alpha"]))
        await fixture.controller.flushPendingRecordings()
        let entries = try await fixture.store.allEntries()
        XCTAssertEqual(entries, [])
        XCTAssertEqual(fixture.controller.diagnostics().recordedSnapshotCount, 0)

        await fixture.controller.deactivate()
    }

    func testDeactivateStopsSubscriptionPreservesStoreAndLatePushDropped() async throws {
        let fixture = makeFixture()
        try fixture.controller.activate(collectionEnabled: true)
        fixture.observer.push(try snapshot(1, texts: ["Alpha"]))
        await fixture.controller.flushPendingRecordings()
        let statsAfterPush = try await fixture.store.statistics()
        XCTAssertEqual(statsAfterPush.entryCount, 1)

        await fixture.controller.deactivate()
        var diagnostics = fixture.controller.diagnostics()
        XCTAssertFalse(diagnostics.isActive)
        XCTAssertFalse(diagnostics.isCollecting)
        XCTAssertEqual(diagnostics.activeSubscriptionCount, 0)
        XCTAssertEqual(fixture.observer.cancelCallCount, 1, "停用必须取消订阅一次")

        // 停用后推送（退订后保留回调模拟迟到投递）：零记录、计数丢弃。
        fixture.observer.push(try snapshot(2, texts: ["Beta"]))
        await fixture.controller.flushPendingRecordings()
        let entries = try await fixture.store.allEntries()
        XCTAssertEqual(entries.count, 1, "停用后推送不得新增记录")
        XCTAssertEqual(entries.first?.textContents, ["Alpha"], "存储数据保留不清空")
        diagnostics = fixture.controller.diagnostics()
        XCTAssertEqual(diagnostics.droppedLateResultCount, 1)

        // 停用幂等：重复停用不重复取消订阅。
        await fixture.controller.deactivate()
        XCTAssertEqual(fixture.observer.cancelCallCount, 1)
    }

    func testFavoriteRetainedAcrossDuplicateContentSnapshot() async throws {
        let fixture = makeFixture()
        try fixture.controller.activate(collectionEnabled: true)
        fixture.observer.push(try snapshot(1, texts: ["Alpha"]))
        await fixture.controller.flushPendingRecordings()
        let allEntriesNow = try await fixture.store.allEntries()
        let entryID = try XCTUnwrap(allEntriesNow.first?.id)

        try await fixture.controller.setFavorite(entryID: entryID, isFavorite: true)
        XCTAssertTrue(fixture.controller.isFavorite(entryID: entryID))

        // 新计数同内容：存储层内容去重命中同一条目，收藏标记保留。
        fixture.clock.advance(byMilliseconds: 100)
        fixture.observer.push(try snapshot(2, texts: ["Alpha"]))
        await fixture.controller.flushPendingRecordings()
        let entries = try await fixture.store.allEntries()
        XCTAssertEqual(entries.map(\.id), [entryID])
        XCTAssertEqual(entries.first?.useCount, 2)
        XCTAssertEqual(fixture.controller.diagnostics().favoriteEntryIDs, [entryID])
        XCTAssertEqual(fixture.controller.diagnostics().duplicateContentSnapshotCount, 1)

        // 收藏不存在条目结构化拒绝。
        await assertThrowsKind(.invalidState) {
            _ = try await fixture.controller.setFavorite(
                entryID: try self.entryID("ghost"), isFavorite: true
            )
        }

        await fixture.controller.deactivate()
    }

    // MARK: - 粘贴

    func testPasteWritesWholeFormatSetAndFavoriteDoesNotAlterContent() async throws {
        let fixture = makeFixture()
        let id = try entryID("entry-1")
        let recorded = try await fixture.store.record(
            formats: [
                try ClipboardFormatData.plainText("PasteMe"),
                try htmlFormat("<b>PasteMe</b>")
            ],
            entryID: id
        )
        try fixture.controller.activate(collectionEnabled: false)
        try await fixture.controller.setFavorite(entryID: id, isFavorite: true)

        let handler = ClipboardPanelPasteHandler(controller: fixture.controller)
        let context = try panelContext(settingsValues: .object([:]))
        let output = try await handler.execute(
            ClipboardPanelPasteInput(entryID: "entry-1"), context: context
        )

        XCTAssertEqual(fixture.writer.writeCallCount, 1)
        XCTAssertEqual(
            fixture.writer.lastWrittenFormats, recorded.entry.formats,
            "写入缝隙须收到条目完整格式集（整表替换）"
        )
        XCTAssertEqual(output.entryID, "entry-1")
        XCTAssertEqual(
            output.formatIdentifiers,
            recorded.entry.formats.map(\.uniformTypeIdentifier)
        )
        XCTAssertEqual(output.totalByteCount, recorded.entry.totalByteCount)
        XCTAssertEqual(output.useCount, 2, "粘贴后记一次使用")
        XCTAssertTrue(
            fixture.controller.isFavorite(entryID: id),
            "收藏标记不影响粘贴内容且粘贴后保留"
        )
        let entryAfterUse = try await fixture.store.entry(id: id)
        XCTAssertEqual(entryAfterUse?.useCount, 2)

        await fixture.controller.deactivate()
    }

    func testPasteMissingOrMalformedEntryRejectedWithoutWriterCalls() async throws {
        let fixture = makeFixture()
        try fixture.controller.activate(collectionEnabled: false)
        let handler = ClipboardPanelPasteHandler(controller: fixture.controller)
        let context = try panelContext(settingsValues: .object([:]))

        do {
            _ = try await handler.execute(
                ClipboardPanelPasteInput(entryID: "missing-id"), context: context
            )
            XCTFail("条目不存在必须结构化拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(error.details?["entryID"], JSONValue.string("missing-id"))
        }
        await assertThrowsKind(.invalidState) {
            _ = try await handler.execute(
                ClipboardPanelPasteInput(entryID: "bad id"), context: context
            )
        }
        await assertThrowsKind(.businessFailure) {
            _ = try await handler.execute(
                ClipboardPanelPasteInput(
                    entryID: String(repeating: "a", count: 257)
                ),
                context: context
            )
        }
        XCTAssertEqual(fixture.writer.attemptCount, 0, "拒绝时不得触达写入缝隙")

        // 已取消上下文在触达存储 / 写入前拒绝。
        _ = try await fixture.store.record(
            formats: [try ClipboardFormatData.plainText("x")],
            entryID: try entryID("entry-x")
        )
        let cancelledContext = try panelContext(
            settingsValues: .object([:]), isCancelled: true
        )
        await assertThrowsKind(.cancelled) {
            _ = try await handler.execute(
                ClipboardPanelPasteInput(entryID: "entry-x"), context: cancelledContext
            )
        }
        XCTAssertEqual(fixture.writer.attemptCount, 0)

        await fixture.controller.deactivate()
    }

    // MARK: - 搜索

    func testSearchReturnsSummariesTruncatedBySettingsLimit() async throws {
        let fixture = makeFixture()
        let idA = try entryID("entry-a")
        let idB = try entryID("entry-b")
        let idC = try entryID("entry-c")
        _ = try await fixture.store.record(
            formats: [try ClipboardFormatData.plainText("clip alpha")], entryID: idA
        )
        fixture.clock.advance(byMilliseconds: 100)
        let recordedB = try await fixture.store.record(
            formats: [
                try ClipboardFormatData.plainText("clip beta"),
                try htmlFormat("<b>clip beta</b>")
            ],
            entryID: idB
        )
        fixture.clock.advance(byMilliseconds: 100)
        _ = try await fixture.store.record(
            formats: [try ClipboardFormatData.plainText("clip gamma")], entryID: idC
        )

        try fixture.controller.activate(collectionEnabled: false)
        try await fixture.controller.setFavorite(entryID: idB, isFavorite: true)

        let handler = ClipboardPanelSearchHandler(controller: fixture.controller)
        let context = try panelContext(
            settingsValues: settingsValues(maxDisplayCount: 2)
        )
        let output = try await handler.execute(
            ClipboardPanelSearchInput(query: "clip"), context: context
        )
        XCTAssertEqual(output.entries.map(\.entryID), ["entry-c", "entry-b"],
                       "最近使用倒序且按设置上限截断")
        XCTAssertFalse(output.entries[0].isFavorite)
        XCTAssertTrue(output.entries[1].isFavorite)
        XCTAssertEqual(
            output.entries[1].formatIdentifiers,
            recordedB.entry.formats.map(\.uniformTypeIdentifier)
        )
        XCTAssertEqual(output.entries[1].totalByteCount, recordedB.entry.totalByteCount)
        XCTAssertEqual(output.entries[1].useCount, recordedB.entry.useCount)
        XCTAssertEqual(output.entries[1].textPreview, "clip beta")

        // 空查询按 T46 语义返回空结果（文本子串搜索）。
        let empty = try await handler.execute(
            ClipboardPanelSearchInput(query: ""), context: context
        )
        XCTAssertEqual(empty.entries, [])

        let cancelledContext = try panelContext(
            settingsValues: .object([:]), isCancelled: true
        )
        await assertThrowsKind(.cancelled) {
            _ = try await handler.execute(
                ClipboardPanelSearchInput(query: "clip"), context: cancelledContext
            )
        }

        await fixture.controller.deactivate()
    }

    func testSearchIllegalSettingsRejectBeforeSearch() async throws {
        let fixture = makeFixture()
        _ = try await fixture.store.record(
            formats: [try ClipboardFormatData.plainText("clip alpha")]
        )
        try fixture.controller.activate(collectionEnabled: false)
        let handler = ClipboardPanelSearchHandler(controller: fixture.controller)

        for values in [
            settingsValues(maxDisplayCount: 0),
            settingsValues(maxDisplayCount: 501),
            JSONValue.object(["unknownKey": .bool(true)])
        ] {
            let context = try panelContext(settingsValues: values)
            await assertThrowsKind(.invalidState) {
                _ = try await handler.execute(
                    ClipboardPanelSearchInput(query: "clip"), context: context
                )
            }
        }

        await fixture.controller.deactivate()
    }

    // MARK: - 切换与迟到隔离

    func testToggleSwitchesPresenterAndFailureKeepsState() async throws {
        let fixture = makeFixture()
        try fixture.controller.activate(collectionEnabled: false)
        let handler = ClipboardPanelToggleHandler(controller: fixture.controller)
        let context = try panelContext(settingsValues: .object([:]))

        let shown = try await handler.execute(ClipboardPanelToggleInput(), context: context)
        XCTAssertTrue(shown.isVisible)
        XCTAssertEqual(shown.generation, 1)
        XCTAssertEqual(fixture.presenter.presentCallCount, 1)

        let hidden = try await handler.execute(ClipboardPanelToggleInput(), context: context)
        XCTAssertFalse(hidden.isVisible)
        XCTAssertEqual(hidden.generation, 2)
        XCTAssertEqual(fixture.presenter.dismissCallCount, 1)

        // 呈现失败透传且状态 / 代次不变。
        _ = try fixture.controller.togglePanel()
        XCTAssertTrue(fixture.controller.diagnostics().isPanelVisible)
        let generationBefore = fixture.controller.diagnostics().generation
        fixture.presenter.setDismissError(PluginError.quotaExceeded("fake dismiss quota"))
        await assertThrowsKind(.quotaExceeded) {
            _ = try await handler.execute(ClipboardPanelToggleInput(), context: context)
        }
        XCTAssertTrue(fixture.controller.diagnostics().isPanelVisible)
        XCTAssertEqual(fixture.controller.diagnostics().generation, generationBefore)
        fixture.presenter.setDismissError(nil)

        await fixture.controller.deactivate()
    }

    func testLateSearchResultDroppedAfterPanelClose() async throws {
        let fixture = makeFixture()
        _ = try await fixture.store.record(
            formats: [try ClipboardFormatData.plainText("alpha note")],
            entryID: try entryID("entry-a")
        )
        try fixture.controller.activate(collectionEnabled: false)
        _ = try fixture.controller.togglePanel()
        XCTAssertTrue(fixture.controller.diagnostics().isPanelVisible)

        let staleGeneration = fixture.controller.beginSearch()
        fixture.presenter.simulateUserClose()
        XCTAssertFalse(fixture.controller.diagnostics().isPanelVisible)

        do {
            _ = try await fixture.controller.finishSearch(
                generation: staleGeneration, query: "alpha", limit: 10
            )
            XCTFail("关闭后的在途搜索结果必须丢弃")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .staleGeneration)
        }
        var diagnostics = fixture.controller.diagnostics()
        XCTAssertEqual(diagnostics.droppedLateResultCount, 1)
        XCTAssertEqual(diagnostics.generation, staleGeneration + 1)

        // 新代次搜索正常返回（关闭只丢弃在途旧结果，不唤起面板）。
        let fresh = try await fixture.controller.search(query: "alpha", limit: 10)
        XCTAssertEqual(fresh.count, 1)
        XCTAssertFalse(fixture.controller.diagnostics().isPanelVisible)
        diagnostics = fixture.controller.diagnostics()
        XCTAssertEqual(diagnostics.droppedLateResultCount, 1)

        await fixture.controller.deactivate()
    }

    func testLatePasteCommitDroppedAfterGenerationSwitch() async throws {
        let fixture = makeFixture()
        let id = try entryID("entry-1")
        _ = try await fixture.store.record(
            formats: [try ClipboardFormatData.plainText("PasteLate")], entryID: id
        )
        try fixture.controller.activate(collectionEnabled: false)
        _ = try fixture.controller.togglePanel()

        let prepared = try await fixture.controller.preparePaste(entryID: id)
        _ = try fixture.controller.togglePanel()
        await assertThrowsKind(.staleGeneration) {
            _ = try await fixture.controller.commitPaste(prepared)
        }
        XCTAssertEqual(fixture.writer.attemptCount, 0, "代次切换后不得写入剪贴板")
        XCTAssertEqual(fixture.controller.diagnostics().droppedLateResultCount, 1)

        // 当前代次重新准备并提交可正常写入恰一次。
        let freshPrepared = try await fixture.controller.preparePaste(entryID: id)
        let result = try await fixture.controller.commitPaste(freshPrepared)
        XCTAssertEqual(result.entryID, id)
        XCTAssertEqual(fixture.writer.writeCallCount, 1)

        await fixture.controller.deactivate()
    }

    // MARK: - 归档进出口

    func testArchiveCommandsRoundTripAndImportModes() async throws {
        let source = makeFixture()
        let idA = try entryID("entry-a")
        let idB = try entryID("entry-b")
        _ = try await source.store.record(
            formats: [try ClipboardFormatData.plainText("Alpha")], entryID: idA
        )
        source.clock.advance(byMilliseconds: 100)
        _ = try await source.store.record(
            formats: [
                try ClipboardFormatData.plainText("Beta"),
                try pngFormat([3])
            ],
            entryID: idB
        )
        let phraseSet = try ClipboardPhraseSet(
            id: try ClipboardPhraseSetID("set-1"),
            name: "归档集",
            phrases: [try ClipboardPhrase(trigger: "hi", values: ["嗨"])]
        )
        _ = try await source.store.savePhraseSet(phraseSet)
        try source.controller.activate(collectionEnabled: false)
        let expectedEntries = try await source.store.allEntries()

        let exportHandler = ClipboardPanelExportHandler(controller: source.controller)
        let context = try panelContext(settingsValues: .object([:]))
        let exported = try await exportHandler.execute(
            ClipboardPanelExportInput(), context: context
        )
        let exportedData = try XCTUnwrap(Data(base64Encoded: exported.archiveBase64))
        let exportedDirect = try await source.store.exportArchive()
        XCTAssertEqual(exportedData, exportedDirect,
                       "导出命令字节须与 T46 导出一致")
        XCTAssertEqual(exported.byteCount, Int64(exportedData.count))

        // 整替导入：目标条目与短语集与源一致。
        let target = makeFixture()
        try target.controller.activate(collectionEnabled: false)
        let importHandler = ClipboardPanelImportHandler(controller: target.controller)
        let replaced = try await importHandler.execute(
            ClipboardPanelImportInput(
                archiveBase64: exported.archiveBase64, mode: .replace
            ),
            context: context
        )
        XCTAssertEqual(replaced.mode, .replace)
        XCTAssertEqual(replaced.addedEntryCount, 2)
        XCTAssertEqual(replaced.skippedDuplicateEntryCount, 0)
        XCTAssertEqual(replaced.entryCount, 2)
        XCTAssertEqual(replaced.phraseSetCount, 1)
        let entriesAfterIllegal = try await target.store.allEntries()
        XCTAssertEqual(entriesAfterIllegal, expectedEntries)
        let phraseSetsAfterIllegal = try await target.store.allPhraseSets()
        XCTAssertEqual(phraseSetsAfterIllegal, [phraseSet])

        // 合并导入：同内容去重跳过、新条目并入（T46 模式语义）。
        let mergeTarget = makeFixture()
        let localID = try entryID("local-alpha")
        _ = try await mergeTarget.store.record(
            formats: [try ClipboardFormatData.plainText("Alpha")], entryID: localID
        )
        try mergeTarget.controller.activate(collectionEnabled: false)
        let mergeImporter = ClipboardPanelImportHandler(controller: mergeTarget.controller)
        let merged = try await mergeImporter.execute(
            ClipboardPanelImportInput(
                archiveBase64: exported.archiveBase64, mode: .merge
            ),
            context: context
        )
        XCTAssertEqual(merged.mode, .merge)
        XCTAssertEqual(merged.addedEntryCount, 1)
        XCTAssertEqual(merged.skippedDuplicateEntryCount, 1)
        XCTAssertEqual(merged.entryCount, 2)
        let mergeEntries = try await mergeTarget.store.allEntries()
        XCTAssertTrue(mergeEntries.contains { $0.id == localID })
        XCTAssertTrue(mergeEntries.contains { $0.id == idB })

        // 模式参数显式：缺失 mode 的 JSON 无法解码为命令输入。
        let missingModeJSON = Data(
            "{\"archiveBase64\":\"\(exported.archiveBase64)\"}".utf8
        )
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                ClipboardPanelImportInput.self, from: missingModeJSON
            )
        )

        // 非法 Base64 拒绝且现状不变。
        await assertThrowsKind(.invalidState) {
            _ = try await importHandler.execute(
                ClipboardPanelImportInput(
                    archiveBase64: "!!!not-base64!!!", mode: .replace
                ),
                context: context
            )
        }
        let entriesAfterIllegal2 = try await target.store.allEntries()
        XCTAssertEqual(entriesAfterIllegal2, expectedEntries)

        await source.controller.deactivate()
        await target.controller.deactivate()
        await mergeTarget.controller.deactivate()
    }

    // MARK: - 设置解码

    func testSettingsDecodeDefaultsAndIllegalValuesRejected() throws {
        let decoded = try ClipboardPanelSettings.decode(values: .object([:]))
        XCTAssertEqual(decoded, ClipboardPanelSettings.defaults)
        XCTAssertTrue(decoded.collectionEnabled, "采集缺省开启")
        XCTAssertEqual(decoded.panelHotkeyHint, ClipboardPanelLimits.defaultHotkeyHint)
        XCTAssertEqual(
            decoded.maxDisplayCount, ClipboardPanelLimits.defaultMaxDisplayCount
        )

        let manifest = try ClipboardPanelManifestFactory.manifest()
        let contribution = try XCTUnwrap(manifest.contributions.settings.first)
        XCTAssertEqual(contribution.route, ClipboardPanelManifestFactory.settingsRouteRaw)
        let properties = try XCTUnwrap(contribution.schema.properties)
        XCTAssertEqual(
            properties[ClipboardPanelSettings.collectionEnabledSettingKey]?.defaultValue,
            JSONValue.bool(true)
        )
        XCTAssertEqual(
            properties[ClipboardPanelSettings.panelHotkeyHintSettingKey]?.defaultValue,
            JSONValue.string(ClipboardPanelLimits.defaultHotkeyHint)
        )
        XCTAssertEqual(
            properties[ClipboardPanelSettings.maxDisplayCountSettingKey]?.defaultValue,
            JSONValue.number(
                .int(Int64(ClipboardPanelLimits.defaultMaxDisplayCount))
            )
        )

        let illegalValues: [JSONValue] = [
            .array([]),
            .object(["collectionEnabled": .string("true")]),
            .object(["maxDisplayCount": .number(.int(0))]),
            .object(["maxDisplayCount": .number(.int(501))]),
            .object(["maxDisplayCount": .string("50")]),
            .object(["maxDisplayCount": .number(.double(2.5))]),
            .object(["panelHotkeyHint": .number(.int(1))]),
            .object([
                "panelHotkeyHint": .string(
                    String(repeating: "x", count: 65)
                )
            ]),
            .object(["unknownKey": .bool(true)])
        ]
        for values in illegalValues {
            XCTAssertThrowsError(
                try ClipboardPanelSettings.decode(values: values),
                "非法设置必须拒绝：\(values)"
            ) { error in
                XCTAssertEqual((error as? PluginError)?.kind, .invalidState)
            }
        }
    }

    // MARK: - 清单、菜单与模块

    func testManifestPassesValidatorFreezesContributionsAndMenu() throws {
        let issues = ManifestValidator.validateManifest(
            json: ClipboardPanelManifestFactory.manifestJSONValue()
        )
        XCTAssertTrue(issues.isEmpty, "清单应通过全量校验：\(issues)")
        let textIssues = ManifestValidator.validateManifest(
            ClipboardPanelManifestFactory.manifestJSON()
        )
        XCTAssertTrue(textIssues.isEmpty, "清单文本应通过全量校验：\(textIssues)")

        let manifest = try ClipboardPanelManifestFactory.manifest()
        XCTAssertEqual(manifest.id.rawValue, ClipboardPanelManifestFactory.pluginIDRaw)
        XCTAssertEqual(
            manifest.version.description, ClipboardPanelManifestFactory.pluginVersionRaw
        )
        XCTAssertEqual(manifest.name, ClipboardPanelManifestFactory.pluginName)
        switch manifest.execution {
        case .inProcess(let execution):
            XCTAssertEqual(execution.module, ClipboardPanelManifestFactory.moduleName)
            XCTAssertEqual(
                execution.entrySymbol, ClipboardPanelManifestFactory.entrySymbol
            )
        default:
            XCTFail("剪贴板面板清单应为 inProcess 执行方式")
        }

        let expectedCommandIDs: Set<String> = [
            ClipboardPanelManifestFactory.toggleCommandIDRaw,
            ClipboardPanelManifestFactory.pasteEntryCommandIDRaw,
            ClipboardPanelManifestFactory.exportArchiveCommandIDRaw,
            ClipboardPanelManifestFactory.importArchiveCommandIDRaw,
            ClipboardPanelManifestFactory.searchCommandIDRaw
        ]
        XCTAssertEqual(
            Set(manifest.contributions.commands.map(\.id.rawValue)), expectedCommandIDs
        )
        XCTAssertEqual(manifest.contributions.commands.count, 5)
        let effectsByID = Dictionary(
            uniqueKeysWithValues: manifest.contributions.commands.map {
                ($0.id.rawValue, $0.effect)
            }
        )
        XCTAssertEqual(
            effectsByID[ClipboardPanelManifestFactory.toggleCommandIDRaw], .localMutation
        )
        XCTAssertEqual(
            effectsByID[ClipboardPanelManifestFactory.pasteEntryCommandIDRaw],
            .localMutation
        )
        XCTAssertEqual(
            effectsByID[ClipboardPanelManifestFactory.exportArchiveCommandIDRaw], .pure
        )
        XCTAssertEqual(
            effectsByID[ClipboardPanelManifestFactory.importArchiveCommandIDRaw],
            .localMutation
        )
        XCTAssertEqual(
            effectsByID[ClipboardPanelManifestFactory.searchCommandIDRaw], .pure
        )

        // 导入输入模式显式必填（schema required 含 mode）。
        let importCommand = try XCTUnwrap(manifest.contributions.commands.first {
            $0.id.rawValue == ClipboardPanelManifestFactory.importArchiveCommandIDRaw
        })
        XCTAssertEqual(
            Set(importCommand.inputSchema.required ?? []),
            ["archiveBase64", "mode"]
        )

        let menus = manifest.contributions.menus
        XCTAssertEqual(menus.count, 1)
        XCTAssertEqual(menus.first?.location, ClipboardPanelManifestFactory.menuLocation)
        XCTAssertEqual(
            menus.first?.command.rawValue,
            ClipboardPanelManifestFactory.toggleCommandIDRaw,
            "菜单贡献须引用面板切换命令"
        )
        XCTAssertEqual(
            Set(manifest.capabilities.map(\.id.rawValue)),
            [
                ClipboardPanelManifestFactory.readCapabilityIDRaw,
                ClipboardPanelManifestFactory.writeCapabilityIDRaw
            ]
        )
        XCTAssertEqual(
            Set(manifest.activation.map(\.jsonRepresentation)),
            Set(expectedCommandIDs.map { JSONValue.string("onCommand:\($0)") })
        )

        // 菜单快照构建器可消费（tools 区、激活态可执行 / 休眠态禁用）。
        let activated = PluginMenuSnapshotBuilder.build(
            manifests: [manifest],
            reservedCommandIDs: [],
            activatedPluginIDs: [manifest.id]
        )
        XCTAssertEqual(activated.sections.map(\.location), ["tools"])
        XCTAssertEqual(activated.entries.count, 1)
        let entry = try XCTUnwrap(activated.entries.first)
        XCTAssertEqual(
            entry.commandID.rawValue, ClipboardPanelManifestFactory.toggleCommandIDRaw
        )
        XCTAssertEqual(entry.pluginID, manifest.id)
        XCTAssertEqual(entry.title, ClipboardPanelManifestFactory.toggleCommandTitle)
        XCTAssertTrue(entry.isEnabled)

        let dormant = PluginMenuSnapshotBuilder.build(
            manifests: [manifest],
            reservedCommandIDs: [],
            activatedPluginIDs: []
        )
        XCTAssertEqual(dormant.entries.count, 1)
        let dormantEntry = try XCTUnwrap(dormant.entries.first)
        XCTAssertFalse(dormantEntry.isEnabled)
        XCTAssertEqual(dormantEntry.invalidReason, .pluginNotActivated)
    }

    func testModuleRegistrationBindsFiveCommandsWithFactorySchemas() async throws {
        let fixture = makeFixture()
        _ = try await fixture.store.record(
            formats: [try ClipboardFormatData.plainText("registered clip")],
            entryID: try entryID("entry-r")
        )
        try fixture.controller.activate(collectionEnabled: false)
        let module = try ClipboardPanelModule(controller: fixture.controller)
        let registrar = RegistrarDouble()
        try module.register(in: registrar)

        XCTAssertEqual(registrar.services.count, 0)
        XCTAssertEqual(registrar.commands.count, 5)
        XCTAssertEqual(
            Set(registrar.commands.map(\.commandID.rawValue)),
            [
                ClipboardPanelManifestFactory.toggleCommandIDRaw,
                ClipboardPanelManifestFactory.pasteEntryCommandIDRaw,
                ClipboardPanelManifestFactory.exportArchiveCommandIDRaw,
                ClipboardPanelManifestFactory.importArchiveCommandIDRaw,
                ClipboardPanelManifestFactory.searchCommandIDRaw
            ]
        )
        for recorded in registrar.commands {
            let expectedSchemaJSON: (String) -> JSONValue = { commandID in
                switch commandID {
                case ClipboardPanelManifestFactory.toggleCommandIDRaw:
                    return ClipboardPanelManifestFactory.emptyInputSchema
                        .jsonRepresentation
                case ClipboardPanelManifestFactory.pasteEntryCommandIDRaw:
                    return ClipboardPanelManifestFactory.pasteEntryInputSchema
                        .jsonRepresentation
                case ClipboardPanelManifestFactory.exportArchiveCommandIDRaw:
                    return ClipboardPanelManifestFactory.emptyInputSchema
                        .jsonRepresentation
                case ClipboardPanelManifestFactory.importArchiveCommandIDRaw:
                    return ClipboardPanelManifestFactory.importArchiveInputSchema
                        .jsonRepresentation
                default:
                    return ClipboardPanelManifestFactory.searchInputSchema
                        .jsonRepresentation
                }
            }
            XCTAssertEqual(
                recorded.inputSchema.jsonRepresentation,
                expectedSchemaJSON(recorded.commandID.rawValue),
                "注册输入 schema 应与清单工厂同源"
            )
        }

        // 注册后以测试替身上下文驱动真实搜索 Handler（既有路由口径）。
        let searchRecorded = try XCTUnwrap(registrar.commands.first {
            $0.commandID.rawValue == ClipboardPanelManifestFactory.searchCommandIDRaw
        })
        let searchHandler = try XCTUnwrap(
            searchRecorded.handler as? ClipboardPanelSearchHandler
        )
        let context = try panelContext(settingsValues: .object([:]))
        let output = try await searchHandler.execute(
            ClipboardPanelSearchInput(query: "clip"), context: context
        )
        XCTAssertEqual(output.entries.map(\.entryID), ["entry-r"])

        await fixture.controller.deactivate()
    }

    // MARK: - 原生插件生命周期

    private func makePluginContext(
        settingsValues: JSONValue, scope: ScopeDouble, generation: String = "gen-a"
    ) throws -> PluginContextDouble {
        let route = try SettingsRoute(ClipboardPanelManifestFactory.settingsRouteRaw)
        return PluginContextDouble(
            identity: PluginIdentity(
                pluginID: try PluginID(ClipboardPanelManifestFactory.pluginIDRaw),
                pluginVersion: try SemanticVersion(
                    parsing: ClipboardPanelManifestFactory.pluginVersionRaw
                )
            ),
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-clipboard-panel"),
                generation: try GenerationID(generation)
            ),
            settings: SettingsDouble(route: route, revision: 1, values: settingsValues),
            services: ServiceClientsDouble(),
            scope: scope,
            nativeLifecycle: nil
        )
    }

    func testNativePluginEnabledSettingsSubscribesAndDeactivateStops() async throws {
        let fixture = makeFixture()
        let plugin = ClipboardPanelNativePlugin(controller: fixture.controller)
        let scope = ScopeDouble()
        let context = try makePluginContext(
            settingsValues: settingsValues(collectionEnabled: true), scope: scope
        )

        try await plugin.activate(context: context)
        XCTAssertEqual(fixture.observer.subscribeCallCount, 1)
        XCTAssertEqual(fixture.controller.diagnostics().activeSubscriptionCount, 1)
        let trackedTokens = await scope.tokens
        XCTAssertEqual(trackedTokens.count, 1)
        XCTAssertEqual(plugin.activatedRuntimes.count, 1)
        XCTAssertEqual(plugin.activatedRuntimes.first?.generation.rawValue, "gen-a")

        fixture.observer.push(try snapshot(1, texts: ["Alpha"]))
        await fixture.controller.flushPendingRecordings()
        let statsAfterPush = try await fixture.store.statistics()
        XCTAssertEqual(statsAfterPush.entryCount, 1)

        await plugin.deactivate(reason: .disabled)
        XCTAssertEqual(fixture.observer.cancelCallCount, 1)
        XCTAssertEqual(fixture.controller.diagnostics().activeSubscriptionCount, 0)
        XCTAssertTrue(plugin.trackedTokens.isEmpty)
        XCTAssertEqual(plugin.deactivationReasons, [.disabled])
        let statsAfterDeactivate = try await fixture.store.statistics()
        XCTAssertEqual(
            statsAfterDeactivate.entryCount, 1,
            "停用保留存储数据"
        )

        await plugin.deactivate(reason: .idle)
        XCTAssertEqual(fixture.observer.cancelCallCount, 1, "停用幂等")
        XCTAssertEqual(plugin.deactivationReasons, [.disabled, .idle])
    }

    func testNativePluginDisabledAndIllegalSettingsDoNotSubscribe() async throws {
        let disabledFixture = makeFixture()
        let disabledPlugin = ClipboardPanelNativePlugin(controller: disabledFixture.controller)
        let disabledScope = ScopeDouble()
        let disabledContext = try makePluginContext(
            settingsValues: settingsValues(collectionEnabled: false),
            scope: disabledScope,
            generation: "gen-disabled"
        )
        try await disabledPlugin.activate(context: disabledContext)
        XCTAssertEqual(disabledFixture.observer.subscribeCallCount, 0,
                       "采集关闭设置不得订阅")
        let disabledTokens = await disabledScope.tokens
        XCTAssertEqual(disabledTokens.count, 0)
        await disabledPlugin.deactivate(reason: .disabled)

        let illegalFixture = makeFixture()
        let illegalPlugin = ClipboardPanelNativePlugin(controller: illegalFixture.controller)
        let illegalContext = try makePluginContext(
            settingsValues: settingsValues(maxDisplayCount: 0),
            scope: ScopeDouble(),
            generation: "gen-illegal"
        )
        await assertThrowsKind(.invalidState) {
            try await illegalPlugin.activate(context: illegalContext)
        }
        XCTAssertEqual(illegalFixture.observer.subscribeCallCount, 0,
                       "非法设置激活拒绝且不得订阅")
        XCTAssertFalse(illegalFixture.controller.diagnostics().isActive)
    }

    // MARK: - 资源计数归零

    func testResourceCounterReturnsToZeroAfterDeactivate() async throws {
        let counter = ResourceCounter()
        let fixture = makeFixture(counter: counter)
        try fixture.controller.activate(collectionEnabled: true)
        XCTAssertEqual(counter.activeCount(.subscription), 1)

        fixture.observer.push(try snapshot(1, texts: ["Alpha"]))
        await fixture.controller.flushPendingRecordings()

        await fixture.controller.deactivate()
        XCTAssertEqual(counter.activeCount(.subscription), 0)
        XCTAssertEqual(counter.totalActiveCount, 0)
        XCTAssertTrue(counter.inspectLeaks().isEmpty)
        try counter.assertNoLeaks()
        assertNoLeaks(counter)
    }
}
