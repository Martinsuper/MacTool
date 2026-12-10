//
// ClipboardPrimitiveAccessTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T27-06 系统剪贴板访问与变化原语单元测试：
// - 授权后多格式读写往返（文本 + PNG + HTML + 文件 URL + 自定义类型保真）、
//   快照变更计数原样透传；
// - 读/写权限分别门禁：未获批或非 granted 一律拒绝且后端零调用；
//   整体失效优先于权限错误；
// - 空条目、空字节、非法自定义类型与单条超限拒绝且不触达后端；
// - 变化通知：计数实际变化投递、同计数重复回调过滤计数、退订后不投递、
//   迟到回调丢弃计数；
// - 写入 A 后读回只含 A、再写 B 后读回只含 B（无历史混入）；
//   撤回/invalidateAll 后读写与回调全停，重新装配生效；
// - 显式不可用兜底后端在使用前显式拒绝；
// - 每个测试结束以 ResourceCounter 断言订阅资源归零。
// 全部经假后端手动推进变更计数，严禁真实系统剪贴板读写、真实
// Task.sleep 与 AppKit。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import XCTest

// MARK: - 假权限供给

/// 内存权限状态供给：支持同步推送变化（模拟系统撤回/授予）。
private final class ClipboardFakePermissionProvider: PermissionStatusProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [CapabilityID: LifecyclePermissionStatus]
    private var observers: [(id: UUID, handler: @Sendable (PermissionStatusSnapshot) -> Void)] = []

    init(initial: [CapabilityID: LifecyclePermissionStatus] = [:]) {
        self.statuses = initial
    }

    func currentStatus(for capabilityID: CapabilityID) -> LifecyclePermissionStatus {
        lock.lock()
        defer { lock.unlock() }
        return statuses[capabilityID] ?? .notDetermined
    }

    func observeStatusChanges(
        _ handler: @escaping @Sendable (PermissionStatusSnapshot) -> Void
    ) -> PermissionStatusObservation {
        let id = UUID()
        lock.lock()
        observers.append((id: id, handler: handler))
        lock.unlock()
        return PermissionStatusObservation { [weak self] in
            self?.removeObserver(id)
        }
    }

    /// 更新状态并同步推送（模拟系统撤回或授予）。
    func update(_ status: LifecyclePermissionStatus, for capabilityID: CapabilityID) {
        lock.lock()
        statuses[capabilityID] = status
        let handlers = observers.map { $0.handler }
        lock.unlock()
        let snapshot = PermissionStatusSnapshot(capabilityID: capabilityID, status: status)
        for handler in handlers { handler(snapshot) }
    }

    private func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeAll { $0.id == id }
        lock.unlock()
    }
}

// MARK: - 假剪贴板后端

/// 记录调用的假系统剪贴板后端：手动推进变更计数，整表替换写入，
/// 写入后同步触发变化回调；注销后保留最近回调以模拟在途迟到回调
/// 竞态（服务层必须自行丢弃，不得投递）。
private final class FakeSystemClipboardBackend: SystemClipboardBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var changeCountStorage: Int64
    private var itemsStorage: [ClipboardItemData]
    private var activeHandler: (@Sendable (ClipboardSnapshot) -> Void)?
    private var lastRegisteredHandler: (@Sendable (ClipboardSnapshot) -> Void)?
    private var readCallCountStorage = 0
    private var writeCallCountStorage = 0
    private var registerCallCountStorage = 0
    private var unregisterCallCountStorage = 0

    init(changeCount: Int64 = 0, items: [ClipboardItemData] = []) {
        changeCountStorage = changeCount
        itemsStorage = items
    }

    /// 当前变更计数（不计为读取调用）。
    var changeCount: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return changeCountStorage
    }

    /// 当前条目（不计为读取调用）。
    var items: [ClipboardItemData] {
        lock.lock()
        defer { lock.unlock() }
        return itemsStorage
    }

    /// 读取快照调用次数（含订阅基线读取）。
    var readCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return readCallCountStorage
    }

    /// 整表写入调用次数。
    var writeCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return writeCallCountStorage
    }

    /// 变化回调注册次数。
    var registerCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return registerCallCountStorage
    }

    /// 变化回调注销次数（取消凭据实际移除回调时计一次）。
    var unregisterCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return unregisterCallCountStorage
    }

    /// 全部后端交互次数（读取 + 写入 + 注册）。
    var totalCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return readCallCountStorage + writeCallCountStorage + registerCallCountStorage
    }

    func currentSnapshot() throws -> ClipboardSnapshot {
        lock.lock()
        defer { lock.unlock() }
        readCallCountStorage += 1
        return ClipboardSnapshot(changeCount: changeCountStorage, items: itemsStorage)
    }

    func writeItems(_ items: [ClipboardItemData]) throws {
        lock.lock()
        writeCallCountStorage += 1
        itemsStorage = items
        changeCountStorage += 1
        let snapshot = ClipboardSnapshot(changeCount: changeCountStorage, items: items)
        let handler = activeHandler
        lock.unlock()
        handler?(snapshot)
    }

    @discardableResult
    func registerChangeHandler(
        _ handler: @escaping @Sendable (ClipboardSnapshot) -> Void
    ) -> ClipboardChangeObservation {
        lock.lock()
        registerCallCountStorage += 1
        activeHandler = handler
        lastRegisteredHandler = handler
        lock.unlock()
        return ClipboardChangeObservation { [weak self] in
            self?.unregister()
        }
    }

    /// 设置为给定快照并触发已注册变化回调（外部应用改动剪贴板）。
    /// 同计数快照可重复推送以验证服务层去重过滤。
    func pushSnapshot(changeCount: Int64, items: [ClipboardItemData]) {
        lock.lock()
        changeCountStorage = changeCount
        itemsStorage = items
        let handler = activeHandler
        lock.unlock()
        handler?(ClipboardSnapshot(changeCount: changeCount, items: items))
    }

    /// 绕过注销状态直接以最近注册的回调投递一次迟到回调
    /// （模拟注销/失效竞态中的在途回调；不改后端状态）。
    func simulateLateCallback(changeCount: Int64, items: [ClipboardItemData]) {
        lock.lock()
        let handler = lastRegisteredHandler
        lock.unlock()
        handler?(ClipboardSnapshot(changeCount: changeCount, items: items))
    }

    private func unregister() {
        lock.lock()
        if activeHandler != nil {
            activeHandler = nil
            unregisterCallCountStorage += 1
        }
        lock.unlock()
    }
}

// MARK: - 变化收集器

/// 线程安全变化快照收集器（测试侧订阅回调落点）。
private final class ClipboardSnapshotCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ClipboardSnapshot] = []

    /// 已收集快照（按投递序）。
    var snapshots: [ClipboardSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ snapshot: ClipboardSnapshot) {
        lock.lock()
        storage.append(snapshot)
        lock.unlock()
    }
}

// MARK: - 测试

final class ClipboardPrimitiveAccessTests: XCTestCase {
    // MARK: 夹具

    private struct Fixture {
        let provider: ClipboardFakePermissionProvider
        let statusAdapter: SystemPermissionStateAdapter
        let backend: FakeSystemClipboardBackend
        let service: SystemClipboardAccessService
        let counter: ResourceCounter
        let collector: ClipboardSnapshotCollector
    }

    private func makeFixture(
        readStatus: LifecyclePermissionStatus = .granted,
        writeStatus: LifecyclePermissionStatus = .granted,
        approved: Set<CapabilityID>? = nil,
        maximumItemBytes: Int = ProtocolQuotas.maxChunkBytes,
        initialChangeCount: Int64 = 0,
        initialItems: [ClipboardItemData] = []
    ) -> Fixture {
        let provider = ClipboardFakePermissionProvider(initial: [
            ClipboardCapability.read: readStatus,
            ClipboardCapability.write: writeStatus
        ])
        let statusAdapter = SystemPermissionStateAdapter(provider: provider)
        let backend = FakeSystemClipboardBackend(
            changeCount: initialChangeCount, items: initialItems
        )
        let service = SystemClipboardAccessService(
            backend: backend,
            statusAdapter: statusAdapter,
            approvedCapabilities: approved
                ?? [ClipboardCapability.read, ClipboardCapability.write],
            maximumItemBytes: maximumItemBytes
        )
        return Fixture(
            provider: provider,
            statusAdapter: statusAdapter,
            backend: backend,
            service: service,
            counter: ResourceCounter(),
            collector: ClipboardSnapshotCollector()
        )
    }

    private func textItem(_ text: String) -> ClipboardItemData {
        ClipboardItemData(contentType: .plainText, data: Data(text.utf8))
    }

    /// 订阅并登记进 ResourceCounter（测试侧记账）；退订/失效后须由
    /// 调用方核销对应标识，最终断言归零。
    private func trackedSubscribe(_ fixture: Fixture) throws -> UUID {
        let collector = fixture.collector
        let subscriptionID = try fixture.service.subscribeToChanges { snapshot in
            collector.append(snapshot)
        }
        fixture.counter.acquire(.subscription, identifier: subscriptionID.uuidString)
        return subscriptionID
    }

    /// 退订并核销（确有订阅者被移除时）。
    @discardableResult
    private func trackedUnsubscribe(_ fixture: Fixture, subscriptionID: UUID) -> Bool {
        let removed = fixture.service.unsubscribe(subscriptionID: subscriptionID)
        if removed {
            fixture.counter.release(.subscription, identifier: subscriptionID.uuidString)
        }
        return removed
    }

    /// 断言操作抛出指定 kind 的 PluginError（其它错误类型直接失败）。
    private func assertThrowsKind(
        _ kind: PlatformErrorKind,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        do {
            try operation()
            XCTFail("必须抛出 kind=\(kind.rawValue) 的 PluginError", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, kind, file: file, line: line)
        } catch {
            XCTFail("必须抛出 PluginError，实际为 \(error)", file: file, line: line)
        }
    }

    // MARK: 能力常量与类型标识

    func testCapabilityConstantsAndContentTypeIdentifiers() throws {
        XCTAssertEqual(ClipboardCapability.read.rawValue, "clipboard.read")
        XCTAssertEqual(ClipboardCapability.write.rawValue, "clipboard.write")
        XCTAssertEqual(Set(ClipboardCapability.supported), [ClipboardCapability.read, ClipboardCapability.write])
        XCTAssertTrue(ClipboardCapability.isSupported(ClipboardCapability.read))
        XCTAssertFalse(ClipboardCapability.isSupported(try CapabilityID("screen.capture")))

        XCTAssertEqual(ClipboardContentType.plainText.uniformTypeIdentifier, "public.utf8-plain-text")
        XCTAssertEqual(ClipboardContentType.html.uniformTypeIdentifier, "public.html")
        XCTAssertEqual(ClipboardContentType.png.uniformTypeIdentifier, "public.png")
        XCTAssertEqual(ClipboardContentType.fileURL.uniformTypeIdentifier, "public.file-url")

        let custom = try ClipboardContentType.customType("com.example.custom-data")
        XCTAssertEqual(custom, .custom("com.example.custom-data"))
        XCTAssertEqual(custom.uniformTypeIdentifier, "com.example.custom-data")

        assertThrowsKind(.invalidState) { _ = try ClipboardContentType.customType("") }
        assertThrowsKind(.invalidState) { _ = try ClipboardContentType.customType("  ") }
        assertThrowsKind(.invalidState) { _ = try ClipboardContentType.customType("com.example.has space") }
    }

    // MARK: 读取透传与多格式往返

    func testReadReturnsBackendSnapshotVerbatimWithChangeCount() throws {
        let seeded = [
            textItem("后端预置文本"),
            ClipboardItemData(contentType: .png, data: Data([0x89, 0x50, 0x4E, 0x47]))
        ]
        let fixture = makeFixture(initialChangeCount: 41, initialItems: seeded)

        let snapshot = try fixture.service.readSnapshot()
        XCTAssertEqual(snapshot.changeCount, 41, "变更计数原样透传")
        XCTAssertEqual(snapshot.items, seeded, "多格式条目原样往返")
        XCTAssertEqual(fixture.backend.readCallCount, 1)
        assertNoLeaks(fixture.counter)
    }

    func testWriteReadRoundTripPreservesMultiFormatItems() throws {
        let fixture = makeFixture(initialChangeCount: 7)
        let custom = try ClipboardContentType.customType("com.example.custom-data")
        // PNG 字节含 0x00，验证二进制保真；文件 URL 字节为路径文本。
        let items = [
            textItem("你好 🙂"),
            ClipboardItemData(contentType: .html, data: Data("<b>你好</b>".utf8)),
            ClipboardItemData(contentType: .png, data: Data([0x89, 0x50, 0x00, 0xFF])),
            ClipboardItemData(
                contentType: .fileURL, data: Data("file:///tmp/report.txt".utf8)
            ),
            ClipboardItemData(contentType: custom, data: Data([0x01, 0x02, 0x03]))
        ]

        try fixture.service.writeItems(items)
        XCTAssertEqual(fixture.backend.writeCallCount, 1)
        XCTAssertEqual(fixture.backend.changeCount, 8, "写入后变更计数递增")

        let snapshot = try fixture.service.readSnapshot()
        XCTAssertEqual(snapshot.changeCount, 8)
        XCTAssertEqual(snapshot.items, items, "五种格式逐项保真")
        XCTAssertEqual(snapshot.items[2].data, Data([0x89, 0x50, 0x00, 0xFF]))
        assertNoLeaks(fixture.counter)
    }

    func testWriteReplacesContentsWithoutHistoryMixing() throws {
        let fixture = makeFixture()
        let itemsA = [textItem("A"), ClipboardItemData(contentType: .png, data: Data([0x0A]))]
        let itemsB = [textItem("B")]

        try fixture.service.writeItems(itemsA)
        XCTAssertEqual(try fixture.service.readSnapshot().items, itemsA, "写入 A 后只含 A")

        try fixture.service.writeItems(itemsB)
        let afterB = try fixture.service.readSnapshot()
        XCTAssertEqual(afterB.items, itemsB, "再写 B 后只含 B，无历史混入")
        XCTAssertEqual(afterB.changeCount, 2)
        XCTAssertEqual(fixture.backend.items, itemsB)
        assertNoLeaks(fixture.counter)
    }

    // MARK: 权限门禁（读写分别）

    func testReadDeniedForEveryNonGrantedStatusWhileWriteStillWorks() throws {
        for status in [
            LifecyclePermissionStatus.denied, .notDetermined, .restricted
        ] {
            let fixture = makeFixture(readStatus: status)

            assertThrowsKind(.permissionDenied) { _ = try fixture.service.readSnapshot() }
            assertThrowsKind(.permissionDenied) {
                _ = try fixture.service.subscribeToChanges { _ in }
            }
            XCTAssertEqual(fixture.backend.totalCallCount, 0, "读拒绝时后端零调用")

            // 写权限独立 granted：写入仍可成功，读门禁不连带写。
            try fixture.service.writeItems([textItem("仅写")])
            XCTAssertEqual(fixture.backend.writeCallCount, 1)
            assertThrowsKind(.permissionDenied) { _ = try fixture.service.readSnapshot() }
            assertNoLeaks(fixture.counter)
        }
    }

    func testWriteDeniedForEveryNonGrantedStatusWhileReadStillWorks() throws {
        for status in [
            LifecyclePermissionStatus.denied, .notDetermined, .restricted
        ] {
            let fixture = makeFixture(writeStatus: status, initialChangeCount: 3)

            assertThrowsKind(.permissionDenied) {
                try fixture.service.writeItems([textItem("x")])
            }
            XCTAssertEqual(fixture.backend.writeCallCount, 0, "写拒绝时后端零调用")

            // 读权限独立 granted：读取仍可成功，快照原样返回。
            let snapshot = try fixture.service.readSnapshot()
            XCTAssertEqual(snapshot.changeCount, 3)
            XCTAssertEqual(fixture.backend.readCallCount, 1)
            assertNoLeaks(fixture.counter)
        }
    }

    func testUnapprovedCapabilitiesRejectedWithoutTouchingBackend() throws {
        // 双双未获批：读写与订阅全拒绝。
        let noneApproved = makeFixture(approved: [])
        assertThrowsKind(.permissionDenied) { _ = try noneApproved.service.readSnapshot() }
        assertThrowsKind(.permissionDenied) {
            try noneApproved.service.writeItems([textItem("x")])
        }
        assertThrowsKind(.permissionDenied) {
            _ = try noneApproved.service.subscribeToChanges { _ in }
        }
        XCTAssertEqual(noneApproved.backend.totalCallCount, 0)
        assertNoLeaks(noneApproved.counter)

        // 仅获批读：写拒绝、读放行。
        let readOnly = makeFixture(approved: [ClipboardCapability.read])
        assertThrowsKind(.permissionDenied) {
            try readOnly.service.writeItems([textItem("x")])
        }
        XCTAssertEqual(readOnly.backend.writeCallCount, 0)
        _ = try readOnly.service.readSnapshot()
        assertNoLeaks(readOnly.counter)

        // 仅获批写：读与订阅拒绝、写放行。
        let writeOnly = makeFixture(approved: [ClipboardCapability.write])
        assertThrowsKind(.permissionDenied) { _ = try writeOnly.service.readSnapshot() }
        assertThrowsKind(.permissionDenied) {
            _ = try writeOnly.service.subscribeToChanges { _ in }
        }
        XCTAssertEqual(writeOnly.backend.readCallCount, 0)
        XCTAssertEqual(writeOnly.backend.registerCallCount, 0)
        try writeOnly.service.writeItems([textItem("x")])
        XCTAssertEqual(writeOnly.backend.writeCallCount, 1)
        assertNoLeaks(writeOnly.counter)
    }

    func testInvalidationTakesPriorityOverPermissionErrors() throws {
        let fixture = makeFixture(initialChangeCount: 5, initialItems: [textItem("基线")])
        _ = try fixture.service.readSnapshot()
        XCTAssertEqual(fixture.service.invalidateAll(), 0, "无订阅时失效清零订阅")
        XCTAssertTrue(fixture.service.isInvalidated)

        // 先失效再撤回双能力：后续一律 invalidState 而非 permissionDenied。
        fixture.provider.update(.denied, for: ClipboardCapability.read)
        fixture.provider.update(.denied, for: ClipboardCapability.write)
        let callsBefore = fixture.backend.totalCallCount
        assertThrowsKind(.invalidState) { _ = try fixture.service.readSnapshot() }
        assertThrowsKind(.invalidState) {
            try fixture.service.writeItems([textItem("x")])
        }
        assertThrowsKind(.invalidState) {
            _ = try fixture.service.subscribeToChanges { _ in }
        }
        XCTAssertEqual(fixture.backend.totalCallCount, callsBefore, "失效拒绝不触达后端")
        assertNoLeaks(fixture.counter)
    }

    // MARK: 写入校验

    func testEmptyAndInvalidWriteItemsRejectedWithoutTouchingBackend() throws {
        let fixture = makeFixture(initialChangeCount: 2, initialItems: [textItem("原样")])

        assertThrowsKind(.invalidState) { try fixture.service.writeItems([]) }
        assertThrowsKind(.invalidState) {
            try fixture.service.writeItems([
                ClipboardItemData(contentType: .plainText, data: Data())
            ])
        }
        assertThrowsKind(.invalidState) {
            try fixture.service.writeItems([
                ClipboardItemData(contentType: .custom(""), data: Data([0x01]))
            ])
        }
        assertThrowsKind(.invalidState) {
            try fixture.service.writeItems([
                ClipboardItemData(contentType: .custom("com.example.has space"), data: Data([0x01]))
            ])
        }
        XCTAssertEqual(fixture.backend.writeCallCount, 0, "校验拒绝不得触达后端")
        XCTAssertEqual(fixture.backend.items, [textItem("原样")], "后端内容保持不变")
        XCTAssertEqual(fixture.backend.changeCount, 2)
        assertNoLeaks(fixture.counter)
    }

    func testOversizedSingleItemRejectedWithQuotaExceededAndNoBackendTouch() throws {
        let fixture = makeFixture(maximumItemBytes: 4)

        assertThrowsKind(.quotaExceeded) {
            try fixture.service.writeItems([
                ClipboardItemData(contentType: .plainText, data: Data("12345".utf8))
            ])
        }
        // 多条目中任一超限整单拒绝，先行条目不落入后端。
        assertThrowsKind(.quotaExceeded) {
            try fixture.service.writeItems([
                textItem("12"),
                ClipboardItemData(contentType: .png, data: Data(count: 5))
            ])
        }
        XCTAssertEqual(fixture.backend.writeCallCount, 0)

        // 边界：恰满上限放行。
        try fixture.service.writeItems([
            ClipboardItemData(contentType: .plainText, data: Data("1234".utf8))
        ])
        XCTAssertEqual(fixture.backend.writeCallCount, 1)
        assertNoLeaks(fixture.counter)
    }

    func testDefaultItemLimitAlignsWithProtocolQuotas() throws {
        let fixture = makeFixture()
        XCTAssertEqual(
            fixture.service.maximumItemBytes, ProtocolQuotas.maxChunkBytes,
            "默认单条上限对齐 ProtocolQuotas.maxChunkBytes"
        )
        XCTAssertEqual(ProtocolQuotas.maxChunkBytes, 262_144)

        assertThrowsKind(.quotaExceeded) {
            try fixture.service.writeItems([
                ClipboardItemData(
                    contentType: .png, data: Data(count: ProtocolQuotas.maxChunkBytes + 1)
                )
            ])
        }
        XCTAssertEqual(fixture.backend.writeCallCount, 0)
        assertNoLeaks(fixture.counter)
    }

    // MARK: 变化观察

    func testChangeNotificationsDeliverOnChangeAndFilterDuplicates() throws {
        let fixture = makeFixture(initialChangeCount: 10, initialItems: [textItem("v10")])
        let subscriptionID = try trackedSubscribe(fixture)
        XCTAssertEqual(fixture.backend.registerCallCount, 1, "首订阅注册后端回调一次")
        XCTAssertEqual(fixture.backend.readCallCount, 1, "订阅建立基线读取一次")
        XCTAssertTrue(fixture.service.stats().isObservingBackend)

        // 与基线同计数的回调：过滤，不投递。
        fixture.backend.pushSnapshot(changeCount: 10, items: [textItem("v10")])
        XCTAssertEqual(fixture.collector.snapshots.count, 0)
        XCTAssertEqual(fixture.service.stats().filteredDuplicateCallbackCount, 1)

        // 计数实际变化：投递新快照原样。
        fixture.backend.pushSnapshot(changeCount: 11, items: [textItem("v11")])
        XCTAssertEqual(fixture.collector.snapshots.map(\.changeCount), [11])
        XCTAssertEqual(fixture.collector.snapshots.first?.items, [textItem("v11")])

        // 同计数重复回调：过滤计数递增，投递数不变。
        fixture.backend.pushSnapshot(changeCount: 11, items: [textItem("v11")])
        XCTAssertEqual(fixture.collector.snapshots.count, 1)
        XCTAssertEqual(fixture.service.stats().filteredDuplicateCallbackCount, 2)
        XCTAssertEqual(fixture.service.stats().deliveredChangeCount, 1)

        fixture.backend.pushSnapshot(changeCount: 12, items: [textItem("v12")])
        XCTAssertEqual(fixture.collector.snapshots.map(\.changeCount), [11, 12])
        XCTAssertEqual(fixture.service.stats().deliveredChangeCount, 2)
        XCTAssertEqual(fixture.service.stats().filteredDuplicateCallbackCount, 2)

        XCTAssertTrue(trackedUnsubscribe(fixture, subscriptionID: subscriptionID))
        assertNoLeaks(fixture.counter)
    }

    func testUnsubscribeStopsDeliveryAndLateCallbacksAreDropped() throws {
        let fixture = makeFixture(initialChangeCount: 20, initialItems: [textItem("v20")])
        let subscriptionID = try trackedSubscribe(fixture)
        fixture.backend.pushSnapshot(changeCount: 21, items: [textItem("v21")])
        XCTAssertEqual(fixture.collector.snapshots.map(\.changeCount), [21])

        XCTAssertTrue(trackedUnsubscribe(fixture, subscriptionID: subscriptionID))
        XCTAssertFalse(
            fixture.service.unsubscribe(subscriptionID: subscriptionID),
            "重复退订返回 false 且无副作用"
        )
        XCTAssertEqual(fixture.backend.unregisterCallCount, 1, "末订阅退订注销后端回调")
        XCTAssertFalse(fixture.service.stats().isObservingBackend)
        XCTAssertEqual(fixture.service.activeSubscriptionCount, 0)

        // 后端后续变化不再到达：实际推送与迟到在途回调均不投递，
        // 迟到回调经服务丢弃计数可观测。
        fixture.backend.pushSnapshot(changeCount: 22, items: [textItem("v22")])
        fixture.backend.simulateLateCallback(changeCount: 23, items: [textItem("v23")])
        XCTAssertEqual(fixture.collector.snapshots.map(\.changeCount), [21])
        XCTAssertEqual(fixture.service.stats().droppedCallbackCount, 1)

        // 重新订阅：重新注册后端回调并以当前后端计数（22）为新基线。
        let resubscriptionID = try trackedSubscribe(fixture)
        XCTAssertNotEqual(resubscriptionID, subscriptionID)
        XCTAssertEqual(fixture.backend.registerCallCount, 2)
        fixture.backend.pushSnapshot(changeCount: 22, items: [textItem("v22")])
        XCTAssertEqual(fixture.collector.snapshots.count, 1, "新基线同计数过滤")
        fixture.backend.pushSnapshot(changeCount: 24, items: [textItem("v24")])
        XCTAssertEqual(fixture.collector.snapshots.map(\.changeCount), [21, 24])

        XCTAssertTrue(trackedUnsubscribe(fixture, subscriptionID: resubscriptionID))
        assertNoLeaks(fixture.counter)
    }

    func testOwnWritesNotifySubscribersWithNewSnapshot() throws {
        let fixture = makeFixture(initialChangeCount: 30)
        let subscriptionID = try trackedSubscribe(fixture)

        // 假后端写入后同步触发变化回调：订阅者应收到写入后的快照。
        try fixture.service.writeItems([textItem("刚写入")])
        XCTAssertEqual(fixture.collector.snapshots.map(\.changeCount), [31])
        XCTAssertEqual(fixture.collector.snapshots.first?.items, [textItem("刚写入")])
        XCTAssertEqual(fixture.service.stats().deliveredChangeCount, 1)

        // 服务不保留写入副本：读回来自后端，内容一致但不依赖订阅基线。
        XCTAssertEqual(try fixture.service.readSnapshot().items, [textItem("刚写入")])

        XCTAssertTrue(trackedUnsubscribe(fixture, subscriptionID: subscriptionID))
        assertNoLeaks(fixture.counter)
    }

    // MARK: 撤回与整体失效

    func testReadRevocationStopsReadsWritesAndCallbacks() throws {
        let fixture = makeFixture(initialChangeCount: 40)
        let subscriptionID = try trackedSubscribe(fixture)
        try fixture.service.writeItems([textItem("写入前")])
        XCTAssertEqual(fixture.collector.snapshots.count, 1)

        // 撤回 read：全部订阅整体失效并注销后端回调。
        fixture.provider.update(.denied, for: ClipboardCapability.read)
        XCTAssertTrue(fixture.service.isInvalidated)
        XCTAssertEqual(fixture.service.activeSubscriptionCount, 0)
        XCTAssertEqual(fixture.backend.unregisterCallCount, 1)

        let callsBefore = fixture.backend.totalCallCount
        assertThrowsKind(.invalidState) { _ = try fixture.service.readSnapshot() }
        assertThrowsKind(.invalidState) {
            try fixture.service.writeItems([textItem("x")])
        }
        assertThrowsKind(.invalidState) {
            _ = try fixture.service.subscribeToChanges { _ in }
        }
        XCTAssertEqual(fixture.backend.totalCallCount, callsBefore)

        // 迟到回调不投递：收集器 frozen、丢弃计数增加。
        fixture.backend.simulateLateCallback(changeCount: 99, items: [textItem("迟到")])
        XCTAssertEqual(fixture.collector.snapshots.first?.items, [textItem("写入前")])
        XCTAssertEqual(fixture.service.stats().droppedCallbackCount, 1)

        fixture.counter.release(.subscription, identifier: subscriptionID.uuidString)
        assertNoLeaks(fixture.counter)
    }

    func testWriteRevocationAlsoInvalidatesWholeService() throws {
        let fixture = makeFixture()
        let subscriptionID = try trackedSubscribe(fixture)

        fixture.provider.update(.restricted, for: ClipboardCapability.write)
        XCTAssertTrue(fixture.service.isInvalidated)
        XCTAssertEqual(fixture.service.activeSubscriptionCount, 0)

        assertThrowsKind(.invalidState) { _ = try fixture.service.readSnapshot() }
        assertThrowsKind(.invalidState) {
            try fixture.service.writeItems([textItem("x")])
        }
        XCTAssertEqual(fixture.backend.writeCallCount, 0)

        fixture.counter.release(.subscription, identifier: subscriptionID.uuidString)
        assertNoLeaks(fixture.counter)
    }

    func testInvalidateAllIsIdempotentAndReassemblyRestoresAccess() throws {
        let fixture = makeFixture(initialChangeCount: 50)
        let subscriptionID = try trackedSubscribe(fixture)
        fixture.backend.pushSnapshot(changeCount: 51, items: [textItem("v51")])
        XCTAssertEqual(fixture.collector.snapshots.count, 1)

        XCTAssertEqual(fixture.service.invalidateAll(), 1, "返回本次失效订阅数")
        XCTAssertTrue(fixture.service.isInvalidated)
        XCTAssertEqual(fixture.backend.unregisterCallCount, 1)
        XCTAssertEqual(fixture.service.invalidateAll(), 0, "重复失效幂等")
        XCTAssertEqual(fixture.backend.unregisterCallCount, 1, "不重复注销后端回调")

        let callsBefore = fixture.backend.totalCallCount
        assertThrowsKind(.invalidState) { _ = try fixture.service.readSnapshot() }
        assertThrowsKind(.invalidState) {
            try fixture.service.writeItems([textItem("x")])
        }
        assertThrowsKind(.invalidState) {
            _ = try fixture.service.subscribeToChanges { _ in }
        }
        XCTAssertEqual(fixture.backend.totalCallCount, callsBefore)

        fixture.backend.simulateLateCallback(changeCount: 52, items: [textItem("迟到")])
        XCTAssertEqual(fixture.collector.snapshots.count, 1, "失效后迟到回调不投递")
        XCTAssertEqual(fixture.service.stats().droppedCallbackCount, 1)
        fixture.counter.release(.subscription, identifier: subscriptionID.uuidString)

        // 重新装配新实例：同后端/适配器可再次读写与订阅。
        let reassembled = SystemClipboardAccessService(
            backend: fixture.backend,
            statusAdapter: fixture.statusAdapter,
            approvedCapabilities: [ClipboardCapability.read, ClipboardCapability.write]
        )
        XCTAssertFalse(reassembled.isInvalidated)
        try reassembled.writeItems([textItem("新装配")])
        XCTAssertEqual(try reassembled.readSnapshot().items, [textItem("新装配")])
        let newSubscription = try reassembled.subscribeToChanges { _ in }
        fixture.backend.pushSnapshot(changeCount: 60, items: [textItem("vx")])
        XCTAssertEqual(reassembled.invalidateAll(), 1)
        _ = newSubscription
        assertNoLeaks(fixture.counter)
    }

    // MARK: 兜底后端

    func testUnavailableBackendRejectsExplicitlyAfterGatesPass() throws {
        let provider = ClipboardFakePermissionProvider(initial: [
            ClipboardCapability.read: .granted,
            ClipboardCapability.write: .granted
        ])
        let statusAdapter = SystemPermissionStateAdapter(provider: provider)
        let service = SystemClipboardAccessService(
            statusAdapter: statusAdapter,
            approvedCapabilities: [ClipboardCapability.read, ClipboardCapability.write]
        )

        assertThrowsKind(.dependencyUnavailable) { _ = try service.readSnapshot() }
        assertThrowsKind(.dependencyUnavailable) {
            try service.writeItems([textItem("x")])
        }
        // 订阅基线读取失败显式拒绝，不留悬挂订阅。
        assertThrowsKind(.dependencyUnavailable) {
            _ = try service.subscribeToChanges { _ in }
        }
        XCTAssertEqual(service.activeSubscriptionCount, 0)
        XCTAssertFalse(service.stats().isObservingBackend)
        XCTAssertFalse(service.isInvalidated, "后端不可用不等于服务整体失效")
    }

    func testDeniedStatusWithUnavailableBackendYieldsPermissionDeniedFirst() throws {
        let provider = ClipboardFakePermissionProvider(initial: [
            ClipboardCapability.read: .denied,
            ClipboardCapability.write: .denied
        ])
        let statusAdapter = SystemPermissionStateAdapter(provider: provider)
        let service = SystemClipboardAccessService(
            statusAdapter: statusAdapter,
            approvedCapabilities: [ClipboardCapability.read, ClipboardCapability.write]
        )

        // 门禁在后端缝隙之前：拒绝类别为 permissionDenied，非后端不可用。
        assertThrowsKind(.permissionDenied) { _ = try service.readSnapshot() }
        assertThrowsKind(.permissionDenied) {
            try service.writeItems([textItem("x")])
        }
    }
}
