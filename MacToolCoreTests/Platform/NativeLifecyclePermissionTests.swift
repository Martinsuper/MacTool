//
// NativeLifecyclePermissionTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T27-01 权限状态适配与生命周期访问单元测试：
// - 权限状态可观测：granted / denied / notDetermined / restricted 与
//   供给方一致，状态变化更新缓存；
// - 订阅门禁：已获批且 granted 放行并签发唯一令牌、登记进作用域；
//   未获批或非 granted 一律拒绝且不签发、不登记；
// - 撤回失效：绑定能力离开 granted 后活跃令牌全部失效，后续订阅拒绝，
//   且只能重新装配适配器；
// - 热键记账：同键码 + 修饰键组合冲突拒绝、异组合放行、未授权拒绝；
// - 作用域关闭透传拒绝且无内部残留；invalidateAll 注销热键后端。
// 全部假供给 / 假作用域驱动，严禁真实 Task.sleep、真实系统授权与 AppKit。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import XCTest

// MARK: - 假供给

/// 内存权限状态供给：记录查询次数，支持同步推送变化。
final class FakePermissionStatusProvider: PermissionStatusProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [CapabilityID: LifecyclePermissionStatus]
    private var observers: [(id: UUID, handler: @Sendable (PermissionStatusSnapshot) -> Void)] = []
    private var queryCount = 0

    init(initial: [CapabilityID: LifecyclePermissionStatus] = [:]) {
        self.statuses = initial
    }

    /// 已发生的状态查询次数。
    var queriedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return queryCount
    }

    func currentStatus(for capabilityID: CapabilityID) -> LifecyclePermissionStatus {
        lock.lock()
        defer { lock.unlock() }
        queryCount += 1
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

// MARK: - 假作用域

/// 作用域替身：跟踪令牌；关闭后按公开契约拒绝新增。
actor LifecycleScopeDouble: PluginScope {
    private(set) var tokens: [ScopeTrackedToken] = []
    private(set) var isClosed = false
    private(set) var closeCount = 0

    func track(token: ScopeTrackedToken) async throws {
        if isClosed {
            throw PluginError.invalidState("作用域已关闭，拒绝新增令牌")
        }
        tokens.append(token)
    }

    func spawn(operation: @Sendable () async throws -> Void) async throws {
        if isClosed {
            throw PluginError.invalidState("作用域已关闭，拒绝新增任务")
        }
        try await operation()
    }

    func close() async {
        if !isClosed {
            isClosed = true
            closeCount += 1
        }
    }
}

// MARK: - 假热键后端

/// 热键登记缝隙假实现：记录注册/注销，可注入失败。
final class RecordingHotkeyBackend: HotkeyRegistrationBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var registrations: [DynamicHotkeyBinding] = []
    private var unregisteredHandles: [String] = []
    private var nextHandle = 0
    private var failure: PluginError?

    /// 已登记热键数量。
    var registrationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return registrations.count
    }

    /// 已注销句柄数量。
    var unregisteredCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return unregisteredHandles.count
    }

    /// 注入后端失败。
    func fail(with error: PluginError?) {
        lock.lock()
        failure = error
        lock.unlock()
    }

    func registerHotkey(_ binding: DynamicHotkeyBinding) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw failure }
        nextHandle += 1
        let handle = "hotkey-\(nextHandle)"
        registrations.append(binding)
        return handle
    }

    func unregisterHotkey(handle: String) {
        lock.lock()
        unregisteredHandles.append(handle)
        lock.unlock()
    }
}

// MARK: - 测试

final class NativeLifecyclePermissionTests: XCTestCase {
    // MARK: 夹具

    private struct Fixture {
        let capability: CapabilityID
        let provider: FakePermissionStatusProvider
        let statusAdapter: SystemPermissionStateAdapter
        let backend: RecordingHotkeyBackend
        let factory: NativeLifecycleAccessFactory
        let scope: LifecycleScopeDouble
        let access: NativeLifecycleAccessAdapter
    }

    private func makeCapability(_ raw: String = "input.listen") throws -> CapabilityID {
        try CapabilityID(raw)
    }

    private func makeFixture(
        capability: CapabilityID,
        status: LifecyclePermissionStatus = .granted,
        approved: Set<CapabilityID>? = nil
    ) -> Fixture {
        let provider = FakePermissionStatusProvider(initial: [capability: status])
        let statusAdapter = SystemPermissionStateAdapter(provider: provider)
        let backend = RecordingHotkeyBackend()
        let factory = NativeLifecycleAccessFactory(
            statusAdapter: statusAdapter,
            approvedCapabilities: approved ?? [capability],
            hotkeyBackend: backend
        )
        let scope = LifecycleScopeDouble()
        let access = factory.makeAccess(scope: scope, boundCapability: capability)
        return Fixture(
            capability: capability,
            provider: provider,
            statusAdapter: statusAdapter,
            backend: backend,
            factory: factory,
            scope: scope,
            access: access
        )
    }

    private func descriptor(
        for capability: CapabilityID,
        kind: LifecycleSubscriptionKind = .clipboardChange,
        purpose: String = "监听剪贴板变化"
    ) throws -> LifecycleSubscriptionDescriptor {
        try LifecycleSubscriptionDescriptor(
            kind: kind, capabilityID: capability, purpose: purpose
        )
    }

    private func hotkey(
        keyCode: Int64, modifiers: HotkeyModifiers, purpose: String = "动态快捷键"
    ) throws -> DynamicHotkeyBinding {
        try DynamicHotkeyBinding(
            keyCode: keyCode, modifiers: modifiers, purpose: purpose
        )
    }

    // MARK: 状态可观测

    func testPermissionStatusMatchesProviderForEveryState() async throws {
        for status in LifecyclePermissionStatus.allCases {
            let capability = try makeCapability()
            let fixture = makeFixture(capability: capability, status: status)

            let snapshot = await fixture.access.permissionStatus()
            XCTAssertEqual(snapshot.capabilityID, capability)
            XCTAssertEqual(snapshot.status, status, "\(status) 应与供给方一致")

            let cached = fixture.statusAdapter.cachedSnapshot(for: capability)
            XCTAssertEqual(cached, snapshot, "适配器查询应与 permissionStatus 一致")
        }
    }

    func testPermissionStatusChangeUpdatesCacheAndObservers() async throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability, status: .granted)

        let received = LockedSnapshots()
        let observation = fixture.statusAdapter.addObserver { snapshot in
            received.append(snapshot)
        }
        defer { observation.cancel() }

        XCTAssertEqual(fixture.statusAdapter.cachedSnapshots().count, 1)

        fixture.provider.update(.restricted, for: capability)

        XCTAssertEqual(received.all, [
            PermissionStatusSnapshot(capabilityID: capability, status: .restricted)
        ])
        let snapshot = await fixture.access.permissionStatus()
        XCTAssertEqual(snapshot.status, .restricted)
        XCTAssertEqual(
            fixture.statusAdapter.cachedSnapshots(),
            [PermissionStatusSnapshot(capabilityID: capability, status: .restricted)]
        )
    }

    // MARK: 订阅门禁

    func testSubscribeSignsUniqueTokensAndTracksScope() async throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        let descriptor = try descriptor(for: capability)

        var tokens: [LifecycleToken] = []
        for _ in 0..<5 {
            tokens.append(try await fixture.access.subscribe(descriptor: descriptor))
        }

        XCTAssertEqual(Set(tokens.map(\.rawValue)).count, 5, "令牌必须唯一")
        XCTAssertEqual(fixture.access.activeTokenCount, 5)
        for token in tokens {
            XCTAssertTrue(fixture.access.isTokenActive(token))
        }

        let tracked = await fixture.scope.tokens
        XCTAssertEqual(tracked.count, 5)
        XCTAssertTrue(tracked.allSatisfy { $0.kind == .listener })
        XCTAssertEqual(
            Set(tracked.map(\.identifier)), Set(tokens.map(\.rawValue))
        )
    }

    func testSubscribeRejectsUnapprovedCapability() async throws {
        let capability = try makeCapability("input.listen")
        let other = try makeCapability("screen.capture")
        let fixture = makeFixture(capability: capability, approved: [capability])
        fixture.provider.update(.granted, for: other)

        do {
            _ = try await fixture.access.subscribe(descriptor: try descriptor(for: other))
            XCTFail("未获批能力必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied)
        }

        XCTAssertEqual(fixture.access.activeTokenCount, 0)
        let tracked = await fixture.scope.tokens
        XCTAssertTrue(tracked.isEmpty, "拒绝时不得登记作用域令牌")
    }

    func testSubscribeAllowsOtherApprovedCapabilityAndScopesItsRevocation() async throws {
        let bound = try makeCapability("input.listen")
        let other = try makeCapability("clipboard.read")
        let fixture = makeFixture(capability: bound, approved: [bound, other])
        fixture.provider.update(.granted, for: other)

        let otherToken = try await fixture.access.subscribe(
            descriptor: try descriptor(for: other)
        )
        let boundToken = try await fixture.access.subscribe(
            descriptor: try descriptor(for: bound)
        )
        XCTAssertEqual(fixture.access.activeTokenCount, 2)

        // 非绑定能力撤回：只失效其监听令牌，适配器仍可继续工作。
        fixture.provider.update(.denied, for: other)
        XCTAssertFalse(fixture.access.isTokenActive(otherToken))
        XCTAssertTrue(fixture.access.isTokenActive(boundToken))
        XCTAssertFalse(fixture.access.isInvalidated)
        XCTAssertEqual(fixture.access.activeTokenCount, 1)

        // 绑定能力撤回：全部活跃令牌失效。
        fixture.provider.update(.denied, for: bound)
        XCTAssertTrue(fixture.access.isInvalidated)
        XCTAssertEqual(fixture.access.activeTokenCount, 0)
    }

    func testSubscribeRejectsEveryNonGrantedStatus() async throws {
        for status in [
            LifecyclePermissionStatus.denied, .notDetermined, .restricted
        ] {
            let capability = try makeCapability()
            let fixture = makeFixture(capability: capability, status: status)

            do {
                _ = try await fixture.access.subscribe(
                    descriptor: try descriptor(for: capability)
                )
                XCTFail("状态 \(status) 必须拒绝订阅")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .permissionDenied)
            }

            XCTAssertEqual(fixture.access.activeTokenCount, 0)
            XCTAssertTrue(fixture.access.activeTokens().isEmpty)
            let tracked = await fixture.scope.tokens
            XCTAssertTrue(tracked.isEmpty, "状态 \(status) 拒绝时不得登记")
        }
    }

    // MARK: 撤回失效

    func testRevocationInvalidatesActiveTokensAndBlocksFurtherSubscriptions() async throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        let descriptor = try descriptor(for: capability)

        let first = try await fixture.access.subscribe(descriptor: descriptor)
        let second = try await fixture.access.subscribe(descriptor: descriptor)
        XCTAssertEqual(fixture.access.activeTokenCount, 2)

        fixture.provider.update(.denied, for: capability)

        XCTAssertTrue(fixture.access.isInvalidated)
        XCTAssertEqual(fixture.access.activeTokenCount, 0)
        XCTAssertFalse(fixture.access.isTokenActive(first))
        XCTAssertFalse(fixture.access.isTokenActive(second))

        do {
            _ = try await fixture.access.subscribe(descriptor: descriptor)
            XCTFail("失效后必须拒绝新增订阅")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        // 重新授予也不能复用旧适配器，必须重新装配。
        fixture.provider.update(.granted, for: capability)
        do {
            _ = try await fixture.access.subscribe(descriptor: descriptor)
            XCTFail("旧适配器失效后不得复活")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
    }

    // MARK: 热键记账

    func testHotkeyConflictAccountingAndDistinctCombinations() async throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)

        let first = try await fixture.access.registerHotkey(
            binding: try hotkey(keyCode: 0, modifiers: [.command, .shift])
        )
        XCTAssertTrue(fixture.access.isTokenActive(first))
        XCTAssertEqual(fixture.backend.registrationCount, 1)

        let tracked = await fixture.scope.tokens
        XCTAssertEqual(tracked.count, 1)
        XCTAssertEqual(tracked.first?.kind, .hotkey)
        XCTAssertEqual(tracked.first?.identifier, first.rawValue)

        // 同键码 + 同修饰键组合：拒绝，不新增令牌或后端登记。
        do {
            _ = try await fixture.access.registerHotkey(
                binding: try hotkey(
                    keyCode: 0, modifiers: [.command, .shift], purpose: "重复组合"
                )
            )
            XCTFail("同组合必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.access.activeTokenCount, 1)
        XCTAssertEqual(fixture.backend.registrationCount, 1)

        // 不同键码：放行。
        _ = try await fixture.access.registerHotkey(
            binding: try hotkey(keyCode: 1, modifiers: [.command, .shift])
        )
        // 同键码、不同修饰键：放行。
        _ = try await fixture.access.registerHotkey(
            binding: try hotkey(keyCode: 0, modifiers: [.command])
        )
        XCTAssertEqual(fixture.access.activeTokenCount, 3)
        XCTAssertEqual(fixture.backend.registrationCount, 3)
    }

    func testHotkeyRequiresApprovedAndGrantedCapability() async throws {
        let capability = try makeCapability()
        let binding = try hotkey(keyCode: 2, modifiers: [.option])

        let denied = makeFixture(capability: capability, status: .denied)
        do {
            _ = try await denied.access.registerHotkey(binding: binding)
            XCTFail("未授权时不得注册热键")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied)
        }
        XCTAssertEqual(denied.backend.registrationCount, 0)

        let unapproved = makeFixture(
            capability: capability,
            approved: [try makeCapability("screen.capture")]
        )
        do {
            _ = try await unapproved.access.registerHotkey(binding: binding)
            XCTFail("未获批时不得注册热键")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied)
        }
        XCTAssertEqual(unapproved.backend.registrationCount, 0)
        let tracked = await unapproved.scope.tokens
        XCTAssertTrue(tracked.isEmpty)
    }

    func testHotkeyBackendFailureDoesNotLeakState() async throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        fixture.backend.fail(with: PluginError.dependencyUnavailable("系统热键忙"))

        do {
            _ = try await fixture.access.registerHotkey(
                binding: try hotkey(keyCode: 3, modifiers: [.control])
            )
            XCTFail("后端失败必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }

        XCTAssertEqual(fixture.access.activeTokenCount, 0)
        let tracked = await fixture.scope.tokens
        XCTAssertTrue(tracked.isEmpty)

        // 失败后同组合仍可重试（未被占用）。
        fixture.backend.fail(with: nil)
        _ = try await fixture.access.registerHotkey(
            binding: try hotkey(keyCode: 3, modifiers: [.control])
        )
        XCTAssertEqual(fixture.access.activeTokenCount, 1)
    }

    // MARK: 作用域关闭与宿主回收

    func testClosedScopeRejectsWithoutResidualRegistration() async throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)
        await fixture.scope.close()

        do {
            _ = try await fixture.access.subscribe(
                descriptor: try descriptor(for: capability)
            )
            XCTFail("作用域关闭后必须拒绝订阅")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.access.activeTokenCount, 0)
        var tracked = await fixture.scope.tokens
        XCTAssertTrue(tracked.isEmpty, "关闭后不得留下内部登记")

        do {
            _ = try await fixture.access.registerHotkey(
                binding: try hotkey(keyCode: 4, modifiers: [.shift])
            )
            XCTFail("作用域关闭后必须拒绝热键")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.access.activeTokenCount, 0)
        XCTAssertEqual(fixture.backend.registrationCount, 1)
        XCTAssertEqual(
            fixture.backend.unregisteredCount, 1,
            "作用域登记失败时应注销后端热键"
        )
        tracked = await fixture.scope.tokens
        XCTAssertTrue(tracked.isEmpty)
    }

    func testInvalidateAllReleasesTokensHotkeysAndRejectsFurtherWork() async throws {
        let capability = try makeCapability()
        let fixture = makeFixture(capability: capability)

        _ = try await fixture.access.subscribe(
            descriptor: try descriptor(for: capability)
        )
        _ = try await fixture.access.registerHotkey(
            binding: try hotkey(keyCode: 5, modifiers: [.function])
        )
        XCTAssertEqual(fixture.access.activeTokenCount, 2)

        let invalidatedCount = fixture.access.invalidateAll()
        XCTAssertEqual(invalidatedCount, 2)
        XCTAssertTrue(fixture.access.isInvalidated)
        XCTAssertEqual(fixture.access.activeTokenCount, 0)
        XCTAssertEqual(fixture.backend.unregisteredCount, 1)

        // 幂等：再次回收不重复注销。
        XCTAssertEqual(fixture.access.invalidateAll(), 0)
        XCTAssertEqual(fixture.backend.unregisteredCount, 1)

        do {
            _ = try await fixture.access.subscribe(
                descriptor: try descriptor(for: capability)
            )
            XCTFail("回收后必须拒绝订阅")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        do {
            _ = try await fixture.access.registerHotkey(
                binding: try hotkey(keyCode: 6, modifiers: [.command])
            )
            XCTFail("回收后必须拒绝热键")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
    }
}

// MARK: - 线程安全收集器

/// 回调快照收集器（测试线程安全）。
final class LockedSnapshots: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PermissionStatusSnapshot] = []

    var all: [PermissionStatusSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ snapshot: PermissionStatusSnapshot) {
        lock.lock()
        storage.append(snapshot)
        lock.unlock()
    }
}
