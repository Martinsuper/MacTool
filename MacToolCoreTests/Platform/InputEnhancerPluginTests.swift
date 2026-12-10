//
// InputEnhancerPluginTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T45 输入增强插件单元测试（docs/plugin-implementation-tasks.md T45）：
// - 匹配与次序：键码精确、修饰集合精确、鼠标键+相位、滚动方向、
//   首命中胜出、无命中恰一等值直通；
// - 动作：重映射、快捷键组合、滚动缩放钳制饱和与溢出计数、抑制；
// - 防反馈：合成事件零规则命中且过滤计数，输出事件合成标记；
// - 启停：未授权激活拒绝（不订阅）、权限撤回降级直通、停用幂等、
//   停后迟到投递零动作、健康查询 / 重置计数语义；
// - 设置解码拒绝表（坏倍率、非法钳制、未知动作种类等，定位索引）
//   与清单 ManifestValidator 全量校验；
// - 全部经假权限供给、假投递缝隙与 VirtualClock 驱动：不使用真实
//   事件 Tap / 按键注入，不使用真实睡眠等待；结尾资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 假权限供给

/// 内存权限缝隙替身：记录查询次数，支持同步推送状态变化（模拟撤回 / 授予）。
private final class InputEnhancerFakePermission: InputEnhancerPermissionSeam, @unchecked Sendable {
    private let lock = NSLock()
    private var status: LifecyclePermissionStatus
    private var handler: (@Sendable (LifecyclePermissionStatus) -> Void)?
    private var queries = 0

    init(status: LifecyclePermissionStatus) {
        self.status = status
    }

    var queryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return queries
    }

    func inputObserveStatus() async -> LifecyclePermissionStatus {
        lock.lock()
        defer { lock.unlock() }
        queries += 1
        return status
    }

    func setPermissionChangeHandler(
        _ handler: @escaping @Sendable (LifecyclePermissionStatus) -> Void
    ) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    /// 更新状态并按需同步推送变化回调（模拟系统撤回 / 恢复授权）。
    func update(_ newStatus: LifecyclePermissionStatus, notify: Bool = false) {
        lock.lock()
        status = newStatus
        let currentHandler = handler
        lock.unlock()
        if notify {
            currentHandler?(newStatus)
        }
    }
}

// MARK: - 假投递缝隙

/// 假事件投递：手动推送事件；退订后保留回调以模拟在途迟到事件竞态
/// （引擎必须自行丢弃，不得产出动作）。可选与 ResourceCounter 联动记账。
private final class InputEnhancerFakeDelivery: InputEnhancerEventDelivering, @unchecked Sendable {
    private let lock = NSLock()
    private let counter: ResourceCounter?
    private var handler: (@Sendable (InputEnhancerEvent) -> Void)?
    private var subscribes = 0
    private var unsubscribes = 0

    init(counter: ResourceCounter? = nil) {
        self.counter = counter
    }

    var subscribeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return subscribes
    }

    var unsubscribeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return unsubscribes
    }

    func subscribe(handler: @escaping @Sendable (InputEnhancerEvent) -> Void) throws {
        lock.lock()
        self.handler = handler
        subscribes += 1
        lock.unlock()
        counter?.acquire(.subscription, identifier: "input-enhancer-subscription")
    }

    func unsubscribe() {
        lock.lock()
        unsubscribes += 1
        lock.unlock()
        counter?.release(.subscription, identifier: "input-enhancer-subscription")
        // 保留 handler 不清除：用于模拟退订后的在途迟到回调。
    }

    /// 手动推送一个事件（订阅中或退订后均可，用于迟到场景）。
    func push(_ event: InputEnhancerEvent) {
        lock.lock()
        let currentHandler = handler
        lock.unlock()
        currentHandler?(event)
    }
}

// MARK: - 输出收集与虚拟时钟适配

/// 线程安全输出事件收集器。
private final class InputEnhancerOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [InputEnhancerEvent] = []

    var events: [InputEnhancerEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ outputs: [InputEnhancerEvent]) {
        lock.lock()
        storage.append(contentsOf: outputs)
        lock.unlock()
    }
}

/// VirtualClock 适配为引擎时钟缝隙（单调毫秒约定，绝不读真实挂钟）。
private struct InputEnhancerVirtualClockAdapter: InputEnhancerClock {
    let clock: VirtualClock

    func nowMilliseconds() -> Int64 {
        clock.currentMilliseconds
    }
}

// MARK: - 测试

@MainActor
final class InputEnhancerPluginTests: XCTestCase {
    // MARK: 夹具与小工具

    private struct EngineFixture {
        let engine: InputEnhancerEngine
        let permission: InputEnhancerFakePermission
        let delivery: InputEnhancerFakeDelivery
        let clock: VirtualClock
        let outputs: InputEnhancerOutputCollector
    }

    private func makeFixture(
        rules: [InputEnhancerRule],
        status: LifecyclePermissionStatus = .granted,
        counter: ResourceCounter? = nil
    ) -> EngineFixture {
        let permission = InputEnhancerFakePermission(status: status)
        let delivery = InputEnhancerFakeDelivery(counter: counter)
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let outputs = InputEnhancerOutputCollector()
        let engine = InputEnhancerEngine(
            rules: rules,
            permission: permission,
            delivery: delivery,
            clock: InputEnhancerVirtualClockAdapter(clock: clock),
            outputHandler: { events in outputs.append(events) }
        )
        return EngineFixture(
            engine: engine,
            permission: permission,
            delivery: delivery,
            clock: clock,
            outputs: outputs
        )
    }

    private func keyEvent(
        _ code: Int64, modifiers: HotkeyModifiers = [],
        timestamp: Int64 = 0, synthetic: Bool = false
    ) throws -> InputEnhancerEvent {
        try .key(
            keyCode: code, modifiers: modifiers,
            timestampMilliseconds: timestamp, isSynthetic: synthetic
        )
    }

    private func mouseEvent(
        button: InputEnhancerMouseButton = .right,
        phase: InputEnhancerMousePhase = .down,
        modifiers: HotkeyModifiers = [],
        timestamp: Int64 = 0, synthetic: Bool = false
    ) throws -> InputEnhancerEvent {
        try .mouse(
            button: button, phase: phase, modifiers: modifiers,
            timestampMilliseconds: timestamp, isSynthetic: synthetic
        )
    }

    private func scrollEvent(
        deltaX: Double = 0, deltaY: Double = 0,
        modifiers: HotkeyModifiers = [],
        timestamp: Int64 = 0, synthetic: Bool = false
    ) throws -> InputEnhancerEvent {
        try .scroll(
            deltaX: deltaX, deltaY: deltaY, modifiers: modifiers,
            timestampMilliseconds: timestamp, isSynthetic: synthetic
        )
    }

    private func remapRule(
        triggerKey: Int64, triggerModifiers: HotkeyModifiers = [],
        targetKey: Int64, targetModifiers: HotkeyModifiers = []
    ) throws -> InputEnhancerRule {
        try InputEnhancerRule(
            matcher: try .key(keyCode: triggerKey, modifiers: triggerModifiers),
            action: try .remapKey(keyCode: targetKey, modifiers: targetModifiers)
        )
    }

    private func assertInvalidState(
        _ label: String, _ body: @escaping () throws -> Void,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try body(), label, file: file, line: line) { error in
            guard let pluginError = error as? PluginError else {
                XCTFail("\(label)：应抛 PluginError，实际 \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(pluginError.kind, .invalidState, label, file: file, line: line)
        }
    }

    private func intJSON(_ value: Int64) -> JSONValue {
        .number(.int(value))
    }

    private func doubleJSON(_ value: Double) throws -> JSONValue {
        .number(try JSONNumber(value))
    }

    private func modsJSON(_ names: [String]) -> JSONValue {
        .array(names.map { .string($0) })
    }

    private func keyMatcherJSON(_ code: Int64, _ mods: [String] = []) -> JSONValue {
        .object([
            "kind": .string("key"),
            "keyCode": intJSON(code),
            "modifiers": modsJSON(mods)
        ])
    }

    private func remapActionJSON(_ code: Int64, _ mods: [String] = []) -> JSONValue {
        .object([
            "kind": .string("remapKey"),
            "keyCode": intJSON(code),
            "modifiers": modsJSON(mods)
        ])
    }

    private func ruleJSON(matcher: JSONValue, action: JSONValue) -> JSONValue {
        .object(["matcher": matcher, "action": action])
    }

    private func settingsJSON(rules: [JSONValue], enabled: Bool = true) -> JSONValue {
        .object(["enabled": .bool(enabled), "rules": .array(rules)])
    }

    /// 断言设置解码拒绝且定位到预期规则索引（整单拒绝语义）。
    private func assertSettingsRejected(
        _ label: String, json: JSONValue, expectedIndex: Int64,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try InputEnhancerSettings(json: json)
            XCTFail("\(label)：非法设置必须整单拒绝", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState, label, file: file, line: line)
            guard let detailsValue = error.details,
                  case .object(let details) = detailsValue,
                  let indexValue = details["ruleIndex"],
                  case .number(let indexNumber) = indexValue else {
                XCTFail("\(label)：错误 details 应含 ruleIndex，实际 \(String(describing: error.details))",
                        file: file, line: line)
                return
            }
            XCTAssertEqual(indexNumber.intValue, expectedIndex, label, file: file, line: line)
        } catch {
            XCTFail("\(label)：应抛 PluginError，实际 \(error)", file: file, line: line)
        }
    }

    // MARK: - 匹配与次序

    func testKeyMatcherRequiresExactKeyCodeAndModifierSet() async throws {
        let rule = try remapRule(
            triggerKey: 36, triggerModifiers: [.command],
            targetKey: 30, targetModifiers: [.command]
        )
        let fixture = makeFixture(rules: [rule])
        try await fixture.engine.activate()

        // 键码与修饰集合全部命中 → 重映射输出。
        let matched = try keyEvent(36, modifiers: [.command])
        let outputs = fixture.engine.process(matched)
        XCTAssertEqual(outputs.count, 1)
        XCTAssertEqual(
            outputs[0].payload, .key(keyCode: 30, modifiers: [.command])
        )

        // 修饰集合多一位（command+shift）→ 不精确匹配，直通等值。
        let extraModifier = try keyEvent(36, modifiers: [.command, .shift])
        XCTAssertEqual(fixture.engine.process(extraModifier), [extraModifier])

        // 无修饰 → 不匹配，直通等值。
        let noModifier = try keyEvent(36)
        XCTAssertEqual(fixture.engine.process(noModifier), [noModifier])

        // 键码不同 → 不匹配，直通等值。
        let otherKey = try keyEvent(37, modifiers: [.command])
        XCTAssertEqual(fixture.engine.process(otherKey), [otherKey])

        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 1)
    }

    func testFirstMatchingRuleWinsAndLaterRuleUsedWhenFirstMisses() async throws {
        let first = try remapRule(triggerKey: 36, targetKey: 30)
        let second = try remapRule(triggerKey: 36, targetKey: 31)
        let other = try remapRule(triggerKey: 37, targetKey: 32)

        let fixture = makeFixture(rules: [first, second, other])
        try await fixture.engine.activate()

        let event36 = try keyEvent(36)
        let outputs36 = fixture.engine.process(event36)
        XCTAssertEqual(
            outputs36.first?.payload,
            .key(keyCode: 30, modifiers: []),
            "首命中规则（数组序最靠前）胜出"
        )

        let fixture2 = makeFixture(rules: [other, second])
        try await fixture2.engine.activate()
        let outputs36Second = fixture2.engine.process(event36)
        XCTAssertEqual(
            outputs36Second.first?.payload,
            .key(keyCode: 31, modifiers: []),
            "首规则未命中时由后续规则命中"
        )
        XCTAssertEqual(fixture2.engine.healthSnapshot().hitCount, 1)
    }

    func testMouseMatcherRequiresButtonPhaseAndModifiers() async throws {
        let rule = try InputEnhancerRule(
            matcher: try .mouse(button: .right, phase: .down),
            action: try .shortcut(keyCode: 33, modifiers: [.command])
        )
        let fixture = makeFixture(rules: [rule])
        try await fixture.engine.activate()

        // 鼠标键 + 相位命中 → 快捷键组合输出。
        let matched = try mouseEvent(button: .right, phase: .down)
        let outputs = fixture.engine.process(matched)
        XCTAssertEqual(
            outputs.first?.payload,
            .key(keyCode: 33, modifiers: [.command])
        )

        // 相位不同（释放）→ 直通。
        let released = try mouseEvent(button: .right, phase: .up)
        XCTAssertEqual(fixture.engine.process(released), [released])

        // 键不同（左键）→ 直通。
        let leftDown = try mouseEvent(button: .left, phase: .down)
        XCTAssertEqual(fixture.engine.process(leftDown), [leftDown])

        // 修饰集合不同 → 直通。
        let withShift = try mouseEvent(button: .right, phase: .down, modifiers: [.shift])
        XCTAssertEqual(fixture.engine.process(withShift), [withShift])

        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 1)
    }

    func testScrollMatcherRequiresDirectionAndModifiers() async throws {
        let rule = try InputEnhancerRule(
            matcher: try .scroll(direction: .verticalPositive, modifiers: [.command]),
            action: try .scrollScale(multiplier: 2, clampMin: -100, clampMax: 100)
        )
        let fixture = makeFixture(rules: [rule])
        try await fixture.engine.activate()

        let matched = try scrollEvent(deltaX: 0, deltaY: 5, modifiers: [.command])
        XCTAssertEqual(fixture.engine.process(matched).count, 1)
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 1)

        // 反方向 → 直通。
        let reversed = try scrollEvent(deltaX: 0, deltaY: -5, modifiers: [.command])
        XCTAssertEqual(fixture.engine.process(reversed), [reversed])

        // 横向增量不满足纵向正向口径 → 直通。
        let horizontal = try scrollEvent(deltaX: 5, deltaY: 0, modifiers: [.command])
        XCTAssertEqual(fixture.engine.process(horizontal), [horizontal])

        // 修饰集合缺失 → 直通。
        let noModifier = try scrollEvent(deltaX: 0, deltaY: 5)
        XCTAssertEqual(fixture.engine.process(noModifier), [noModifier])

        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 1)
    }

    func testNoMatchPassthroughIsExactlyOneEqualOutput() async throws {
        let rule = try remapRule(triggerKey: 36, targetKey: 30)
        let fixture = makeFixture(rules: [rule])
        try await fixture.engine.activate()

        let event = try keyEvent(99, modifiers: [.shift], timestamp: 42)
        let outputs = fixture.engine.process(event)
        XCTAssertEqual(outputs, [event], "无命中时恰一等值输出（含时间戳与合成标记）")
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 0)
    }

    // MARK: - 动作语义

    func testRemapAndShortcutActionsEmitSyntheticKeyEventsWithClockTimestamp() async throws {
        let remap = try remapRule(
            triggerKey: 36, targetKey: 30,
            targetModifiers: [.command, .shift]
        )
        let shortcut = try InputEnhancerRule(
            matcher: try .mouse(button: .middle, phase: .down),
            action: try .shortcut(keyCode: 13, modifiers: [.command])
        )
        let fixture = makeFixture(rules: [remap, shortcut])
        try await fixture.engine.activate()

        // 注入时钟推进到 500：输出盖戳取引擎时钟当前时刻。
        fixture.clock.advance(toMilliseconds: 500)
        let remapped = fixture.engine.process(try keyEvent(36, timestamp: 100))
        XCTAssertEqual(remapped.count, 1)
        XCTAssertEqual(
            remapped[0].payload,
            .key(keyCode: 30, modifiers: [.command, .shift])
        )
        XCTAssertTrue(remapped[0].isSynthetic, "引擎输出必须标记合成")
        XCTAssertEqual(remapped[0].timestampMilliseconds, 500)

        fixture.clock.advance(toMilliseconds: 510)
        let shortcutOutputs = fixture.engine.process(
            try mouseEvent(button: .middle, phase: .down, timestamp: 100)
        )
        XCTAssertEqual(shortcutOutputs.count, 1)
        XCTAssertEqual(
            shortcutOutputs[0].payload,
            .key(keyCode: 13, modifiers: [.command])
        )
        XCTAssertTrue(shortcutOutputs[0].isSynthetic)
        XCTAssertEqual(shortcutOutputs[0].timestampMilliseconds, 510)
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 2)
    }

    func testScrollScaleSaturatesAtClampBoundsAndCountsOverflowPerAxis() async throws {
        let rule = try InputEnhancerRule(
            matcher: try .scroll(direction: .any),
            action: try .scrollScale(multiplier: 2, clampMin: -10, clampMax: 10)
        )
        let fixture = makeFixture(rules: [rule])
        try await fixture.engine.activate()

        // dx=3→6（界内）、dy=8→16 越上界饱和到 10：溢出按轴计 1。
        let first = try scrollEvent(deltaX: 3, deltaY: 8)
        let firstOutputs = fixture.engine.process(first)
        XCTAssertEqual(firstOutputs.count, 1)
        XCTAssertEqual(
            firstOutputs[0].payload,
            .scroll(deltaX: 6, deltaY: 10, modifiers: [])
        )
        XCTAssertTrue(firstOutputs[0].isSynthetic)
        XCTAssertEqual(fixture.engine.healthSnapshot().clampOverflowCount, 1)

        // dx=-8→-16 越下界饱和到 -10；dy=0 界内：再计 1。
        let second = try scrollEvent(deltaX: -8, deltaY: 0)
        let secondOutputs = fixture.engine.process(second)
        XCTAssertEqual(
            secondOutputs[0].payload,
            .scroll(deltaX: -10, deltaY: 0, modifiers: [])
        )
        XCTAssertEqual(fixture.engine.healthSnapshot().clampOverflowCount, 2)

        // 界内缩放不计溢出：
        let third = try scrollEvent(deltaX: 1, deltaY: -1)
        _ = fixture.engine.process(third)
        XCTAssertEqual(fixture.engine.healthSnapshot().clampOverflowCount, 2)
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 3)
    }

    func testSuppressActionDropsOriginalEventAndCounts() async throws {
        let rule = try InputEnhancerRule(
            matcher: try .key(keyCode: 43),
            action: .suppress
        )
        let fixture = makeFixture(rules: [rule])
        try await fixture.engine.activate()

        let event = try keyEvent(43)
        XCTAssertEqual(fixture.engine.process(event), [], "抑制动作产出空输出列表")
        let health = fixture.engine.healthSnapshot()
        XCTAssertEqual(health.hitCount, 1)
        XCTAssertEqual(health.suppressedEventCount, 1)

        // 未命中键仍直通，不被抑制。
        let other = try keyEvent(44)
        XCTAssertEqual(fixture.engine.process(other), [other])
    }

    func testInvalidRuleActionAndEventConstructionRejected() throws {
        // 坏倍率：零 / 负数 / NaN / 无穷。
        assertInvalidState("倍率零") {
            _ = try InputEnhancerAction.scrollScale(multiplier: 0, clampMin: -1, clampMax: 1)
        }
        assertInvalidState("倍率负数") {
            _ = try InputEnhancerAction.scrollScale(multiplier: -2.5, clampMin: -1, clampMax: 1)
        }
        assertInvalidState("倍率 NaN") {
            _ = try InputEnhancerAction.scrollScale(multiplier: .nan, clampMin: -1, clampMax: 1)
        }
        assertInvalidState("倍率无穷") {
            _ = try InputEnhancerAction.scrollScale(
                multiplier: .infinity, clampMin: -1, clampMax: 1
            )
        }

        // 非法钳制：下界大于上界 / 非有限界。
        assertInvalidState("钳制下界大于上界") {
            _ = try InputEnhancerAction.scrollScale(multiplier: 1, clampMin: 5, clampMax: -5)
        }
        assertInvalidState("钳制界 NaN") {
            _ = try InputEnhancerAction.scrollScale(multiplier: 1, clampMin: .nan, clampMax: 1)
        }
        assertInvalidState("钳制界无穷") {
            _ = try InputEnhancerAction.scrollScale(
                multiplier: 1, clampMin: -1, clampMax: .infinity
            )
        }

        // 负目标键码 / 负匹配键码 / 负鼠标键码。
        assertInvalidState("重映射负键码") {
            _ = try InputEnhancerAction.remapKey(keyCode: -1)
        }
        assertInvalidState("快捷键负键码") {
            _ = try InputEnhancerAction.shortcut(keyCode: -1)
        }
        assertInvalidState("匹配器负键码") {
            _ = try InputEnhancerMatcher.key(keyCode: -1)
        }
        assertInvalidState("鼠标负键码") {
            _ = try InputEnhancerMouseButton(code: -1)
        }

        // 匹配器与动作组合非法。
        assertInvalidState("滚动匹配器配重映射") {
            _ = try InputEnhancerRule(
                matcher: try .scroll(direction: .any),
                action: try .remapKey(keyCode: 30)
            )
        }
        assertInvalidState("按键匹配器配滚动缩放") {
            _ = try InputEnhancerRule(
                matcher: try .key(keyCode: 36),
                action: try .scrollScale(multiplier: 2, clampMin: -1, clampMax: 1)
            )
        }

        // 事件载荷非法。
        assertInvalidState("按键事件负键码") {
            _ = try InputEnhancerEvent.key(keyCode: -1, timestampMilliseconds: 0)
        }
        assertInvalidState("滚动事件 NaN 增量") {
            _ = try InputEnhancerEvent.scroll(
                deltaX: .nan, deltaY: 0, timestampMilliseconds: 0
            )
        }
        assertInvalidState("滚动事件无穷增量") {
            _ = try InputEnhancerEvent.scroll(
                deltaX: 0, deltaY: .infinity, timestampMilliseconds: 0
            )
        }
    }

    // MARK: - 防反馈

    func testSyntheticEventsBypassRulesAndCountFiltered() async throws {
        // 双向链：36→30 与 30→31；引擎电话输出（合成键 30）回流时
        // 绝不能再触发第二条规则（反馈循环）。
        let feedForward = try remapRule(triggerKey: 36, targetKey: 30)
        let feedBack = try remapRule(triggerKey: 30, targetKey: 31)
        let fixture = makeFixture(rules: [feedForward, feedBack])
        try await fixture.engine.activate()

        let syntheticTrigger = try keyEvent(36, synthetic: true)
        XCTAssertEqual(
            fixture.engine.process(syntheticTrigger), [syntheticTrigger],
            "合成事件原样直通（等值）"
        )
        var health = fixture.engine.healthSnapshot()
        XCTAssertEqual(health.hitCount, 0, "合成事件零规则命中")
        XCTAssertEqual(health.filteredSyntheticCount, 1)

        // 真实事件命中第一条；其合成输出回流仍被过滤、不命中第二条。
        let real = try keyEvent(36)
        let outputs = fixture.engine.process(real)
        XCTAssertEqual(outputs.count, 1)
        XCTAssertTrue(outputs[0].isSynthetic)
        let replayed = fixture.engine.process(outputs[0])
        XCTAssertEqual(replayed, outputs, "回流合成输出原样直通，不二次变换")
        health = fixture.engine.healthSnapshot()
        XCTAssertEqual(health.hitCount, 1, "仅真实事件计一次命中")
        XCTAssertEqual(health.filteredSyntheticCount, 2)
    }

    func testTransformedOutputsAreMarkedSyntheticAndPassthroughIsNot() async throws {
        let remap = try remapRule(triggerKey: 36, targetKey: 30)
        let scale = try InputEnhancerRule(
            matcher: try .scroll(direction: .any),
            action: try .scrollScale(multiplier: 2, clampMin: -100, clampMax: 100)
        )
        let fixture = makeFixture(rules: [remap, scale])
        try await fixture.engine.activate()

        let remapEvent = try keyEvent(36)
        let remapOutput = fixture.engine.process(remapEvent)[0]
        XCTAssertTrue(remapOutput.isSynthetic)

        let scrollInput = try scrollEvent(deltaY: 4)
        let scrollOutput = fixture.engine.process(scrollInput)[0]
        XCTAssertTrue(scrollOutput.isSynthetic)

        let passthrough = try keyEvent(99)
        let passthroughOutputs = fixture.engine.process(passthrough)
        XCTAssertEqual(passthroughOutputs, [passthrough])
        XCTAssertFalse(passthroughOutputs[0].isSynthetic, "直通输出保持非合成标记")
    }

    // MARK: - 启停与权限降级

    func testActivationRejectedForEveryNonGrantedStatusWithoutSubscribing() async throws {
        let rule = try remapRule(triggerKey: 36, targetKey: 30)
        for status in [
            LifecyclePermissionStatus.denied, .notDetermined, .restricted
        ] {
            let fixture = makeFixture(rules: [rule], status: status)
            do {
                try await fixture.engine.activate()
                XCTFail("状态 \(status.rawValue) 必须拒绝激活")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .permissionDenied, "状态 \(status.rawValue)")
            }
            XCTAssertEqual(fixture.permission.queryCount, 1, "激活必须先查询权限缝隙")
            XCTAssertEqual(fixture.delivery.subscribeCount, 0, "拒绝时不得订阅事件")
            XCTAssertFalse(fixture.engine.isActive)
            XCTAssertEqual(fixture.engine.activeSubscriptionCount, 0)

            let health = fixture.engine.healthSnapshot()
            XCTAssertEqual(health.status, .inactive)
            XCTAssertEqual(health.diagnosticCategory, "permissionDenied")

            // 未激活引擎直通、不产出动作。
            let event = try keyEvent(36)
            XCTAssertEqual(fixture.engine.process(event), [event])
            XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 0)
        }
    }

    func testPermissionRevocationDegradesAndExplicitReactivationRestores() async throws {
        let rule = try remapRule(triggerKey: 36, targetKey: 30)
        let fixture = makeFixture(rules: [rule])
        try await fixture.engine.activate()
        XCTAssertEqual(fixture.delivery.subscribeCount, 1)

        let first = try keyEvent(36)
        _ = fixture.engine.process(first)
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 1)

        // 权限中途撤回：自动降级直通，退订归零，诊断类别记录。
        fixture.permission.update(.denied, notify: true)
        XCTAssertFalse(fixture.engine.isActive)
        XCTAssertEqual(fixture.engine.activeSubscriptionCount, 0)
        XCTAssertEqual(fixture.delivery.unsubscribeCount, 1)
        var health = fixture.engine.healthSnapshot()
        XCTAssertEqual(health.status, .degraded)
        XCTAssertEqual(health.diagnosticCategory, "permissionRevoked")

        let afterRevokeEvent = try keyEvent(36)
        let afterRevoke = fixture.engine.process(afterRevokeEvent)
        XCTAssertEqual(afterRevoke, [afterRevokeEvent], "降级态原样直通")
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 1, "降级后不再命中")

        // 恢复授权但不自动续跑：仍降级直通。
        fixture.permission.update(.granted, notify: true)
        XCTAssertFalse(fixture.engine.isActive, "恢复授权不得自动续跑订阅")
        health = fixture.engine.healthSnapshot()
        XCTAssertEqual(health.status, .degraded)

        // 显式重新激活：复查权限通过后恢复订阅与规则生效。
        try await fixture.engine.activate()
        XCTAssertTrue(fixture.engine.isActive)
        XCTAssertEqual(fixture.delivery.subscribeCount, 2)
        health = fixture.engine.healthSnapshot()
        XCTAssertEqual(health.status, .active)
        XCTAssertNil(health.diagnosticCategory)
        _ = fixture.engine.process(try keyEvent(36))
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 2)
    }

    func testStopIsIdempotentLateDeliveryDroppedAndProcessPassthrough() async throws {
        let rule = try remapRule(triggerKey: 36, targetKey: 30)
        let fixture = makeFixture(rules: [rule])
        try await fixture.engine.activate()

        // 投递通路：真实事件经订阅回调处理后交付输出出口。
        fixture.delivery.push(try keyEvent(36))
        XCTAssertEqual(fixture.outputs.events.count, 1)
        XCTAssertEqual(
            fixture.outputs.events[0].payload,
            .key(keyCode: 30, modifiers: [])
        )

        fixture.engine.stop()
        fixture.engine.stop()
        XCTAssertEqual(fixture.delivery.unsubscribeCount, 1, "停用幂等：只退订一次")
        XCTAssertEqual(fixture.engine.activeSubscriptionCount, 0)
        XCTAssertFalse(fixture.engine.isActive)

        // 处理面直通：停后不产出动作、命中计数冻结。
        let late = try keyEvent(36)
        XCTAssertEqual(fixture.engine.process(late), [late])
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 1)

        // 投递面迟到事件（退订后在途回调）：不产出动作，只丢弃计数。
        fixture.delivery.push(try keyEvent(36))
        XCTAssertEqual(fixture.outputs.events.count, 1, "迟到事件不得经出口产出")
        XCTAssertEqual(fixture.engine.healthSnapshot().droppedLateEventCount, 1)
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 1)

        // 重新激活可再次订阅生效。
        try await fixture.engine.activate()
        XCTAssertEqual(fixture.delivery.subscribeCount, 2)
        fixture.delivery.push(try keyEvent(36))
        XCTAssertEqual(fixture.outputs.events.count, 2)
    }

    func testHealthSnapshotAccumulatesAndResetClearsCountsButKeepsRules() async throws {
        let remap = try remapRule(triggerKey: 36, targetKey: 30)
        let suppress = try InputEnhancerRule(
            matcher: try .key(keyCode: 43), action: .suppress
        )
        let scale = try InputEnhancerRule(
            matcher: try .scroll(direction: .any),
            action: try .scrollScale(multiplier: 2, clampMin: -10, clampMax: 10)
        )
        let fixture = makeFixture(rules: [remap, suppress, scale])
        try await fixture.engine.activate()

        _ = fixture.engine.process(try keyEvent(36)) // hit
        _ = fixture.engine.process(try keyEvent(36, synthetic: true)) // filtered
        _ = fixture.engine.process(try keyEvent(43)) // hit + suppressed
        _ = fixture.engine.process(try scrollEvent(deltaY: 8)) // hit + clamp overflow
        _ = fixture.engine.process(try keyEvent(99)) // passthrough

        var health = fixture.engine.healthSnapshot()
        XCTAssertEqual(health.ruleCount, 3)
        XCTAssertEqual(health.hitCount, 3)
        XCTAssertEqual(health.filteredSyntheticCount, 1)
        XCTAssertEqual(health.suppressedEventCount, 1)
        XCTAssertEqual(health.clampOverflowCount, 1)
        XCTAssertEqual(health.droppedLateEventCount, 0)
        XCTAssertEqual(health.subscriptionCount, 1)
        XCTAssertEqual(health.status, .active)
        XCTAssertNil(health.diagnosticCategory)

        fixture.engine.resetHealth()
        health = fixture.engine.healthSnapshot()
        XCTAssertEqual(health.ruleCount, 3, "重置不改变规则本身")
        XCTAssertEqual(health.hitCount, 0)
        XCTAssertEqual(health.filteredSyntheticCount, 0)
        XCTAssertEqual(health.suppressedEventCount, 0)
        XCTAssertEqual(health.clampOverflowCount, 0)
        XCTAssertEqual(health.subscriptionCount, 1, "重置不改变激活订阅状态")
        XCTAssertEqual(health.status, .active)

        // 规则完好：重置后仍可命中。
        _ = fixture.engine.process(try keyEvent(36))
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 1)
    }

    func testHealthAndResetHandlersReturnSnapshots() async throws {
        let rule = try remapRule(triggerKey: 36, targetKey: 30)
        let fixture = makeFixture(rules: [rule])
        try await fixture.engine.activate()
        _ = fixture.engine.process(try keyEvent(36))
        _ = fixture.engine.process(try keyEvent(36, synthetic: true))

        let context = try OperationContextFixture.makeContext()
        let healthHandler = InputEnhancerHealthHandler(engine: fixture.engine)
        let snapshot = try await healthHandler.execute(
            InputEnhancerHealthInput(), context: context
        )
        XCTAssertEqual(snapshot.ruleCount, 1)
        XCTAssertEqual(snapshot.hitCount, 1)
        XCTAssertEqual(snapshot.filteredSyntheticCount, 1)

        let resetHandler = InputEnhancerResetHealthHandler(engine: fixture.engine)
        let resetSnapshot = try await resetHandler.execute(
            InputEnhancerResetHealthInput(), context: context
        )
        XCTAssertEqual(resetSnapshot.hitCount, 0)
        XCTAssertEqual(resetSnapshot.filteredSyntheticCount, 0)
        XCTAssertEqual(resetSnapshot.ruleCount, 1, "重置不改变规则")
        XCTAssertEqual(resetSnapshot.status, .active)

        // 重置后规则仍生效。
        _ = fixture.engine.process(try keyEvent(36))
        XCTAssertEqual(fixture.engine.healthSnapshot().hitCount, 1)
    }

    // MARK: - 设置解码

    func testSettingsDecodeRoundTripAndDefaults() throws {
        let settings = InputEnhancerSettings(
            enabled: true,
            rules: [
                try remapRule(
                    triggerKey: 36, triggerModifiers: [.command],
                    targetKey: 30, targetModifiers: [.command, .shift]
                ),
                try InputEnhancerRule(
                    matcher: try .mouse(button: .right, phase: .down),
                    action: try .shortcut(keyCode: 33, modifiers: [.command])
                ),
                try InputEnhancerRule(
                    matcher: try .scroll(direction: .verticalPositive),
                    action: try .scrollScale(multiplier: 2.5, clampMin: -120, clampMax: 120)
                ),
                try InputEnhancerRule(
                    matcher: try .key(keyCode: 43),
                    action: .suppress
                ),
                try InputEnhancerRule(
                    matcher: try .mouse(
                        button: try InputEnhancerMouseButton(code: 3), phase: .up
                    ),
                    action: try .shortcut(keyCode: 46)
                )
            ]
        )
        let decoded = try InputEnhancerSettings(json: settings.jsonValue)
        XCTAssertEqual(decoded, settings, "设置 JSON 往返解码等值")

        // 缺省形态：空对象 → 启用 + 空规则（schema default 口径）。
        let defaults = try InputEnhancerSettings(json: .object([:]))
        XCTAssertEqual(defaults, .defaults)
        XCTAssertTrue(defaults.enabled)
        XCTAssertTrue(defaults.rules.isEmpty)

        // 总开关关闭形态保留。
        let disabledJSON = settingsJSON(rules: [], enabled: false)
        let disabled = try InputEnhancerSettings(json: disabledJSON)
        XCTAssertFalse(disabled.enabled)
    }

    func testSettingsDecodeRejectsInvalidRulesWholeWithIndex() throws {
        let validRule = ruleJSON(
            matcher: keyMatcherJSON(36, ["command"]),
            action: remapActionJSON(30, ["command"])
        )
        func scrollScaleJSON(multiplier: JSONValue, clampMin: JSONValue, clampMax: JSONValue) -> JSONValue {
            .object([
                "kind": .string("scrollScale"),
                "multiplier": multiplier,
                "clampMin": clampMin,
                "clampMax": clampMax
            ])
        }
        let scrollMatcher = JSONValue.object([
            "kind": .string("scroll"),
            "direction": .string("any"),
            "modifiers": .array([])
        ])

        // 坏倍率出现在第二条 → 整单拒绝且定位索引 1。
        assertSettingsRejected(
            "坏倍率（零）",
            json: settingsJSON(rules: [
                validRule,
                ruleJSON(
                    matcher: scrollMatcher,
                    action: scrollScaleJSON(
                        multiplier: try doubleJSON(0),
                        clampMin: intJSON(-10), clampMax: intJSON(10)
                    )
                ),
                validRule
            ]),
            expectedIndex: 1
        )
        assertSettingsRejected(
            "坏倍率（字符串）",
            json: settingsJSON(rules: [
                ruleJSON(
                    matcher: scrollMatcher,
                    action: scrollScaleJSON(
                        multiplier: .string("2"),
                        clampMin: intJSON(-10), clampMax: intJSON(10)
                    )
                )
            ]),
            expectedIndex: 0
        )

        // 非法钳制：下界大于上界。
        assertSettingsRejected(
            "非法钳制界",
            json: settingsJSON(rules: [
                ruleJSON(
                    matcher: scrollMatcher,
                    action: scrollScaleJSON(
                        multiplier: try doubleJSON(2),
                        clampMin: intJSON(10), clampMax: intJSON(-10)
                    )
                )
            ]),
            expectedIndex: 0
        )

        // 未知动作种类。
        assertSettingsRejected(
            "未知动作种类",
            json: settingsJSON(rules: [
                validRule,
                ruleJSON(
                    matcher: keyMatcherJSON(36),
                    action: .object(["kind": .string("explode")])
                )
            ]),
            expectedIndex: 1
        )

        // 未知修饰键名、负键码、组合非法、未知匹配器种类各成表项。
        assertSettingsRejected(
            "未知修饰键名",
            json: settingsJSON(rules: [
                ruleJSON(
                    matcher: keyMatcherJSON(36, ["hyper"]),
                    action: remapActionJSON(30)
                )
            ]),
            expectedIndex: 0
        )
        assertSettingsRejected(
            "匹配器负键码",
            json: settingsJSON(rules: [
                ruleJSON(
                    matcher: keyMatcherJSON(-1),
                    action: remapActionJSON(30)
                )
            ]),
            expectedIndex: 0
        )
        assertSettingsRejected(
            "滚动匹配器配重映射动作",
            json: settingsJSON(rules: [
                ruleJSON(matcher: scrollMatcher, action: remapActionJSON(30))
            ]),
            expectedIndex: 0
        )
        assertSettingsRejected(
            "未知 matcher.kind",
            json: settingsJSON(rules: [
                ruleJSON(
                    matcher: .object(["kind": .string("gesture")]),
                    action: remapActionJSON(30)
                )
            ]),
            expectedIndex: 0
        )
        assertSettingsRejected(
            "规则对象缺 action",
            json: settingsJSON(rules: [
                .object(["matcher": keyMatcherJSON(36)])
            ]),
            expectedIndex: 0
        )
    }

    // MARK: - 清单与模块

    func testManifestPassesValidatorAndDeclaresCapabilityAndCommands() throws {
        let issues = ManifestValidator.validateManifest(
            InputEnhancerManifestBuilder.manifestJSON()
        )
        XCTAssertTrue(issues.isEmpty, "清单应经 ManifestValidator 全量通过：\(issues)")

        let manifest = try InputEnhancerManifestBuilder.manifest()
        XCTAssertEqual(manifest.id.rawValue, InputEnhancerManifestBuilder.pluginIDRaw)
        XCTAssertEqual(
            manifest.capabilities.map(\.id.rawValue),
            [InputEnhancerManifestBuilder.capabilityIDRaw],
            "清单必须声明 input.observe 能力"
        )
        XCTAssertEqual(
            Set(manifest.contributions.commands.map(\.id.rawValue)),
            [
                InputEnhancerManifestBuilder.healthCommandIDRaw,
                InputEnhancerManifestBuilder.resetHealthCommandIDRaw
            ]
        )
        XCTAssertEqual(
            manifest.contributions.settings.first?.route,
            InputEnhancerManifestBuilder.settingsRouteRaw
        )
    }

    func testModuleRegistersHealthAndResetCommands() throws {
        let fixture = makeFixture(rules: [])
        let module = try InputEnhancerPluginModule(engine: fixture.engine)
        let registrar = RegistrarDouble()
        try module.register(in: registrar)

        XCTAssertEqual(registrar.commands.count, 2)
        XCTAssertEqual(
            registrar.commands.map(\.commandID.rawValue),
            [
                InputEnhancerManifestBuilder.healthCommandIDRaw,
                InputEnhancerManifestBuilder.resetHealthCommandIDRaw
            ]
        )
        XCTAssertEqual(registrar.commands[0].effect, .pure)
        XCTAssertEqual(registrar.commands[1].effect, .localMutation)
        XCTAssertTrue(registrar.services.isEmpty)
    }

    // MARK: - 原生插件生命周期

    private func makePluginContext(
        settingsValues: JSONValue, scope: ScopeDouble
    ) throws -> PluginContextDouble {
        let route = try SettingsRoute(InputEnhancerManifestBuilder.settingsRouteRaw)
        return PluginContextDouble(
            identity: PluginIdentity(
                pluginID: try PluginID(InputEnhancerManifestBuilder.pluginIDRaw),
                pluginVersion: try SemanticVersion(parsing: "1.0.0")
            ),
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-a"),
                generation: try GenerationID("gen-a")
            ),
            settings: SettingsDouble(route: route, revision: 1, values: settingsValues),
            services: ServiceClientsDouble(),
            scope: scope,
            nativeLifecycle: nil
        )
    }

    func testNativePluginEnabledSettingsActivatesEngineAndDeactivateStops() async throws {
        let settings = InputEnhancerSettings(
            enabled: true,
            rules: [try remapRule(triggerKey: 36, targetKey: 30)]
        )
        let fixture = makeFixture(rules: [])
        let plugin = InputEnhancerNativePlugin(engine: fixture.engine)
        let scope = ScopeDouble()
        let context = try makePluginContext(
            settingsValues: settings.jsonValue, scope: scope
        )

        try await plugin.activate(context: context)
        XCTAssertTrue(fixture.engine.isActive)
        XCTAssertEqual(fixture.delivery.subscribeCount, 1)
        XCTAssertEqual(fixture.engine.ruleCount, 1, "激活应以设置快照替换规则集")
        let trackedTokens = await scope.tokens
        XCTAssertEqual(trackedTokens.count, 1)

        fixture.delivery.push(try keyEvent(36))
        XCTAssertEqual(fixture.outputs.events.count, 1)
        XCTAssertEqual(
            fixture.outputs.events[0].payload,
            .key(keyCode: 30, modifiers: [])
        )

        await plugin.deactivate(reason: .disabled)
        XCTAssertFalse(fixture.engine.isActive)
        XCTAssertEqual(fixture.delivery.unsubscribeCount, 1)
        XCTAssertTrue(plugin.trackedTokens.isEmpty)
        XCTAssertEqual(plugin.deactivationReasons, [.disabled])

        // 停用幂等：重复调用不重复退订。
        await plugin.deactivate(reason: .idle)
        XCTAssertEqual(fixture.delivery.unsubscribeCount, 1)
        XCTAssertEqual(plugin.deactivationReasons, [.disabled, .idle])
    }

    func testNativePluginDisabledSettingsKeepsEngineStopped() async throws {
        let settings = InputEnhancerSettings(
            enabled: false,
            rules: [try remapRule(triggerKey: 36, targetKey: 30)]
        )
        let fixture = makeFixture(rules: [])
        let plugin = InputEnhancerNativePlugin(engine: fixture.engine)
        let context = try makePluginContext(
            settingsValues: settings.jsonValue, scope: ScopeDouble()
        )

        try await plugin.activate(context: context)
        XCTAssertFalse(fixture.engine.isActive)
        XCTAssertEqual(fixture.delivery.subscribeCount, 0, "总开关关闭不得订阅")
        XCTAssertEqual(fixture.engine.ruleCount, 1, "规则仍自设置灌入（待启用时生效）")

        let event = try keyEvent(36)
        XCTAssertEqual(fixture.engine.process(event), [event])
    }

    func testNativePluginActivationRejectedWhenPermissionDenied() async throws {
        let settings = InputEnhancerSettings(
            enabled: true,
            rules: [try remapRule(triggerKey: 36, targetKey: 30)]
        )
        let fixture = makeFixture(rules: [], status: .denied)
        let plugin = InputEnhancerNativePlugin(engine: fixture.engine)
        let context = try makePluginContext(
            settingsValues: settings.jsonValue, scope: ScopeDouble()
        )

        do {
            try await plugin.activate(context: context)
            XCTFail("权限未授予时激活必须结构化拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied)
        }
        XCTAssertEqual(fixture.delivery.subscribeCount, 0)
        XCTAssertFalse(fixture.engine.isActive)
    }

    // MARK: - 资源计数归零

    func testResourceCounterReturnsToZeroAfterStop() async throws {
        let counter = ResourceCounter()
        let rule = try remapRule(triggerKey: 36, targetKey: 30)
        let fixture = makeFixture(rules: [rule], counter: counter)

        try await fixture.engine.activate()
        XCTAssertEqual(counter.activeCount(.subscription), 1)

        fixture.engine.stop()
        XCTAssertEqual(counter.activeCount(.subscription), 0)
        XCTAssertEqual(counter.totalActiveCount, 0)
        XCTAssertTrue(counter.inspectLeaks().isEmpty)
        try counter.assertNoLeaks()
    }
}
