//
// InputTapDeliveryTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T27-03 输入 Tap 与事件投递单元测试：
// - 权限门禁：未获批/非 granted 状态订阅拒绝且事件源不启动；
// - 首订阅启动、引用归零停止、服务停止后启停次数准确，迟到事件丢弃；
// - 合成事件过滤且计数增加，真实事件按序投递并保留元数据；
// - 订阅者回调抛错不影响其他订阅者与事件源存活，错误结构化记录；
// - invalidateAll 后投递为零、迟到事件不投递、再订阅拒绝；
// - 重复/退役令牌拒绝、后端启动失败不残留、逐能力撤回失效；
// - 结尾资源计数归零。
// 全部经假事件源手动推送与 VirtualClock 时间戳驱动，
// 不使用真实睡眠等待，不触碰真实系统事件与界面框架。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import XCTest

// MARK: - 假权限供给

/// 内存权限状态供给：记录查询，支持同步推送状态变化（模拟撤回/授予）。
private final class InputTapFakePermissionProvider: PermissionStatusProvider, @unchecked Sendable {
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

// MARK: - 假事件源

/// 假输入事件源：手动推送事件；停止后保留回调以模拟在途迟到事件
/// 竞态（服务层必须自行丢弃，不得投递）。
private final class InputTapFakeEventSource: InputTapEventSourceBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (InputTapEvent) -> Void)?
    private var listening = false
    private var attempts = 0
    private var starts = 0
    private var stops = 0
    private var failure: PluginError?

    /// 启动尝试次数（含失败）。
    var startAttemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return attempts
    }

    /// 成功启动次数。
    var successfulStartCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return starts
    }

    /// 停止次数。
    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stops
    }

    /// 是否处于监听状态。
    var isListening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return listening
    }

    /// 注入/清除启动失败。
    func failStarts(with error: PluginError?) {
        lock.lock()
        failure = error
        lock.unlock()
    }

    func startListening(handler: @escaping @Sendable (InputTapEvent) -> Void) throws {
        lock.lock()
        attempts += 1
        if let failure {
            lock.unlock()
            throw failure
        }
        starts += 1
        self.handler = handler
        listening = true
        lock.unlock()
    }

    func stopListening() {
        lock.lock()
        stops += 1
        listening = false
        // 保留 handler 不清除：用于模拟停止后的在途迟到回调。
        lock.unlock()
    }

    /// 手动推送一个事件（监听中或停止后均可，用于迟到事件场景）。
    func push(_ event: InputTapEvent) {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        handler?(event)
    }
}

// MARK: - 事件收集器与虚拟时钟适配

/// 线程安全事件收集器（测试线程安全）。
private final class InputTapEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [InputTapEvent] = []

    var events: [InputTapEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ event: InputTapEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }
}

/// VirtualClock 适配为 DiagnosticsClock（单调毫秒约定）。
private struct InputTapVirtualDiagnosticsClock: DiagnosticsClock {
    let clock: VirtualClock

    func nowMilliseconds() -> Int64 {
        clock.currentMilliseconds
    }
}

// MARK: - 测试

final class InputTapDeliveryTests: XCTestCase {
    // MARK: 夹具

    private struct Fixture {
        let provider: InputTapFakePermissionProvider
        let statusAdapter: SystemPermissionStateAdapter
        let backend: InputTapFakeEventSource
        let virtualClock: VirtualClock
        let service: InputTapDeliveryService
        let counter: ResourceCounter
    }

    private func makeFixture(
        statuses: [CapabilityID: LifecyclePermissionStatus],
        approved: Set<CapabilityID>
    ) -> Fixture {
        let provider = InputTapFakePermissionProvider(initial: statuses)
        let statusAdapter = SystemPermissionStateAdapter(provider: provider)
        let backend = InputTapFakeEventSource()
        let virtualClock = VirtualClock(startingAtMilliseconds: 0)
        let service = InputTapDeliveryService(
            backend: backend,
            statusAdapter: statusAdapter,
            approvedCapabilities: approved,
            clock: InputTapVirtualDiagnosticsClock(clock: virtualClock)
        )
        return Fixture(
            provider: provider,
            statusAdapter: statusAdapter,
            backend: backend,
            virtualClock: virtualClock,
            service: service,
            counter: ResourceCounter()
        )
    }

    private func makeFixture(
        capability: CapabilityID,
        status: LifecyclePermissionStatus = .granted,
        approved: Set<CapabilityID>? = nil
    ) -> Fixture {
        makeFixture(statuses: [capability: status], approved: approved ?? [capability])
    }

    private func makeCapability(_ raw: String = "input.listen") throws -> CapabilityID {
        try CapabilityID(raw)
    }

    private func makeToken(_ raw: String) throws -> LifecycleToken {
        try LifecycleToken(raw)
    }

    private func descriptor(
        for capability: CapabilityID,
        kind: LifecycleSubscriptionKind = .inputTap
    ) throws -> LifecycleSubscriptionDescriptor {
        try LifecycleSubscriptionDescriptor(
            kind: kind, capabilityID: capability, purpose: "输入 Tap 监听"
        )
    }

    /// 以夹具虚拟时钟当前时刻戳记事件（绝不读取真实时钟）。
    private func makeEvent(
        _ fixture: Fixture,
        kind: InputTapEventKind,
        keyCode: Int64? = nil,
        modifiers: HotkeyModifiers = [],
        isSynthetic: Bool = false
    ) -> InputTapEvent {
        InputTapEvent(
            kind: kind,
            keyCode: keyCode,
            modifiers: modifiers,
            timestampMilliseconds: fixture.virtualClock.currentMilliseconds,
            isSynthetic: isSynthetic
        )
    }

    // MARK: 权限门禁

    func testSubscribeRejectsUnapprovedCapabilityWithoutStartingSource() throws {
        let capability = try makeCapability("input.listen")
        let other = try makeCapability("screen.capture")
        let fixture = makeFixture(
            statuses: [capability: .granted, other: .granted],
            approved: [capability]
        )

        do {
            try fixture.service.subscribe(
                descriptor: try descriptor(for: other),
                token: try makeToken("tap-token-unapproved")
            ) { _ in }
            XCTFail("未获批能力必须拒绝订阅")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied)
        }

        XCTAssertEqual(fixture.backend.startAttemptCount, 0, "拒绝时事件源不得启动")
        XCTAssertEqual(fixture.service.stats().activeSubscriptionCount, 0)
        XCTAssertFalse(fixture.service.stats().isRunning)
    }

    func testSubscribeRejectsEveryNonGrantedStatusWithoutStartingSource() throws {
        for status in [
            LifecyclePermissionStatus.denied, .notDetermined, .restricted
        ] {
            let capability = try makeCapability()
            let fixture = makeFixture(capability: capability, status: status)

            do {
                try fixture.service.subscribe(
                    descriptor: try descriptor(for: capability),
                    token: try makeToken("tap-token-denied")
                ) { _ in }
                XCTFail("状态 \(status) 必须拒绝订阅")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .permissionDenied)
            }

            XCTAssertEqual(fixture.backend.startAttemptCount, 0, "状态 \(status) 不得启动事件源")
            XCTAssertEqual(fixture.service.stats().activeSubscriptionCount, 0)
        }
    }

    func testSubscribeRejectsWrongDescriptorKindWithoutStartingSource() throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)

        do {
            try fixture.service.subscribe(
                descriptor: try descriptor(for: capability, kind: .clipboardChange),
                token: try makeToken("tap-token-kind")
            ) { _ in }
            XCTFail("非 inputTap 描述符必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        XCTAssertEqual(fixture.backend.startAttemptCount, 0)
        XCTAssertEqual(fixture.service.stats().activeSubscriptionCount, 0)
    }

    // MARK: 生命周期引用计数

    func testFirstSubscriptionStartsAndLastUnsubscribeStopsSource() throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        let first = InputTapEventCollector()
        let second = InputTapEventCollector()
        let tokenA = try makeToken("tap-token-a")
        let tokenB = try makeToken("tap-token-b")

        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: tokenA
        ) { event in first.append(event) }
        XCTAssertEqual(fixture.backend.successfulStartCount, 1, "首个订阅应启动事件源")
        XCTAssertEqual(fixture.backend.stopCount, 0)

        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: tokenB
        ) { event in second.append(event) }
        XCTAssertEqual(fixture.backend.startAttemptCount, 1, "第二个订阅不得重复启动")
        XCTAssertEqual(fixture.service.stats().activeSubscriptionCount, 2)

        XCTAssertTrue(fixture.service.unsubscribe(token: tokenA))
        XCTAssertEqual(fixture.backend.stopCount, 0, "尚有订阅时不得停止")
        XCTAssertTrue(fixture.service.stats().isRunning)
        XCTAssertFalse(fixture.service.isTokenActive(tokenA))

        fixture.virtualClock.advance(toMilliseconds: 100)
        let event1 = makeEvent(fixture, kind: .keyDown, keyCode: 36)
        fixture.backend.push(event1)
        XCTAssertTrue(first.events.isEmpty, "已释放订阅不得再收到事件")
        XCTAssertEqual(second.events, [event1])
        XCTAssertEqual(fixture.service.stats().deliveredEventCount, 1)

        XCTAssertTrue(fixture.service.unsubscribe(token: tokenB))
        XCTAssertEqual(fixture.backend.stopCount, 1, "最后一个订阅释放应停止事件源")
        XCTAssertFalse(fixture.service.stats().isRunning)
        XCTAssertFalse(fixture.backend.isListening)

        // 重复释放无副作用：返回 false 且不重复停止。
        XCTAssertFalse(fixture.service.unsubscribe(token: tokenB))
        XCTAssertEqual(fixture.backend.stopCount, 1)

        // 停止后迟到事件不再投递，只计丢弃。
        fixture.backend.push(makeEvent(fixture, kind: .keyDown, keyCode: 37))
        XCTAssertEqual(second.events, [event1])
        XCTAssertEqual(fixture.service.stats().droppedAfterStopCount, 1)
        XCTAssertEqual(fixture.service.stats().deliveredEventCount, 1)

        // 服务未整体失效：新订阅可重新启动事件源。
        let third = InputTapEventCollector()
        let tokenC = try makeToken("tap-token-c")
        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: tokenC
        ) { event in third.append(event) }
        XCTAssertEqual(fixture.backend.successfulStartCount, 2)
        fixture.backend.push(makeEvent(fixture, kind: .scrollWheel))
        XCTAssertEqual(third.events.count, 1)

        XCTAssertTrue(fixture.service.unsubscribe(token: tokenC))
        XCTAssertEqual(fixture.backend.stopCount, 2)
    }

    // MARK: 合成事件过滤与顺序投递

    func testSyntheticEventsFilteredAndRealEventsDeliveredInOrder() throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        let collector = InputTapEventCollector()

        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability),
            token: try makeToken("tap-token-order")
        ) { event in collector.append(event) }

        fixture.virtualClock.advance(toMilliseconds: 100)
        fixture.backend.push(
            makeEvent(fixture, kind: .keyDown, keyCode: 36, isSynthetic: true)
        )

        fixture.virtualClock.advance(toMilliseconds: 110)
        let realKey = makeEvent(
            fixture, kind: .keyDown, keyCode: 36, modifiers: [.command, .shift]
        )
        fixture.backend.push(realKey)

        fixture.virtualClock.advance(toMilliseconds: 120)
        let realScroll = makeEvent(fixture, kind: .scrollWheel)
        fixture.backend.push(realScroll)

        fixture.virtualClock.advance(toMilliseconds: 130)
        fixture.backend.push(makeEvent(fixture, kind: .mouseDown, isSynthetic: true))

        XCTAssertEqual(collector.events, [realKey, realScroll], "真实事件须按到达序投递")

        // 元数据透传：种类、键码、修饰键、时钟时间戳与合成标记。
        let first = collector.events[0]
        XCTAssertEqual(first.kind, .keyDown)
        XCTAssertEqual(first.keyCode, 36)
        XCTAssertEqual(first.modifiers, [.command, .shift])
        XCTAssertEqual(first.timestampMilliseconds, 110)
        XCTAssertFalse(first.isSynthetic)
        XCTAssertNil(collector.events[1].keyCode)

        let stats = fixture.service.stats()
        XCTAssertEqual(stats.deliveredEventCount, 2)
        XCTAssertEqual(stats.filteredSyntheticCount, 2, "合成事件只过滤不投递")
        XCTAssertEqual(stats.droppedAfterStopCount, 0)
        XCTAssertEqual(stats.subscriberErrorCount, 0)
    }

    // MARK: 回调抛错隔离

    func testThrowingSubscriberDoesNotAffectOthersOrSource() throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        let collector = InputTapEventCollector()
        let badToken = try makeToken("tap-token-throwing")
        let goodToken = try makeToken("tap-token-good")

        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: badToken
        ) { _ in
            throw PluginError.businessFailure("订阅者回调失败")
        }
        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: goodToken
        ) { event in collector.append(event) }

        fixture.virtualClock.advance(toMilliseconds: 200)
        let event1 = makeEvent(fixture, kind: .keyUp, keyCode: 53)
        fixture.backend.push(event1)

        fixture.virtualClock.advance(toMilliseconds: 210)
        let event2 = makeEvent(fixture, kind: .mouseMoved)
        fixture.backend.push(event2)

        XCTAssertEqual(collector.events, [event1, event2], "抛错订阅者不得影响其他订阅者")

        let stats = fixture.service.stats()
        XCTAssertEqual(stats.deliveredEventCount, 2)
        XCTAssertEqual(stats.subscriberErrorCount, 2)
        XCTAssertTrue(stats.isRunning, "回调抛错不得终止事件源")
        XCTAssertEqual(fixture.backend.stopCount, 0)
        XCTAssertTrue(fixture.backend.isListening)

        let records = fixture.service.subscriberErrorRecords()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0].token, badToken)
        XCTAssertEqual(records[0].eventKind, .keyUp)
        XCTAssertEqual(records[0].eventTimestampMilliseconds, 200)
        XCTAssertEqual(records[0].errorKind, "businessFailure")
        XCTAssertEqual(records[0].recordedAtMilliseconds, 200)
        XCTAssertEqual(records[1].eventKind, .mouseMoved)
        XCTAssertEqual(records[1].recordedAtMilliseconds, 210)

        // 事件源仍存活：后续事件继续投递给正常订阅者。
        fixture.backend.push(makeEvent(fixture, kind: .scrollWheel))
        XCTAssertEqual(collector.events.count, 3)
        XCTAssertEqual(fixture.service.stats().subscriberErrorCount, 3)
    }

    // MARK: 令牌纪律

    func testDuplicateAndRetiredTokensRejected() throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        let token = try makeToken("tap-token-dup")

        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: token
        ) { _ in }
        XCTAssertEqual(fixture.backend.successfulStartCount, 1)

        do {
            try fixture.service.subscribe(
                descriptor: try descriptor(for: capability), token: token
            ) { _ in }
            XCTFail("重复订阅同令牌必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.backend.startAttemptCount, 1)
        XCTAssertEqual(fixture.service.stats().activeSubscriptionCount, 1)

        XCTAssertTrue(fixture.service.unsubscribe(token: token))
        XCTAssertEqual(fixture.backend.stopCount, 1)

        do {
            try fixture.service.subscribe(
                descriptor: try descriptor(for: capability), token: token
            ) { _ in }
            XCTFail("已释放的退役令牌必须拒绝复用")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.backend.startAttemptCount, 1, "退役令牌不得重启事件源")
        XCTAssertEqual(fixture.service.stats().activeSubscriptionCount, 0)

        // 新令牌可正常订阅。
        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability),
            token: try makeToken("tap-token-fresh")
        ) { _ in }
        XCTAssertEqual(fixture.backend.successfulStartCount, 2)
    }

    func testBackendStartFailureLeavesNoSubscriptionAndTokenReusable() throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        let collector = InputTapEventCollector()
        let token = try makeToken("tap-token-retry")
        fixture.backend.failStarts(
            with: PluginError.dependencyUnavailable("假事件源启动失败")
        )

        do {
            try fixture.service.subscribe(
                descriptor: try descriptor(for: capability), token: token
            ) { event in collector.append(event) }
            XCTFail("后端启动失败必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }

        XCTAssertEqual(fixture.backend.startAttemptCount, 1)
        XCTAssertEqual(fixture.backend.successfulStartCount, 0)
        XCTAssertEqual(fixture.service.stats().activeSubscriptionCount, 0)
        XCTAssertFalse(fixture.service.stats().isRunning)

        // 令牌未退役：修正后端后同令牌重试成功。
        fixture.backend.failStarts(with: nil)
        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: token
        ) { event in collector.append(event) }
        XCTAssertEqual(fixture.backend.successfulStartCount, 1)

        fixture.backend.push(makeEvent(fixture, kind: .keyDown, keyCode: 0))
        XCTAssertEqual(collector.events.count, 1)

        XCTAssertTrue(fixture.service.unsubscribe(token: token))
        XCTAssertEqual(fixture.backend.stopCount, 1)
    }

    // MARK: 整体失效

    func testInvalidateAllStopsDeliveryAndRejectsResubscription() throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        let collectorA = InputTapEventCollector()
        let collectorB = InputTapEventCollector()
        let tokenA = try makeToken("tap-token-inv-a")
        let tokenB = try makeToken("tap-token-inv-b")

        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: tokenA
        ) { event in collectorA.append(event) }
        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: tokenB
        ) { event in collectorB.append(event) }

        fixture.backend.push(makeEvent(fixture, kind: .keyDown, keyCode: 36))
        XCTAssertEqual(collectorA.events.count, 1)
        XCTAssertEqual(collectorB.events.count, 1)

        let invalidatedCount = fixture.service.invalidateAll()
        XCTAssertEqual(invalidatedCount, 2)
        XCTAssertTrue(fixture.service.isInvalidated)
        XCTAssertEqual(fixture.service.stats().activeSubscriptionCount, 0)
        XCTAssertFalse(fixture.service.isTokenActive(tokenA))
        XCTAssertFalse(fixture.service.isTokenActive(tokenB))
        XCTAssertEqual(fixture.backend.stopCount, 1, "整体失效应停止事件源一次")
        XCTAssertFalse(fixture.backend.isListening)

        // 停止后迟到事件（真实与合成）均不再投递：先按停止丢弃计数。
        fixture.backend.push(makeEvent(fixture, kind: .keyDown, keyCode: 37))
        fixture.backend.push(makeEvent(fixture, kind: .keyDown, keyCode: 38, isSynthetic: true))
        XCTAssertEqual(collectorA.events.count, 1)
        XCTAssertEqual(collectorB.events.count, 1)
        let stats = fixture.service.stats()
        XCTAssertEqual(stats.deliveredEventCount, 1, "失效后投递数不得再增长")
        XCTAssertEqual(stats.droppedAfterStopCount, 2)
        XCTAssertEqual(stats.filteredSyntheticCount, 0)

        do {
            try fixture.service.subscribe(
                descriptor: try descriptor(for: capability),
                token: try makeToken("tap-token-after-inv")
            ) { _ in }
            XCTFail("整体失效后必须拒绝再订阅")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.backend.startAttemptCount, 1)

        // 幂等：再次失效返回 0 且不重复停止。
        XCTAssertEqual(fixture.service.invalidateAll(), 0)
        XCTAssertEqual(fixture.backend.stopCount, 1)
    }

    // MARK: 逐能力撤回

    func testPermissionRevocationDropsOnlyAffectedSubscriptions() throws {
        let capabilityA = try makeCapability("input.listen")
        let capabilityB = try makeCapability("input.scroll")
        let fixture = makeFixture(
            statuses: [capabilityA: .granted, capabilityB: .granted],
            approved: [capabilityA, capabilityB]
        )
        let collectorA = InputTapEventCollector()
        let collectorB = InputTapEventCollector()
        let tokenA = try makeToken("tap-token-revoke-a")
        let tokenB = try makeToken("tap-token-revoke-b")

        try fixture.service.subscribe(
            descriptor: try descriptor(for: capabilityA), token: tokenA
        ) { event in collectorA.append(event) }
        try fixture.service.subscribe(
            descriptor: try descriptor(for: capabilityB), token: tokenB
        ) { event in collectorB.append(event) }
        XCTAssertEqual(fixture.backend.successfulStartCount, 1)

        // A 能力撤回：仅 A 订阅失效，B 继续收事件、事件源不停。
        fixture.provider.update(.denied, for: capabilityA)
        XCTAssertFalse(fixture.service.isTokenActive(tokenA))
        XCTAssertTrue(fixture.service.isTokenActive(tokenB))
        XCTAssertEqual(fixture.backend.stopCount, 0)
        XCTAssertTrue(fixture.service.stats().isRunning)

        fixture.backend.push(makeEvent(fixture, kind: .scrollWheel))
        XCTAssertTrue(collectorA.events.isEmpty)
        XCTAssertEqual(collectorB.events.count, 1)

        // B 能力撤回：订阅归零，事件源停止。
        fixture.provider.update(.restricted, for: capabilityB)
        XCTAssertFalse(fixture.service.isTokenActive(tokenB))
        XCTAssertEqual(fixture.backend.stopCount, 1)
        XCTAssertFalse(fixture.service.stats().isRunning)
        XCTAssertFalse(fixture.service.isInvalidated, "逐能力撤回不得整体失效服务")

        fixture.backend.push(makeEvent(fixture, kind: .scrollWheel))
        XCTAssertEqual(collectorB.events.count, 1)
        XCTAssertEqual(fixture.service.stats().droppedAfterStopCount, 1)

        // 未恢复授权时新订阅仍以 permissionDenied 拒绝且不启动源。
        do {
            try fixture.service.subscribe(
                descriptor: try descriptor(for: capabilityA),
                token: try makeToken("tap-token-revoke-new")
            ) { _ in }
            XCTFail("撤回未恢复时必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied)
        }
        XCTAssertEqual(fixture.backend.startAttemptCount, 1)

        // 恢复授权后新令牌可重新订阅并重启事件源。
        fixture.provider.update(.granted, for: capabilityA)
        let collectorA2 = InputTapEventCollector()
        try fixture.service.subscribe(
            descriptor: try descriptor(for: capabilityA),
            token: try makeToken("tap-token-regrant")
        ) { event in collectorA2.append(event) }
        XCTAssertEqual(fixture.backend.successfulStartCount, 2)
        fixture.backend.push(makeEvent(fixture, kind: .keyDown, keyCode: 36))
        XCTAssertEqual(collectorA2.events.count, 1)
    }

    // MARK: 资源计数归零

    func testResourceCounterReturnsToZeroAfterUnsubscribeAndInvalidate() throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        let tokenA = try makeToken("tap-token-res-a")
        let tokenB = try makeToken("tap-token-res-b")

        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: tokenA
        ) { _ in }
        fixture.counter.acquire(.subscription, identifier: tokenA.rawValue)

        try fixture.service.subscribe(
            descriptor: try descriptor(for: capability), token: tokenB
        ) { _ in }
        fixture.counter.acquire(.subscription, identifier: tokenB.rawValue)
        XCTAssertEqual(fixture.counter.activeCount(.subscription), 2)

        XCTAssertTrue(fixture.service.unsubscribe(token: tokenA))
        XCTAssertTrue(
            fixture.counter.release(.subscription, identifier: tokenA.rawValue)
        )
        XCTAssertEqual(fixture.counter.activeCount(.subscription), 1)

        XCTAssertEqual(fixture.service.invalidateAll(), 1)
        XCTAssertTrue(
            fixture.counter.release(.subscription, identifier: tokenB.rawValue)
        )

        XCTAssertEqual(fixture.counter.totalActiveCount, 0)
        XCTAssertTrue(fixture.counter.inspectLeaks().isEmpty)
        try fixture.counter.assertNoLeaks()
    }
}
