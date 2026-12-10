//
// CapabilityAuthorizationRouterTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T25 能力授权与代理路由单元测试（docs/plugin-implementation-tasks.md
// T25；docs/plugin-sdk-protocol.md 第 4、8、8.1、9、12 节）：
// - 权限交集与防放大：Caller 仅声明只读而 Provider 拥有写 → 经服务
//   委托请求写能力被拒绝（permissionDenied），交集内只读放行；
// - 清单未声明能力拒绝；系统授权未批准/中途撤回拒绝；
// - 宿主权威身份防伪造：外部负载伪造另一高权限插件操作/代次时，
//   路由仍以宿主注入调用者身份裁决并拒绝；
// - 子操作预算裁剪（子期限 ≤ 父期限）与父操作取消级联停止阻塞在
//   TaskBarrier 的能力后端；结尾 ResourceCounter.assertNoLeaks() 归零。
// 时间推进全部使用 T07 TestKit VirtualClock / TaskBarrier，
// 严禁真实 Task.sleep 与轮询。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - T25 辅助（独立命名，避免与既有测试文件冲突）

/// T25 虚拟时钟期限句柄。
private struct T25DeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle
    func cancel() { timer.cancel() }
}

/// T25 VirtualClock → OperationClock 适配器。
private struct T25VirtualOperationClock: OperationClock {
    let clock: VirtualClock
    var nowMilliseconds: Int64 { clock.currentMilliseconds }
    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T25DeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

/// T25 协调器观察者：事件记录 + ResourceCounter 记账。
private final class T25RecordingObserver: OperationCoordinatorObserver, @unchecked Sendable {
    let counter: ResourceCounter
    private let lock = NSLock()
    private var started: [OperationSnapshot] = []
    private var committed: [OperationTerminalSnapshot] = []

    init(counter: ResourceCounter) { self.counter = counter }

    func startedSnapshots() -> [OperationSnapshot] {
        lock.lock(); defer { lock.unlock() }; return started
    }

    func operationDidStart(_ snapshot: OperationSnapshot) {
        lock.lock(); started.append(snapshot); lock.unlock()
        counter.acquire(.task, identifier: snapshot.operationID.rawValue)
    }

    func operationDidCommitTerminal(_ snapshot: OperationTerminalSnapshot) {
        lock.lock(); committed.append(snapshot); lock.unlock()
        counter.release(.task, identifier: snapshot.operationID.rawValue)
    }
}

/// T25 操作 ID 工厂：宿主生成全局唯一操作 ID。
private final class T25OperationIDFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() throws -> OperationID {
        lock.lock(); count += 1; let n = count; lock.unlock()
        return try OperationID("op-t25-\(n)")
    }
}

/// T25 假系统授权策略：内存批准集合 + 目的地作用域 + 手动撤回。
private actor T25FakeSystemPolicy: SystemPermissionPolicy {
    private var approved: Set<String> = []
    private var destinationAllowLists: [String: Set<String>] = [:]
    private var handlers: [@Sendable (CapabilityID) -> Void] = []

    private func key(_ capability: CapabilityID, _ caller: PluginID) -> String {
        "\(caller.rawValue)|\(capability.rawValue)"
    }

    func grant(_ capability: CapabilityID, for caller: PluginID) {
        approved.insert(key(capability, caller))
    }

    func deny(_ capability: CapabilityID, for caller: PluginID) {
        approved.remove(key(capability, caller))
    }

    func setAllowedDestinations(
        _ destinations: Set<String>?, for capability: CapabilityID, caller: PluginID
    ) {
        let k = key(capability, caller)
        if let destinations { destinationAllowLists[k] = destinations }
        else { destinationAllowLists.removeValue(forKey: k) }
    }

    func isApproved(_ capability: CapabilityID, for caller: PluginID) async -> Bool {
        approved.contains(key(capability, caller))
    }

    func approvedDestinations(
        for capability: CapabilityID, caller: PluginID
    ) async -> Set<String>? {
        destinationAllowLists[key(capability, caller)]
    }

    func registerRevocationHandler(
        _ handler: @Sendable @escaping (CapabilityID) -> Void
    ) async {
        handlers.append(handler)
    }

    /// 触发撤回回调（模拟系统权限中途撤回）。
    func revoke(_ capability: CapabilityID) {
        for handler in handlers { handler(capability) }
    }
}

/// T25 计数回显后端：记录调用次数并返回预置输出。
private final class T25CountingEchoBackend: CapabilityBackendHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    let output: JSONValue

    init(output: JSONValue) { self.output = output }

    var callCount: Int {
        lock.lock(); defer { lock.unlock() }; return calls
    }

    func handle(
        capability: CapabilityID, input: JSONValue, context: CapabilityBackendContext
    ) async throws -> JSONValue {
        lock.lock(); calls += 1; lock.unlock()
        try context.checkCancellation()
        return output
    }
}

/// T25 屏障阻塞后端：挂起在 TaskBarrier（模拟等待能力回调），
/// 任务取消时确定性唤醒。
private struct T25BarrierBackend: CapabilityBackendHandler, Sendable {
    let barrier: TaskBarrier
    let output: JSONValue

    func handle(
        capability: CapabilityID, input: JSONValue, context: CapabilityBackendContext
    ) async throws -> JSONValue {
        try await barrier.arriveAndWait(at: "backend")
        try context.checkCancellation()
        return output
    }
}

/// T25 清单夹具：最小有效 inProcess 清单 + 能力声明。
private enum T25Manifests {
    static func make(
        pluginID: String,
        capabilities: [(id: String, purpose: String)] = []
    ) throws -> PluginManifest {
        let capsJSON = capabilities.map { cap in
            "{\"id\": \"\(cap.id)\", \"purpose\": \"\(cap.purpose)\"}"
        }.joined(separator: ",\n")
        let json = """
        {
          "manifestVersion": 1,
          "id": "\(pluginID)",
          "name": "\(pluginID)",
          "version": "1.0.0",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": {
            "mode": "inProcess",
            "module": "T25TestModule",
            "entrySymbol": "t25_test_entry"
          },
          "capabilities": [\(capsJSON)]
        }
        """
        let issues = ManifestValidator.validateManifest(json)
        XCTAssertTrue(issues.isEmpty, "夹具清单应通过校验：\(issues)")
        return try PluginManifest(json: StrictJSON.parse(json), path: .root)
    }
}

// MARK: - T25 测试栈

private struct T25Stack {
    let clock: VirtualClock
    let counter: ResourceCounter
    let observer: T25RecordingObserver
    let coordinator: OperationCoordinator
    let catalog: PluginCatalog
    let policy: T25FakeSystemPolicy
    let backends: CapabilityBackendRegistry
    let router: CapabilityAuthorizationRouter
    let idFactory: T25OperationIDFactory
    let sessionID: SessionID
}

@MainActor
final class CapabilityAuthorizationRouterTests: XCTestCase {
    // MARK: 夹具

    private func makeStack(manifests: [PluginManifest]) throws -> T25Stack {
        let catalog = try PluginCatalog(manifests: manifests)
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = T25RecordingObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: T25VirtualOperationClock(clock: clock), observer: observer
        )
        let policy = T25FakeSystemPolicy()
        let backends = CapabilityBackendRegistry()
        let idFactory = T25OperationIDFactory()
        let sessionID = try SessionID("session-t25")
        let router = CapabilityAuthorizationRouter(
            catalog: catalog,
            operations: coordinator,
            sessionID: sessionID,
            operationIDFactory: { try idFactory.next() },
            systemPolicy: policy,
            backends: backends
        )
        return T25Stack(
            clock: clock, counter: counter, observer: observer,
            coordinator: coordinator, catalog: catalog, policy: policy,
            backends: backends, router: router, idFactory: idFactory,
            sessionID: sessionID
        )
    }

    private func startParent(
        _ stack: T25Stack,
        operationRaw: String,
        pluginRaw: String,
        generationRaw: String = "gen-a",
        budgetMs: Int64 = 10_000
    ) throws -> ManagedOperation<JSONValue> {
        try stack.coordinator.start(
            operationID: try OperationID(operationRaw),
            pluginID: try PluginID(pluginRaw),
            generation: try GenerationID(generationRaw),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: budgetMs
        )
    }

    private func callerIdentity(
        pluginRaw: String, operationRaw: String, generationRaw: String = "gen-a"
    ) throws -> CapabilityCallerIdentity {
        CapabilityCallerIdentity(
            callerPluginID: try PluginID(pluginRaw),
            generation: try GenerationID(generationRaw),
            callerOperationID: try OperationID(operationRaw)
        )
    }

    private func capabilityDef(_ raw: String, effect: EffectKind = .pure) throws -> CapabilityDefinition {
        try CapabilityDefinition(
            capabilityID: try CapabilityID(raw),
            purpose: "T25 测试用途",
            effect: effect
        )
    }

    private func assertKind(
        _ error: Error, _ kind: PlatformErrorKind, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let pluginError = error as? PluginError else {
            XCTFail("\(message)：非 PluginError：\(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(pluginError.kind, kind, "\(message)：\(pluginError)", file: file, line: line)
    }

    // MARK: 交集授权与防放大

    func testDelegatedWriteDeniedAndReadAllowed() async throws {
        let caller = try T25Manifests.make(
            pluginID: "com.example.caller",
            capabilities: [(id: "clipboard.read", purpose: "读取剪贴板")]
        )
        let provider = try T25Manifests.make(
            pluginID: "com.example.provider",
            capabilities: [
                (id: "clipboard.read", purpose: "读取剪贴板"),
                (id: "clipboard.write", purpose: "写入剪贴板")
            ]
        )
        let stack = try makeStack(manifests: [caller, provider])
        await stack.router.observeRevocations()

        let readBackend = T25CountingEchoBackend(output: .string("read-ok"))
        let writeBackend = T25CountingEchoBackend(output: .string("write-ok"))
        stack.backends.register(try CapabilityID("clipboard.read"), handler: readBackend)
        stack.backends.register(try CapabilityID("clipboard.write"), handler: writeBackend)

        let callerPlugin = try PluginID("com.example.caller")
        await stack.policy.grant(try CapabilityID("clipboard.read"), for: callerPlugin)
        await stack.policy.grant(try CapabilityID("clipboard.write"), for: callerPlugin)

        let parent = try startParent(stack, operationRaw: "op-parent-1", pluginRaw: "com.example.caller")
        let callerID = try callerIdentity(pluginRaw: "com.example.caller", operationRaw: "op-parent-1")
        let delegation = CapabilityDelegation(providerPluginID: try PluginID("com.example.provider"))

        // 经服务委托请求写能力：调用方仅声明只读 → 拒绝（防放大），后端绝不执行。
        do {
            _ = try await stack.router.request(
                definition: try capabilityDef("clipboard.write", effect: .localMutation),
                input: .object([:]),
                caller: callerID,
                delegation: delegation,
                parentRemainingBudgetMs: parent.remainingBudgetMilliseconds
            )
            XCTFail("委托写能力应被拒绝（调用方未声明写权限）")
        } catch {
            assertKind(error, .permissionDenied, "委托写能力拒绝")
        }
        XCTAssertEqual(writeBackend.callCount, 0, "拒绝的请求不得触达后端")

        // 交集内只读：委托与直接调用均放行。
        let delegatedRead = try await stack.router.request(
            definition: try capabilityDef("clipboard.read"),
            input: .object([:]),
            caller: callerID,
            delegation: delegation,
            parentRemainingBudgetMs: parent.remainingBudgetMilliseconds
        )
        XCTAssertEqual(delegatedRead, .string("read-ok"), "交集内只读委托应放行")
        let directRead = try await stack.router.request(
            definition: try capabilityDef("clipboard.read"),
            input: .object([:]),
            caller: callerID,
            parentRemainingBudgetMs: parent.remainingBudgetMilliseconds
        )
        XCTAssertEqual(directRead, .string("read-ok"), "直接只读请求应放行")
        XCTAssertEqual(readBackend.callCount, 2, "两次只读请求均应触达后端")

        XCTAssertTrue(parent.complete(.null), "父操作提交成功终态")
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0, "全部子操作已收敛")
        XCTAssertEqual(stack.router.inflightCount, 0, "在途表归零")
        try stack.counter.assertNoLeaks()
    }

    // MARK: 未声明与系统拒绝

    func testUndeclaredCapabilityRejected() async throws {
        let caller = try T25Manifests.make(
            pluginID: "com.example.caller",
            capabilities: [(id: "clipboard.read", purpose: "读取剪贴板")]
        )
        let stack = try makeStack(manifests: [caller])
        let backend = T25CountingEchoBackend(output: .string("never"))
        stack.backends.register(try CapabilityID("clipboard.write"), handler: backend)
        await stack.policy.grant(
            try CapabilityID("clipboard.write"), for: try PluginID("com.example.caller")
        )
        let parent = try startParent(stack, operationRaw: "op-parent-2", pluginRaw: "com.example.caller")
        let callerID = try callerIdentity(pluginRaw: "com.example.caller", operationRaw: "op-parent-2")

        do {
            _ = try await stack.router.request(
                definition: try capabilityDef("clipboard.write"),
                input: .object([:]),
                caller: callerID,
                parentRemainingBudgetMs: parent.remainingBudgetMilliseconds
            )
            XCTFail("清单未声明能力应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "未声明能力拒绝")
        }
        XCTAssertEqual(backend.callCount, 0, "拒绝的请求不得触达后端")

        XCTAssertTrue(parent.complete(.null))
        try stack.counter.assertNoLeaks()
    }

    func testSystemDeniedAndMidflightRevocation() async throws {
        let caller = try T25Manifests.make(
            pluginID: "com.example.caller",
            capabilities: [(id: "clipboard.read", purpose: "读取剪贴板")]
        )
        let stack = try makeStack(manifests: [caller])
        await stack.router.observeRevocations()
        let backend = T25CountingEchoBackend(output: .string("read-ok"))
        stack.backends.register(try CapabilityID("clipboard.read"), handler: backend)
        let parent = try startParent(stack, operationRaw: "op-parent-3", pluginRaw: "com.example.caller")
        let callerID = try callerIdentity(pluginRaw: "com.example.caller", operationRaw: "op-parent-3")

        // 系统未批准 → 直接拒绝。
        do {
            _ = try await stack.router.request(
                definition: try capabilityDef("clipboard.read"),
                input: .object([:]),
                caller: callerID,
                parentRemainingBudgetMs: parent.remainingBudgetMilliseconds
            )
            XCTFail("系统未批准应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "系统未批准拒绝")
        }
        XCTAssertEqual(backend.callCount, 0)

        // 批准后发起阻塞请求，中途撤回 → permissionDenied。
        await stack.policy.grant(
            try CapabilityID("clipboard.read"), for: try PluginID("com.example.caller")
        )
        let barrier = TaskBarrier(name: "t25-revoke")
        stack.backends.register(
            try CapabilityID("clipboard.read"),
            handler: T25BarrierBackend(barrier: barrier, output: .string("late"))
        )
        let revokeDef = try capabilityDef("clipboard.read")
        let revokeCaller = callerID
        let revokeBudget = parent.remainingBudgetMilliseconds
        let requestTask = Task<JSONValue, Error> {
            try await stack.router.request(
                definition: revokeDef,
                input: .object([:]),
                caller: revokeCaller,
                parentRemainingBudgetMs: revokeBudget
            )
        }
        try await barrier.waitForArrivals(1, at: "backend")
        await stack.policy.revoke(try CapabilityID("clipboard.read"))
        do {
            _ = try await requestTask.value
            XCTFail("撤回后请求应抛 permissionDenied")
        } catch {
            assertKind(error, .permissionDenied, "中途撤回应拒绝")
        }
        XCTAssertEqual(stack.router.inflightCount, 0, "撤回后在途表归零")

        XCTAssertTrue(parent.complete(.null))
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0)
        try stack.counter.assertNoLeaks()
    }

    // MARK: 权威身份防伪造

    func testForgedWireIdentityRejected() async throws {
        let lowPriv = try T25Manifests.make(
            pluginID: "com.example.low",
            capabilities: [(id: "clipboard.read", purpose: "读取剪贴板")]
        )
        let highPriv = try T25Manifests.make(
            pluginID: "com.example.high",
            capabilities: [
                (id: "clipboard.read", purpose: "读取剪贴板"),
                (id: "clipboard.write", purpose: "写入剪贴板")
            ]
        )
        let stack = try makeStack(manifests: [lowPriv, highPriv])
        let writeBackend = T25CountingEchoBackend(output: .string("write-ok"))
        stack.backends.register(try CapabilityID("clipboard.write"), handler: writeBackend)
        await stack.policy.grant(
            try CapabilityID("clipboard.write"), for: try PluginID("com.example.low")
        )
        await stack.policy.grant(
            try CapabilityID("clipboard.write"), for: try PluginID("com.example.high")
        )
        // 高权限插件的父操作真实存在，但调用者身份是低权限插件。
        let victimParent: ManagedOperation<JSONValue> = try stack.coordinator.start(
            operationID: try OperationID("op-victim"),
            pluginID: try PluginID("com.example.high"),
            generation: try GenerationID("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        let lowCaller = try callerIdentity(pluginRaw: "com.example.low", operationRaw: "op-low")
        let lowParent = try startParent(stack, operationRaw: "op-low", pluginRaw: "com.example.low")

        func wireContext(
            operationRaw: String, generationRaw: String = "gen-a"
        ) throws -> OperationWireContext {
            OperationWireContext(
                sessionID: try SessionID("session-t25"),
                generation: try GenerationID(generationRaw),
                operationID: try OperationID(operationRaw),
                remainingBudgetMs: 10_000
            )
        }
        func wireParams(operationRaw: String, generationRaw: String = "gen-a") throws -> CapabilityRequestParams {
            let object: JSONValue = .object([
                "context": .object([
                    "sessionID": .string("session-t25"),
                    "generation": .string(generationRaw),
                    "operationID": .string(operationRaw),
                    "remainingBudgetMs": .number(.int(10_000))
                ]),
                "capabilityID": .string("clipboard.write"),
                "input": .object([:])
            ])
            return try CapabilityRequestParams(json: object, path: .root)
        }

        // 伪造操作标识（声称高权限插件操作）→ 拒绝。
        do {
            _ = try await stack.router.handleWireRequest(
                try wireParams(operationRaw: "op-victim"),
                definition: try capabilityDef("clipboard.write"),
                caller: lowCaller
            )
            XCTFail("伪造操作标识应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "伪造操作标识拒绝")
        }
        // 伪造代次 → staleGeneration。
        do {
            _ = try await stack.router.handleWireRequest(
                try wireParams(operationRaw: "op-low", generationRaw: "gen-forged"),
                definition: try capabilityDef("clipboard.write"),
                caller: lowCaller
            )
            XCTFail("伪造代次应被拒绝")
        } catch {
            assertKind(error, .staleGeneration, "伪造代次拒绝")
        }
        // 线上 context 一致但调用方清单未声明写 → 仍以宿主身份拒绝。
        _ = try wireContext(operationRaw: "op-low")
        do {
            _ = try await stack.router.handleWireRequest(
                try wireParams(operationRaw: "op-low"),
                definition: try capabilityDef("clipboard.write"),
                caller: lowCaller
            )
            XCTFail("低权限调用方请求写能力应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "宿主身份裁决拒绝")
        }
        XCTAssertEqual(writeBackend.callCount, 0, "伪造请求不得触达后端")

        XCTAssertTrue(victimParent.complete(.null))
        XCTAssertTrue(lowParent.cancel(reason: "测试清理：低权限父操作收敛"))
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0, "全部父操作已收敛")
        // 此测试仅断言拒绝路径不创建孤儿子操作。
        XCTAssertEqual(stack.router.inflightCount, 0, "拒绝路径不留存在途子操作")
        try stack.counter.assertNoLeaks()
    }

    // MARK: 预算裁剪

    func testChildBudgetTrimmed() async throws {
        let caller = try T25Manifests.make(
            pluginID: "com.example.caller",
            capabilities: [(id: "clipboard.read", purpose: "读取剪贴板")]
        )
        let stack = try makeStack(manifests: [caller])
        stack.backends.register(
            try CapabilityID("clipboard.read"),
            handler: T25CountingEchoBackend(output: .string("ok"))
        )
        await stack.policy.grant(
            try CapabilityID("clipboard.read"), for: try PluginID("com.example.caller")
        )
        let parent = try startParent(
            stack, operationRaw: "op-parent-5", pluginRaw: "com.example.caller", budgetMs: 10_000
        )
        let callerID = try callerIdentity(pluginRaw: "com.example.caller", operationRaw: "op-parent-5")

        // 申请 60 秒远超父剩余 10 秒：子期限必须被裁剪到父期限内。
        _ = try await stack.router.request(
            definition: try capabilityDef("clipboard.read"),
            input: .object([:]),
            caller: callerID,
            requestedBudgetMs: 60_000,
            parentRemainingBudgetMs: parent.remainingBudgetMilliseconds
        )
        let snapshots = stack.observer.startedSnapshots()
        guard let parentSnap = snapshots.first(where: { $0.operationID == parent.operationID }) else {
            XCTFail("缺少父操作登记快照"); return
        }
        let children = snapshots.filter { $0.parentOperationID == parent.operationID }
        XCTAssertEqual(children.count, 1, "应创建恰好一个代理子操作")
        guard let child = children.first else { return }
        XCTAssertLessThanOrEqual(
            child.deadlineMilliseconds, parentSnap.deadlineMilliseconds, "子期限不得超过父期限"
        )
        XCTAssertLessThanOrEqual(
            child.grantedBudgetMilliseconds, parentSnap.grantedBudgetMilliseconds, "子预算不得重置放大"
        )

        XCTAssertTrue(parent.complete(.null))
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0)
        try stack.counter.assertNoLeaks()
    }

    // MARK: 父取消级联

    func testParentCancelCascadesToBarrierBackend() async throws {
        let caller = try T25Manifests.make(
            pluginID: "com.example.caller",
            capabilities: [(id: "clipboard.read", purpose: "读取剪贴板")]
        )
        let stack = try makeStack(manifests: [caller])
        await stack.policy.grant(
            try CapabilityID("clipboard.read"), for: try PluginID("com.example.caller")
        )
        let barrier = TaskBarrier(name: "t25-cancel")
        stack.backends.register(
            try CapabilityID("clipboard.read"),
            handler: T25BarrierBackend(barrier: barrier, output: .string("late"))
        )
        let parent = try startParent(stack, operationRaw: "op-parent-6", pluginRaw: "com.example.caller")
        let cancelDef = try capabilityDef("clipboard.read")
        let cancelCaller = try callerIdentity(pluginRaw: "com.example.caller", operationRaw: "op-parent-6")
        let cancelBudget = parent.remainingBudgetMilliseconds

        let requestTask = Task<JSONValue, Error> {
            try await stack.router.request(
                definition: cancelDef,
                input: .object([:]),
                caller: cancelCaller,
                parentRemainingBudgetMs: cancelBudget
            )
        }
        try await barrier.waitForArrivals(1, at: "backend")
        XCTAssertTrue(parent.cancel(reason: "用户取消父流程"), "父操作提交取消终态")

        do {
            _ = try await requestTask.value
            XCTFail("父取消后代理请求应抛取消错误")
        } catch {
            assertKind(error, .cancelled, "父取消级联")
        }
        XCTAssertEqual(stack.router.inflightCount, 0, "级联后在途表归零")
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0, "父子操作全部收敛")
        try stack.counter.assertNoLeaks()
    }

    // MARK: CapabilityClient 绑定身份

    func testKernelClientUsesHostBoundIdentity() async throws {
        let caller = try T25Manifests.make(
            pluginID: "com.example.caller",
            capabilities: [(id: "clipboard.read", purpose: "读取剪贴板")]
        )
        let stack = try makeStack(manifests: [caller])
        stack.backends.register(
            try CapabilityID("clipboard.read"),
            handler: T25CountingEchoBackend(output: .string("client-ok"))
        )
        await stack.policy.grant(
            try CapabilityID("clipboard.read"), for: try PluginID("com.example.caller")
        )
        let parent = try startParent(stack, operationRaw: "op-parent-7", pluginRaw: "com.example.caller")
        let callerID = try callerIdentity(pluginRaw: "com.example.caller", operationRaw: "op-parent-7")
        let client = KernelOperationCapabilityClient(router: stack.router, caller: callerID)

        // 操作上下文自带的操作标识与宿主绑定一致时正常放行；
        // 客户端忽略上下文中任何自报身份，授权恒以绑定 caller 为准。
        let context = try OperationContextFixture.makeContext(operationIDRaw: "op-parent-7")
        let output = try await client.request(
            definition: try capabilityDef("clipboard.read"),
            input: .object([:]),
            operation: context
        )
        XCTAssertEqual(output, .string("client-ok"))

        XCTAssertTrue(parent.complete(.null))
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0)
        try stack.counter.assertNoLeaks()
    }
}
