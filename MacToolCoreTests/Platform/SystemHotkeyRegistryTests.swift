//
// SystemHotkeyRegistryTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T27-02 全局热键注册表单元测试（docs/plugin-implementation-tasks.md
// 第 4.1 节、docs/plugin-sdk-protocol.md 第 4 节）：
// - 跨所有者同组合冲突拒绝且后端零调用；同所有者重复登记明确拒绝；
// - 休眠登记不触达后端；休眠转动态成功后休眠项移除，转登记冲突
//   或后端失败时休眠表不变；
// - 按句柄注销幂等（后端精确注销一次）、按所有者批量释放后组合可
//   被他人重新登记；
// - 后端登记失败不残留占用、可重试；并发两路抢同一组合仅一路成功；
// - 全部经假后端驱动，TaskBarrier 确定性编排，严禁真实 Task.sleep、
//   真实系统热键注册与 AppKit；每用例结尾资源计数归零。
//

import Foundation
import PlatformServices
import PluginSDK
import XCTest

// MARK: - 假热键后端

/// 注册表缝隙假实现：记录尝试、成功登记与注销，可注入失败。
final class SystemHotkeyRegistryBackendDouble: HotkeyRegistrationBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var registeredBindings: [DynamicHotkeyBinding] = []
    private var unregisteredHandles: [String] = []
    private var registerCalls = 0
    private var nextHandle = 0
    private var failure: PluginError?

    /// 成功登记的热键数量。
    var registrationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return registeredBindings.count
    }

    /// 后端登记被调用次数（含失败尝试）。
    var registerCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return registerCalls
    }

    /// 后端注销被调用次数。
    var unregisteredCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return unregisteredHandles.count
    }

    /// 已成功登记的绑定快照（按登记顺序）。
    func registeredBindingsSnapshot() -> [DynamicHotkeyBinding] {
        lock.lock()
        defer { lock.unlock() }
        return registeredBindings
    }

    /// 已注销后端句柄快照（按注销顺序）。
    func unregisteredHandlesSnapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return unregisteredHandles
    }

    /// 注入后端失败（nil 恢复成功）。
    func fail(with error: PluginError?) {
        lock.lock()
        defer { lock.unlock() }
        failure = error
    }

    func registerHotkey(_ binding: DynamicHotkeyBinding) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        registerCalls += 1
        if let failure { throw failure }
        nextHandle += 1
        let handle = "hotkey-\(nextHandle)"
        registeredBindings.append(binding)
        return handle
    }

    func unregisterHotkey(handle: String) {
        lock.lock()
        defer { lock.unlock() }
        unregisteredHandles.append(handle)
    }
}

// MARK: - 测试

final class SystemHotkeyRegistryTests: XCTestCase {
    // MARK: 夹具与辅助

    private struct Fixture {
        let ownerA: PluginID
        let ownerB: PluginID
        let backend: SystemHotkeyRegistryBackendDouble
        let registry: HotkeyRegistry
        let counter: ResourceCounter
    }

    private func makeFixture() throws -> Fixture {
        let backend = SystemHotkeyRegistryBackendDouble()
        return Fixture(
            ownerA: try PluginID("com.example.alpha"),
            ownerB: try PluginID("com.example.beta"),
            backend: backend,
            registry: HotkeyRegistry(backend: backend),
            counter: ResourceCounter()
        )
    }

    private func binding(
        keyCode: Int64, modifiers: HotkeyModifiers, purpose: String = "测试热键"
    ) throws -> DynamicHotkeyBinding {
        try DynamicHotkeyBinding(
            keyCode: keyCode, modifiers: modifiers, purpose: purpose
        )
    }

    private func combination(
        keyCode: Int64, modifiers: HotkeyModifiers
    ) throws -> HotkeyCombination {
        try HotkeyCombination(keyCode: keyCode, modifiers: modifiers)
    }

    /// 动态登记并计入资源计数器。
    @discardableResult
    private func register(
        _ fixture: Fixture, owner: PluginID, binding: DynamicHotkeyBinding
    ) async throws -> HotkeyRegistrationHandle {
        let handle = try await fixture.registry.registerHotkey(
            owner: owner, binding: binding
        )
        fixture.counter.acquire(.hotkey, identifier: handle.rawValue)
        return handle
    }

    /// 休眠转登记并计入资源计数器。
    @discardableResult
    private func activateDormant(
        _ fixture: Fixture, owner: PluginID, combination: HotkeyCombination
    ) async throws -> HotkeyRegistrationHandle {
        let handle = try await fixture.registry.activateDormant(
            owner: owner, combination: combination
        )
        fixture.counter.acquire(.hotkey, identifier: handle.rawValue)
        return handle
    }

    /// 按句柄注销并核销资源计数器。
    @discardableResult
    private func unregister(
        _ fixture: Fixture, handle: HotkeyRegistrationHandle
    ) -> Bool {
        let released = fixture.registry.unregister(handle: handle)
        if released {
            fixture.counter.release(.hotkey, identifier: handle.rawValue)
        }
        return released
    }

    /// 按所有者批量释放并核销资源计数器。
    @discardableResult
    private func releaseAll(_ fixture: Fixture, owner: PluginID) -> Int {
        let handles = fixture.registry.registrations(for: owner).map(\.handle)
        let count = fixture.registry.releaseAll(for: owner)
        for handle in handles {
            fixture.counter.release(.hotkey, identifier: handle.rawValue)
        }
        return count
    }

    /// 结尾清理：两所有者动态登记与休眠全部释放，计数归零断言。
    private func finish(_ fixture: Fixture) throws {
        releaseAll(fixture, owner: fixture.ownerA)
        releaseAll(fixture, owner: fixture.ownerB)
        _ = fixture.registry.removeAllDormant(for: fixture.ownerA)
        _ = fixture.registry.removeAllDormant(for: fixture.ownerB)
        XCTAssertEqual(fixture.registry.activeCount, 0, "结尾活跃登记应归零")
        XCTAssertEqual(fixture.registry.dormantCount, 0, "结尾休眠绑定应归零")
        try fixture.counter.assertNoLeaks()
    }

    // MARK: 组合与句柄校验

    func testCombinationAndHandleValidation() throws {
        do {
            _ = try HotkeyCombination(keyCode: -1, modifiers: [.command])
            XCTFail("负数键码组合必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        do {
            _ = try HotkeyRegistrationHandle(rawValue: "")
            XCTFail("空句柄必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        let combo = try combination(keyCode: 0, modifiers: [.command, .shift])
        let derived = HotkeyCombination(
            binding: try binding(keyCode: 0, modifiers: [.shift, .command])
        )
        XCTAssertEqual(derived, combo, "修饰键书写顺序不影响组合相等性")
    }

    // MARK: 跨所有者冲突

    func testCrossOwnerSameCombinationConflictRejectedWithoutBackendCall() async throws {
        let fixture = try makeFixture()
        let combo = try combination(keyCode: 0, modifiers: [.command, .shift])
        let bindingA = try binding(
            keyCode: 0, modifiers: [.command, .shift], purpose: "甲插件快捷键"
        )

        let handle = try await register(fixture, owner: fixture.ownerA, binding: bindingA)
        XCTAssertTrue(handle.rawValue.hasPrefix("hotkey-reg-"))
        XCTAssertEqual(fixture.backend.registerCallCount, 1)
        XCTAssertEqual(fixture.backend.registrationCount, 1)

        // 登记记录完整：所有者、原绑定、后端句柄与组合可观测。
        let record = try XCTUnwrap(fixture.registry.registration(for: handle))
        XCTAssertEqual(record.owner, fixture.ownerA)
        XCTAssertEqual(record.binding, bindingA)
        XCTAssertEqual(record.backendHandle, "hotkey-1")
        XCTAssertEqual(record.combination, combo)
        XCTAssertTrue(fixture.registry.isHandleActive(handle))
        XCTAssertEqual(fixture.registry.occupant(for: combo), record)
        XCTAssertTrue(fixture.registry.isOccupied(combo))

        // 乙插件抢同一组合（修饰键顺序不同）：结构化拒绝且不触达后端。
        do {
            _ = try await fixture.registry.registerHotkey(
                owner: fixture.ownerB,
                binding: try binding(
                    keyCode: 0, modifiers: [.shift, .command], purpose: "乙插件快捷键"
                )
            )
            XCTFail("跨所有者同组合必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(error.outcome, .none)
            XCTAssertEqual(error.retry, .afterUserAction, "冲突须给出可重试建议")
            XCTAssertTrue(error.message.contains("其他插件"))
            XCTAssertEqual(
                error.details?["conflictingOwner"],
                JSONValue.string(fixture.ownerA.rawValue)
            )
        }
        XCTAssertEqual(fixture.backend.registerCallCount, 1, "冲突不得触达后端")
        XCTAssertEqual(fixture.backend.registrationCount, 1)
        XCTAssertEqual(fixture.registry.activeCount, 1)
        XCTAssertEqual(
            fixture.registry.occupant(for: combo)?.owner, fixture.ownerA,
            "拒绝后占用者不变"
        )
        XCTAssertTrue(fixture.registry.registrations(for: fixture.ownerB).isEmpty)

        try finish(fixture)
    }

    func testSameOwnerDuplicateCombinationRejected() async throws {
        let fixture = try makeFixture()

        _ = try await register(
            fixture, owner: fixture.ownerA,
            binding: try binding(keyCode: 3, modifiers: [.option], purpose: "首次登记")
        )

        do {
            _ = try await fixture.registry.registerHotkey(
                owner: fixture.ownerA,
                binding: try binding(
                    keyCode: 3, modifiers: [.option], purpose: "同组合重复登记"
                )
            )
            XCTFail("同所有者重复登记同组合必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(error.retry, .afterUserAction)
            XCTAssertTrue(error.message.contains("已登记相同"))
            XCTAssertEqual(
                error.details?["conflictingOwner"],
                JSONValue.string(fixture.ownerA.rawValue)
            )
        }
        XCTAssertEqual(fixture.backend.registerCallCount, 1, "重复登记不得触达后端")
        XCTAssertEqual(fixture.registry.activeCount, 1)

        try finish(fixture)
    }

    // MARK: 异组合放行

    func testDifferentKeyCodesAndModifiersAreAllowed() async throws {
        let fixture = try makeFixture()

        let first = try await register(
            fixture, owner: fixture.ownerA,
            binding: try binding(keyCode: 0, modifiers: [.command, .shift])
        )
        _ = try await register(
            fixture, owner: fixture.ownerA,
            binding: try binding(keyCode: 0, modifiers: [.command])
        )
        _ = try await register(
            fixture, owner: fixture.ownerA,
            binding: try binding(keyCode: 1, modifiers: [.command, .shift])
        )
        _ = try await register(
            fixture, owner: fixture.ownerB,
            binding: try binding(keyCode: 2, modifiers: [])
        )
        let last = try await register(
            fixture, owner: fixture.ownerB,
            binding: try binding(keyCode: 1, modifiers: [.option])
        )

        XCTAssertEqual(fixture.registry.activeCount, 5)
        XCTAssertEqual(fixture.backend.registrationCount, 5)
        XCTAssertEqual(fixture.registry.allRegistrations().count, 5)
        XCTAssertEqual(fixture.registry.registrations(for: fixture.ownerA).count, 3)
        XCTAssertTrue(
            fixture.registry.registrations(for: fixture.ownerA)
                .allSatisfy { $0.owner == fixture.ownerA }
        )
        XCTAssertEqual(fixture.registry.registrations(for: fixture.ownerB).count, 2)

        // 句柄互不相同且永不复用。
        let handles = fixture.registry.allRegistrations().map(\.handle)
        XCTAssertEqual(Set(handles).count, 5)
        XCTAssertNotEqual(first, last)

        // 同键码异修饰键各有独立占用者。
        let commandOnly = try combination(keyCode: 0, modifiers: [.command])
        XCTAssertEqual(fixture.registry.occupant(for: commandOnly)?.owner, fixture.ownerA)
        XCTAssertEqual(
            fixture.registry.occupant(for: try combination(keyCode: 1, modifiers: [.option]))?.owner,
            fixture.ownerB
        )

        try finish(fixture)
    }

    // MARK: 休眠登记

    func testDormantRegistrationDoesNotTouchBackendAndIsQueryable() async throws {
        let fixture = try makeFixture()
        let combo = try combination(keyCode: 7, modifiers: [.command, .option])
        let dormantBinding = try binding(
            keyCode: 7, modifiers: [.command, .option], purpose: "静态激活快捷键"
        )

        try fixture.registry.registerDormant(
            owner: fixture.ownerA, binding: dormantBinding
        )

        XCTAssertEqual(fixture.backend.registerCallCount, 0, "休眠登记不得触达后端")
        XCTAssertEqual(fixture.backend.registrationCount, 0)
        XCTAssertEqual(fixture.registry.dormantCount, 1)
        XCTAssertEqual(fixture.registry.activeCount, 0)
        XCTAssertEqual(fixture.registry.dormantOwner(for: combo), fixture.ownerA)
        XCTAssertEqual(
            fixture.registry.dormantRecord(for: combo)?.binding, dormantBinding
        )
        XCTAssertEqual(fixture.registry.dormantRecords().count, 1)
        // 休眠项不占用动态组合。
        XCTAssertNil(fixture.registry.occupant(for: combo))
        XCTAssertFalse(fixture.registry.isOccupied(combo))

        try finish(fixture)
    }

    func testDormantCombinationUniqueness() async throws {
        let fixture = try makeFixture()
        let combo = try combination(keyCode: 8, modifiers: [.control])
        try fixture.registry.registerDormant(
            owner: fixture.ownerA,
            binding: try binding(keyCode: 8, modifiers: [.control], purpose: "甲休眠")
        )

        // 同所有者重复休眠同组合：明确拒绝。
        do {
            try fixture.registry.registerDormant(
                owner: fixture.ownerA,
                binding: try binding(
                    keyCode: 8, modifiers: [.control], purpose: "甲重复休眠"
                )
            )
            XCTFail("同所有者重复休眠必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(error.retry, .afterUserAction)
            XCTAssertTrue(error.message.contains("已登记相同休眠"))
        }

        // 其他所有者休眠同组合：拒绝，静态激活所有者唯一确定。
        do {
            try fixture.registry.registerDormant(
                owner: fixture.ownerB,
                binding: try binding(keyCode: 8, modifiers: [.control], purpose: "乙休眠")
            )
            XCTFail("休眠组合被占用时必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertTrue(error.message.contains("已有休眠所有者"))
            XCTAssertEqual(
                error.details?["conflictingOwner"],
                JSONValue.string(fixture.ownerA.rawValue)
            )
        }

        XCTAssertEqual(fixture.registry.dormantCount, 1)
        XCTAssertEqual(fixture.registry.dormantOwner(for: combo), fixture.ownerA)
        XCTAssertEqual(fixture.backend.registerCallCount, 0)

        try finish(fixture)
    }

    // MARK: 休眠转动态

    func testActivateDormantConvertsToDynamicAndRemovesDormant() async throws {
        let fixture = try makeFixture()
        let combo = try combination(keyCode: 20, modifiers: [.command, .function])
        let dormantBinding = try binding(
            keyCode: 20, modifiers: [.command, .function], purpose: "休眠激活后动态"
        )
        try fixture.registry.registerDormant(
            owner: fixture.ownerA, binding: dormantBinding
        )

        let handle = try await activateDormant(
            fixture, owner: fixture.ownerA, combination: combo
        )

        XCTAssertEqual(fixture.backend.registerCallCount, 1, "转登记触达后端一次")
        XCTAssertEqual(fixture.backend.registeredBindingsSnapshot(), [dormantBinding])
        XCTAssertEqual(fixture.registry.dormantCount, 0, "转登记成功后休眠项移除")
        XCTAssertNil(fixture.registry.dormantOwner(for: combo))
        XCTAssertEqual(fixture.registry.activeCount, 1)
        XCTAssertTrue(fixture.registry.isOccupied(combo))
        let record = try XCTUnwrap(fixture.registry.registration(for: handle))
        XCTAssertEqual(record.owner, fixture.ownerA)
        XCTAssertEqual(record.binding, dormantBinding, "转登记沿用休眠绑定（含用途）")
        XCTAssertEqual(fixture.registry.occupant(for: combo), record)

        // 休眠项已被消费：再次转登记拒绝且不触达后端。
        do {
            _ = try await fixture.registry.activateDormant(
                owner: fixture.ownerA, combination: combo
            )
            XCTFail("休眠项移除后不得重复转登记")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.backend.registerCallCount, 1)

        try finish(fixture)
    }

    func testActivateDormantConflictLeavesDormantUnchanged() async throws {
        let fixture = try makeFixture()
        let combo = try combination(keyCode: 21, modifiers: [.control, .shift])

        // 乙已动态占用该组合；甲的休眠项与动态登记可并存（表独立）。
        _ = try await register(
            fixture, owner: fixture.ownerB,
            binding: try binding(keyCode: 21, modifiers: [.control, .shift], purpose: "乙动态")
        )
        try fixture.registry.registerDormant(
            owner: fixture.ownerA,
            binding: try binding(keyCode: 21, modifiers: [.control, .shift], purpose: "甲休眠")
        )
        XCTAssertEqual(fixture.registry.dormantOwner(for: combo), fixture.ownerA)

        // 甲转登记与现行动态登记冲突：结构化拒绝，休眠表不变。
        do {
            _ = try await fixture.registry.activateDormant(
                owner: fixture.ownerA, combination: combo
            )
            XCTFail("转登记冲突必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(error.retry, .afterUserAction)
            XCTAssertTrue(error.message.contains("其他插件"))
        }
        XCTAssertEqual(fixture.registry.dormantOwner(for: combo), fixture.ownerA)
        XCTAssertEqual(fixture.registry.dormantCount, 1, "冲突时休眠表不变")
        XCTAssertEqual(fixture.registry.occupant(for: combo)?.owner, fixture.ownerB)
        XCTAssertEqual(fixture.backend.registerCallCount, 1, "冲突转登记不得触达后端")
        XCTAssertEqual(fixture.registry.activeCount, 1)

        // 非休眠所有者转登记同样拒绝，休眠表不变。
        do {
            _ = try await fixture.registry.activateDormant(
                owner: fixture.ownerB, combination: combo
            )
            XCTFail("非休眠所有者不得转登记")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.registry.dormantOwner(for: combo), fixture.ownerA)
        XCTAssertEqual(fixture.backend.registerCallCount, 1)

        try finish(fixture)
    }

    func testActivateDormantBackendFailureKeepsDormant() async throws {
        let fixture = try makeFixture()
        let combo = try combination(keyCode: 22, modifiers: [.shift])

        // 无休眠项时转登记拒绝。
        do {
            _ = try await fixture.registry.activateDormant(
                owner: fixture.ownerA, combination: combo
            )
            XCTFail("无休眠绑定不得转登记")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.backend.registerCallCount, 0)

        try fixture.registry.registerDormant(
            owner: fixture.ownerA,
            binding: try binding(keyCode: 22, modifiers: [.shift], purpose: "待转登记休眠")
        )
        fixture.backend.fail(with: PluginError.dependencyUnavailable("系统热键忙"))

        do {
            _ = try await fixture.registry.activateDormant(
                owner: fixture.ownerA, combination: combo
            )
            XCTFail("后端失败必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }
        XCTAssertEqual(fixture.backend.registerCallCount, 1)
        XCTAssertEqual(fixture.backend.registrationCount, 0)
        XCTAssertEqual(fixture.registry.dormantOwner(for: combo), fixture.ownerA)
        XCTAssertEqual(fixture.registry.dormantCount, 1, "后端失败时休眠表不变")
        XCTAssertEqual(fixture.registry.activeCount, 0)
        XCTAssertFalse(fixture.registry.isOccupied(combo))

        // 失败后可重试转登记。
        fixture.backend.fail(with: nil)
        _ = try await activateDormant(
            fixture, owner: fixture.ownerA, combination: combo
        )
        XCTAssertEqual(fixture.registry.dormantCount, 0)
        XCTAssertEqual(fixture.registry.activeCount, 1)

        try finish(fixture)
    }

    // MARK: 回收

    func testUnregisterByHandleIsIdempotentAndBackendUnregistersOnce() async throws {
        let fixture = try makeFixture()
        let combo = try combination(keyCode: 30, modifiers: [.command])

        let handle = try await register(
            fixture, owner: fixture.ownerA,
            binding: try binding(keyCode: 30, modifiers: [.command], purpose: "待注销")
        )
        let backendHandle = try XCTUnwrap(
            fixture.registry.registration(for: handle)
        ).backendHandle

        XCTAssertTrue(unregister(fixture, handle: handle))
        XCTAssertEqual(
            fixture.backend.unregisteredHandlesSnapshot(), [backendHandle],
            "后端须按精确句柄注销一次"
        )
        XCTAssertEqual(fixture.registry.activeCount, 0)
        XCTAssertFalse(fixture.registry.isHandleActive(handle))
        XCTAssertNil(fixture.registry.registration(for: handle))
        XCTAssertFalse(fixture.registry.isOccupied(combo))

        // 幂等：重复注销无副作用，后端不重复注销。
        XCTAssertFalse(unregister(fixture, handle: handle))
        XCTAssertEqual(fixture.backend.unregisteredHandlesSnapshot(), [backendHandle])

        // 未知句柄同样无副作用。
        let fabricated = try HotkeyRegistrationHandle(rawValue: "hotkey-reg-fabricated")
        XCTAssertFalse(fixture.registry.unregister(handle: fabricated))
        XCTAssertEqual(fixture.backend.unregisteredCount, 1)

        // 注销后组合可被其他所有者重新登记，新句柄不复用旧值。
        let replacement = try await register(
            fixture, owner: fixture.ownerB,
            binding: try binding(keyCode: 30, modifiers: [.command], purpose: "乙接替登记")
        )
        XCTAssertNotEqual(replacement.rawValue, handle.rawValue)
        XCTAssertEqual(fixture.registry.occupant(for: combo)?.owner, fixture.ownerB)

        try finish(fixture)
    }

    func testReleaseAllByOwnerFreesCombinationsForOthers() async throws {
        let fixture = try makeFixture()
        let comboA1 = try combination(keyCode: 40, modifiers: [.command])
        let comboA2 = try combination(keyCode: 41, modifiers: [.command])

        _ = try await register(
            fixture, owner: fixture.ownerA,
            binding: try binding(keyCode: 40, modifiers: [.command], purpose: "甲其一")
        )
        _ = try await register(
            fixture, owner: fixture.ownerA,
            binding: try binding(keyCode: 41, modifiers: [.command], purpose: "甲其二")
        )
        _ = try await register(
            fixture, owner: fixture.ownerB,
            binding: try binding(keyCode: 42, modifiers: [.command], purpose: "乙登记")
        )
        XCTAssertEqual(fixture.registry.activeCount, 3)

        XCTAssertEqual(releaseAll(fixture, owner: fixture.ownerA), 2)
        XCTAssertEqual(
            Set(fixture.backend.unregisteredHandlesSnapshot()), ["hotkey-1", "hotkey-2"],
            "批量释放须注销该所有者全部后端登记"
        )
        XCTAssertEqual(fixture.registry.activeCount, 1, "乙的登记不受影响")
        XCTAssertNil(fixture.registry.occupant(for: comboA1))
        XCTAssertNil(fixture.registry.occupant(for: comboA2))
        XCTAssertTrue(fixture.registry.registrations(for: fixture.ownerA).isEmpty)
        XCTAssertEqual(fixture.registry.registrations(for: fixture.ownerB).count, 1)

        // 释放后组合可被他人登记。
        _ = try await register(
            fixture, owner: fixture.ownerB,
            binding: try binding(keyCode: 40, modifiers: [.command], purpose: "乙接替甲组合")
        )
        XCTAssertEqual(fixture.registry.occupant(for: comboA1)?.owner, fixture.ownerB)

        // 批量释放幂等：再次释放无登记、无后端重复注销。
        XCTAssertEqual(releaseAll(fixture, owner: fixture.ownerA), 0)
        XCTAssertEqual(fixture.backend.unregisteredCount, 2)

        try finish(fixture)
    }

    // MARK: 后端失败与并发

    func testBackendFailureLeavesNoOccupancyAndIsRetryable() async throws {
        let fixture = try makeFixture()
        let combo = try combination(keyCode: 50, modifiers: [.option])
        fixture.backend.fail(with: PluginError.dependencyUnavailable("系统热键忙"))

        do {
            _ = try await fixture.registry.registerHotkey(
                owner: fixture.ownerA,
                binding: try binding(keyCode: 50, modifiers: [.option])
            )
            XCTFail("后端失败必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }
        XCTAssertEqual(fixture.backend.registerCallCount, 1)
        XCTAssertEqual(fixture.backend.registrationCount, 0)
        XCTAssertEqual(fixture.registry.activeCount, 0, "失败不残留占用")
        XCTAssertFalse(fixture.registry.isOccupied(combo))
        XCTAssertNil(fixture.registry.occupant(for: combo))

        // 失败后同组合可直接重试。
        fixture.backend.fail(with: nil)
        let handle = try await register(
            fixture, owner: fixture.ownerA,
            binding: try binding(keyCode: 50, modifiers: [.option])
        )
        XCTAssertTrue(fixture.registry.isHandleActive(handle))
        XCTAssertEqual(fixture.registry.activeCount, 1)
        XCTAssertEqual(fixture.backend.registrationCount, 1)

        try finish(fixture)
    }

    func testConcurrentRegistrationSameCombinationOnlyOneSucceeds() async throws {
        let fixture = try makeFixture()
        let barrier = TaskBarrier(name: "hotkey-registry-race")
        let shared = try binding(
            keyCode: 60, modifiers: [.command, .option], purpose: "并发抢占"
        )
        let registry = fixture.registry
        let ownerA = fixture.ownerA
        let ownerB = fixture.ownerB

        let first = Task { () async -> Result<HotkeyRegistrationHandle, PluginError> in
            do {
                try await barrier.arriveAndWait(at: "start")
                return .success(
                    try await registry.registerHotkey(owner: ownerA, binding: shared)
                )
            } catch let error as PluginError {
                return .failure(error)
            } catch {
                return .failure(PluginError.invalidState("屏障等待失败"))
            }
        }
        let second = Task { () async -> Result<HotkeyRegistrationHandle, PluginError> in
            do {
                try await barrier.arriveAndWait(at: "start")
                return .success(
                    try await registry.registerHotkey(owner: ownerB, binding: shared)
                )
            } catch let error as PluginError {
                return .failure(error)
            } catch {
                return .failure(PluginError.invalidState("屏障等待失败"))
            }
        }

        // 确定性编排：两路均到达起点后同时放行，无睡眠。
        try await barrier.waitForArrivals(2, at: "start")
        barrier.release(phase: "start")

        let results = [await first.value, await second.value]
        var successes: [HotkeyRegistrationHandle] = []
        var failures: [PluginError] = []
        for result in results {
            switch result {
            case .success(let handle):
                successes.append(handle)
            case .failure(let error):
                failures.append(error)
            }
        }

        XCTAssertEqual(successes.count, 1, "并发抢同一组合仅一路成功：\(results)")
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first?.kind, .invalidState, "败方须为结构化冲突")
        XCTAssertEqual(failures.first?.retry, .afterUserAction)
        XCTAssertEqual(fixture.backend.registerCallCount, 1, "败方不得触达后端")
        XCTAssertEqual(fixture.backend.registrationCount, 1)
        XCTAssertEqual(fixture.registry.activeCount, 1)

        if let winner = successes.first {
            fixture.counter.acquire(.hotkey, identifier: winner.rawValue)
            XCTAssertTrue(fixture.registry.isHandleActive(winner))
        }

        try finish(fixture)
    }
}
