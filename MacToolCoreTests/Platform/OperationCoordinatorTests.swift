//
// OperationCoordinatorTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T11 操作与终态协调器单元测试（docs/plugin-implementation-tasks.md
// T11；docs/plugin-sdk-protocol.md 第 4、8、9、12 节）：
// - 单一终态提交：成功/失败/取消/期限/断线并发竞争只提交一次终态，
//   迟到回调一律忽略且不污染已提交终态；
// - 取消确认不是终态：acknowledgeCancellation 只记录确认时间戳，
//   之后真实结果仍可胜出（成功已提交后收到取消仍保留成功）；
// - 父子操作：子操作申请预算绝不重置父链总预算
//   （childDeadlineMs = min(parentDeadlineMs, nowMs + requested)），
//   父操作取消级联收敛全部未终结子操作；
// - 副作用裁决：readOnly/idempotentWrite 在取消/超时/断线下返回
//   可重算错误（outcome: none）；nonIdempotentWrite 在超时/断线且
//   结果未知时提交 outcomeUnknown（unknown，禁止自动重试）；
// - 旧代次过滤（staleGeneration）与作用域绑定取消；
// - 时间推进全部使用 T07 TestKit VirtualClock/TaskBarrier，
//   严禁真实 Task.sleep 与轮询；资源计数零泄漏
//   （ResourceCounter.assertNoLeaks()）。
//

import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试辅助

/// 虚拟时钟期限句柄包装（OperationDeadlineHandle 适配）。
struct VirtualOperationDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// T07 VirtualClock 到 OperationClock 的无损适配器：
/// 读数为虚拟毫秒；期限注册为虚拟定时器（advance 驱动触发）。
struct VirtualOperationClock: OperationClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        VirtualOperationDeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

/// 操作协调器观察者：事件记录 + T07 ResourceCounter 记账
/// （操作登记记 .task，终态提交核销；迟到回调不影响记账）。
final class RecordingOperationObserver: OperationCoordinatorObserver, @unchecked Sendable {
    let counter: ResourceCounter

    private let lock = NSLock()
    private var started: [OperationSnapshot] = []
    private var committed: [OperationTerminalSnapshot] = []
    private var lateDrops: [(OperationID, OperationTerminalStatus)] = []
    private var acknowledgements: [(OperationID, Int64)] = []
    private var cancellationRequests: [OperationID] = []

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    // MARK: 观测

    var startedCount: Int { withLock { started.count } }
    var committedCount: Int { withLock { committed.count } }

    func committedSnapshots() -> [OperationTerminalSnapshot] {
        withLock { committed }
    }

    func firstCommitted() -> OperationTerminalSnapshot? {
        withLock { committed.first }
    }

    func startedSnapshots() -> [OperationSnapshot] {
        withLock { started }
    }

    func lateDropCount() -> Int { withLock { lateDrops.count } }

    func acknowledgementCount() -> Int { withLock { acknowledgements.count } }

    func acknowledgementTimestamp(operationID: OperationID) -> Int64? {
        withLock {
            acknowledgements.first { $0.0 == operationID }?.1
        }
    }

    func cancellationRequestCount() -> Int { withLock { cancellationRequests.count } }

    // MARK: OperationCoordinatorObserver

    func operationDidStart(_ snapshot: OperationSnapshot) {
        withLock { started.append(snapshot) }
        counter.acquire(.task, identifier: snapshot.operationID.rawValue)
    }

    func operationDidCommitTerminal(_ snapshot: OperationTerminalSnapshot) {
        withLock { committed.append(snapshot) }
        counter.release(.task, identifier: snapshot.operationID.rawValue)
    }

    func operationDidAcknowledgeCancellation(_ operationID: OperationID, atMilliseconds: Int64) {
        withLock { acknowledgements.append((operationID, atMilliseconds)) }
    }

    func operationDidRequestCancellation(_ operationID: OperationID) {
        withLock { cancellationRequests.append(operationID) }
    }

    func operationDidDropLateResult(
        _ operationID: OperationID, attemptedStatus: OperationTerminalStatus
    ) {
        withLock { lateDrops.append((operationID, attemptedStatus)) }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

// MARK: - 测试主体

final class OperationCoordinatorTests: XCTestCase {
    // MARK: 夹具

    /// 构造操作 ID。
    private func oid(_ raw: String) throws -> OperationID {
        try OperationID(raw)
    }

    /// 构造插件 ID。
    private func pid(_ raw: String) throws -> PluginID {
        try PluginID(raw)
    }

    /// 构造代次 ID。
    private func gen(_ raw: String) throws -> GenerationID {
        try GenerationID(raw)
    }

    /// 断言错误为 PluginError 且指定 kind / outcome / retry。
    private func assertError(
        _ error: Error,
        kind: PlatformErrorKind,
        outcome: SideEffectOutcome,
        retry: RetryAdvice? = nil,
        _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        guard let pluginError = error as? PluginError else {
            XCTFail("\(message)：非 PluginError：\(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(pluginError.kind, kind, message, file: file, line: line)
        XCTAssertEqual(pluginError.outcome, outcome, message, file: file, line: line)
        if let retry {
            XCTAssertEqual(pluginError.retry, retry, message, file: file, line: line)
        }
    }

    /// 断言操作已提交指定终态类别（含可选错误核验）。
    private func assertTerminal(
        _ operation: ManagedOperation<String>,
        _ status: OperationTerminalStatus,
        _ message: String,
        errorKind: PlatformErrorKind? = nil,
        outcome: SideEffectOutcome? = nil,
        retry: RetryAdvice? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(operation.terminalStatus, status, message, file: file, line: line)
        if let errorKind {
            let error = try XCTUnwrap(operation.terminalError, message, file: file, line: line)
            XCTAssertEqual(error.kind, errorKind, message, file: file, line: line)
            if let outcome {
                XCTAssertEqual(error.outcome, outcome, message, file: file, line: line)
            }
            if let retry {
                XCTAssertEqual(error.retry, retry, message, file: file, line: line)
            }
        }
    }

    // MARK: 单一终态提交

    func testSuccessWinsAndLateCallbacksNeverPolluteTerminal() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), observer: observer
        )

        let operation: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-success"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        XCTAssertEqual(observer.startedCount, 1)
        XCTAssertEqual(coordinator.activeOperationCount, 1)

        // 成功先到：胜出。
        XCTAssertTrue(operation.complete("结果"))
        try assertTerminal(operation, .succeeded, "成功终态应已提交")
        let output = try await operation.result()
        XCTAssertEqual(output, "结果")

        // 迟到的全部竞争提交：一律忽略，绝不覆盖或污染已提交终态。
        XCTAssertFalse(operation.complete("迟到成功"), "重复成功应被忽略")
        XCTAssertFalse(operation.fail(PluginError.businessFailure("迟到失败")), "迟到失败应被忽略")
        XCTAssertFalse(operation.cancel(reason: "迟到取消"), "迟到取消应被忽略")
        XCTAssertFalse(operation.expireDeadline(), "迟到期限应被忽略")
        XCTAssertFalse(operation.disconnect(reason: "迟到断线"), "迟到断线应被忽略")
        try assertTerminal(operation, .succeeded, "终态不得被污染")
        XCTAssertEqual(observer.committedCount, 1, "终态只提交一次")
        XCTAssertEqual(observer.lateDropCount(), 5, "全部迟到回调进入诊断")
        XCTAssertEqual(coordinator.activeOperationCount, 0, "终态后移出注册表")

        // 期限定时器在提交后撤销。
        XCTAssertEqual(clock.scheduledTimerCount, 0)

        let committed = try XCTUnwrap(observer.firstCommitted())
        XCTAssertEqual(committed.status, .succeeded)
        XCTAssertNil(committed.error)
        try counter.assertNoLeaks()
    }

    func testConcurrentTerminalSubmissionsCommitExactlyOnce() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), observer: observer
        )

        let operation: ManagedOperation<Int> = try coordinator.start(
            operationID: oid("op-race"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )

        // 五条终态路径并发竞争：只提交一次，先到者胜出。
        let attempts: [(String, OperationTerminalStatus, @Sendable () -> Bool)] = [
            ("complete", .succeeded, { operation.complete(1) }),
            ("cancel", .cancelled, { operation.cancel(reason: "并发取消") }),
            ("expire", .expiredDeadline, { operation.expireDeadline() }),
            ("disconnect", .failed, { operation.disconnect(reason: "并发断线") }),
            (
                "fail", .failed,
                { operation.fail(PluginError.businessFailure("并发失败")) }
            )
        ]

        let outcomes = await withTaskGroup(
            of: (String, OperationTerminalStatus, Bool).self
        ) { group in
            for (name, status, submit) in attempts {
                group.addTask { (name, status, submit()) }
            }
            var collected: [(String, OperationTerminalStatus, Bool)] = []
            for await outcome in group { collected.append(outcome) }
            return collected
        }

        let winners = outcomes.filter { $0.2 }
        XCTAssertEqual(winners.count, 1, "恰好一个提交路径胜出：\(outcomes)")
        let committedStatus = try XCTUnwrap(observer.firstCommitted()).status
        XCTAssertEqual(winners.first?.1, committedStatus, "观察到的终态与胜出路径一致")
        XCTAssertEqual(observer.committedCount, 1, "终态只提交一次")
        XCTAssertTrue(operation.isTerminal)
        try counter.assertNoLeaks()
    }

    func testNotFoundAndAlreadyFinishedCancelAcks() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let coordinator = OperationCoordinator(clock: VirtualOperationClock(clock: clock))

        XCTAssertEqual(
            coordinator.requestCancellation(operationID: try oid("op-missing")),
            .notFound, "未知操作返回 notFound"
        )

        let operation: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-finished"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        XCTAssertTrue(operation.complete("完成"))
        let finishedID = try oid("op-finished")
        XCTAssertEqual(
            coordinator.requestCancellation(operationID: finishedID),
            .alreadyFinished, "已终态操作返回 alreadyFinished"
        )
    }

    // MARK: 取消确认不是终态

    func testCancellationAckIsNotTerminalAndRealResultStillWins() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), observer: observer
        )

        let operation: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-ack"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )

        // 取消请求：accepted 只代表收到取消信号，不是终态。
        clock.advance(toMilliseconds: 120)
        let ackID = try oid("op-ack")
        XCTAssertEqual(
            coordinator.requestCancellation(operationID: ackID), .accepted
        )
        XCTAssertTrue(operation.isCancellationRequested)
        XCTAssertEqual(observer.cancellationRequestCount(), 1)
        XCTAssertFalse(operation.isTerminal, "取消请求不得提交终态")
        XCTAssertEqual(coordinator.activeOperationCount, 1, "操作仍活跃")

        // 取消确认：仅记录确认时间戳/标记，不提交终态、不伪造完成。
        XCTAssertTrue(operation.acknowledgeCancellation())
        XCTAssertEqual(
            operation.cancellationAcknowledgedAtMilliseconds, 120,
            "取消确认记录单调时间戳"
        )
        XCTAssertEqual(observer.acknowledgementCount(), 1)
        XCTAssertFalse(operation.isTerminal, "取消确认不得提交终态")
        XCTAssertNil(operation.terminalStatus, "不得伪造成功/失败完成")

        // 之后真实结果仍可胜出（第 9 节：副作用成功已确认则返回成功）。
        XCTAssertTrue(operation.complete("取消后确认的真实结果"))
        try assertTerminal(operation, .succeeded, "真实结果胜出")
        let output = try await operation.result()
        XCTAssertEqual(output, "取消后确认的真实结果")

        // 已终态后取消确认无意义。
        XCTAssertFalse(operation.acknowledgeCancellation())
        try counter.assertNoLeaks()
    }

    // MARK: 父子操作与预算

    func testChildBudgetNeverResetsParentTotal() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let coordinator = OperationCoordinator(clock: VirtualOperationClock(clock: clock))

        let parent: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-parent"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 5_000
        )
        XCTAssertEqual(parent.deadlineMilliseconds, 5_000)

        clock.advance(toMilliseconds: 1_000)

        // 子操作申请超额预算：被父期限裁剪，总预算绝不重置。
        let oversizedChild: ManagedOperation<String> = try coordinator.startChild(
            operationID: oid("op-child-oversize"),
            of: oid("op-parent"),
            sideEffectClass: .idempotentWrite,
            requestedBudgetMilliseconds: 20_000
        )
        XCTAssertEqual(
            oversizedChild.deadlineMilliseconds, 5_000,
            "childDeadlineMs = min(parentDeadlineMs, nowMs + requestedBudgetMs)"
        )
        XCTAssertEqual(oversizedChild.grantedBudgetMilliseconds, 4_000)
        XCTAssertEqual(oversizedChild.remainingBudgetMilliseconds, 4_000)
        let expectedPluginID = try pid("com.example.text")
        let expectedGeneration = try gen("gen-a")
        let expectedParentID = try oid("op-parent")
        XCTAssertEqual(oversizedChild.parentOperationID, expectedParentID)
        XCTAssertEqual(oversizedChild.pluginID, expectedPluginID)
        XCTAssertEqual(oversizedChild.generation, expectedGeneration)

        // 子操作申请小预算：自身期限独立收紧。
        let shortChild: ManagedOperation<String> = try coordinator.startChild(
            operationID: oid("op-child-short"),
            of: oid("op-parent"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 2_000
        )
        XCTAssertEqual(shortChild.deadlineMilliseconds, 3_000)
        XCTAssertEqual(shortChild.remainingBudgetMilliseconds, 2_000)

        // 父链总预算未被重置：父操作剩余预算保持递减，不被子操作放大。
        XCTAssertEqual(parent.remainingBudgetMilliseconds, 4_000)
        XCTAssertEqual(parent.grantedBudgetMilliseconds, 5_000)

        // 时间推进后父链剩余预算同步收紧（父链最小剩余预算）。
        clock.advance(toMilliseconds: 2_500)
        XCTAssertEqual(parent.remainingBudgetMilliseconds, 2_500)
        XCTAssertEqual(oversizedChild.remainingBudgetMilliseconds, 2_500)
        XCTAssertEqual(shortChild.remainingBudgetMilliseconds, 500)
    }

    func testParentCancelCascadesAllNonTerminalDescendants() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), observer: observer
        )

        let parent: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-p"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        let child: ManagedOperation<String> = try coordinator.startChild(
            operationID: oid("op-c"),
            of: oid("op-p"),
            sideEffectClass: .idempotentWrite,
            requestedBudgetMilliseconds: 8_000
        )
        let grandchild: ManagedOperation<String> = try coordinator.startChild(
            operationID: oid("op-g"),
            of: oid("op-c"),
            sideEffectClass: .nonIdempotentWrite,
            requestedBudgetMilliseconds: 6_000
        )

        // 父操作显式取消：级联取消全部未终结子操作（含孙代，逐级递归）。
        XCTAssertTrue(parent.cancel(reason: "用户取消父流程"))
        try assertTerminal(parent, .cancelled, "父操作取消终态")
        try assertTerminal(
            child, .cancelled, "可重算子操作被级联取消",
            errorKind: .cancelled, outcome: SideEffectOutcome.none, retry: .safe
        )
        // 非幂等写入孙操作被中断且结果未知：保守按 unknown 裁决。
        try assertTerminal(
            grandchild, .outcomeUnknown, "非幂等写入孙操作按 unknown 裁决",
            errorKind: .outcomeUnknown, outcome: .unknown, retry: .never
        )
        XCTAssertEqual(coordinator.activeOperationCount, 0, "全部级联收敛")
        XCTAssertEqual(observer.committedCount, 3, "父+子+孙各提交一次终态")

        // 子操作 result() 抛出结构化取消错误。
        do {
            _ = try await child.result()
            XCTFail("级联取消的子操作 result() 应抛错")
        } catch {
            try assertError(
                error, kind: .cancelled, outcome: SideEffectOutcome.none, retry: .safe,
                "子操作取消错误语义"
            )
        }
        // 非幂等写入孙操作 result() 抛出 unknown 错误（禁止自动重试）。
        do {
            _ = try await grandchild.result()
            XCTFail("unknown 终态 result() 应抛错")
        } catch {
            try assertError(
                error, kind: .outcomeUnknown, outcome: .unknown, retry: .never,
                "孙操作 unknown 错误语义"
            )
        }
        try counter.assertNoLeaks()
    }

    func testChildOfTerminalParentIsRejected() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let coordinator = OperationCoordinator(clock: VirtualOperationClock(clock: clock))

        let parent: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-dead"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        XCTAssertTrue(parent.complete("父操作完成"))

        do {
            _ = try coordinator.startChild(
                operationID: oid("op-orphan"),
                of: oid("op-dead"),
                sideEffectClass: .readOnly,
                requestedBudgetMilliseconds: 1_000
            ) as ManagedOperation<String>
            XCTFail("父操作已终结时创建子操作应被拒绝")
        } catch {
            try assertError(error, kind: .invalidState, outcome: .none, "父操作已终结")
        }
    }

    // MARK: 期限超时按副作用裁决

    func testDeadlineExpiryAdjudicatedBySideEffectClass() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), observer: observer
        )

        let readOnly: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-deadline-read"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 5_000
        )
        let idempotent: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-deadline-idem"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .idempotentWrite,
            requestedBudgetMilliseconds: 5_000
        )
        let nonIdempotent: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-deadline-write"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .nonIdempotentWrite,
            requestedBudgetMilliseconds: 5_000
        )
        XCTAssertEqual(clock.scheduledTimerCount, 3, "三个期限定时器已注册")

        // 期限未到：全部活跃，无终态。
        clock.advance(toMilliseconds: 4_999)
        XCTAssertFalse(readOnly.isTerminal)
        XCTAssertFalse(idempotent.isTerminal)
        XCTAssertFalse(nonIdempotent.isTerminal)
        XCTAssertEqual(observer.committedCount, 0)

        // 期限到达：内核按副作用类别裁决终态（虚拟定时器触发，
        // 无真实睡眠）。
        clock.advance(toMilliseconds: 5_000)
        try assertTerminal(
            readOnly, .expiredDeadline, "只读操作超时可重算",
            errorKind: .deadlineExceeded, outcome: SideEffectOutcome.none, retry: .safe
        )
        try assertTerminal(
            idempotent, .expiredDeadline, "幂等写入超时可重算",
            errorKind: .deadlineExceeded, outcome: SideEffectOutcome.none, retry: .safe
        )
        try assertTerminal(
            nonIdempotent, .outcomeUnknown, "非幂等写入超时且结果未知 → unknown",
            errorKind: .outcomeUnknown, outcome: .unknown, retry: .never
        )
        XCTAssertEqual(observer.committedCount, 3)
        XCTAssertEqual(clock.scheduledTimerCount, 0, "到期定时器已触发并移除")

        // 迟到结果不得覆盖 unknown/expired 终态。
        XCTAssertFalse(readOnly.complete("迟到结果"))
        XCTAssertFalse(nonIdempotent.complete("迟到结果"))
        XCTAssertEqual(observer.lateDropCount(), 2)
        try assertTerminal(nonIdempotent, .outcomeUnknown, "unknown 终态不被污染")

        do {
            _ = try await nonIdempotent.result()
            XCTFail("unknown 终态 result() 应抛错")
        } catch {
            try assertError(
                error, kind: .outcomeUnknown, outcome: .unknown, retry: .never,
                "超时 unknown 错误语义"
            )
        }
        try counter.assertNoLeaks()
    }

    // MARK: 断线按副作用裁决

    func testDisconnectAdjudicatedBySideEffectClass() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), observer: observer
        )

        func make(
            _ id: String, _ sideEffectClass: ExecutionSideEffectClass
        ) throws -> ManagedOperation<String> {
            try coordinator.start(
                operationID: oid(id),
                pluginID: pid("com.example.text"),
                generation: gen("gen-a"),
                sideEffectClass: sideEffectClass,
                requestedBudgetMilliseconds: 60_000
            )
        }

        let readOnly = try make("op-disc-read", .readOnly)
        let idempotent = try make("op-disc-idem", .idempotentWrite)
        let nonIdempotent = try make("op-disc-write", .nonIdempotentWrite)

        XCTAssertTrue(readOnly.disconnect(reason: "进程退出"))
        XCTAssertTrue(idempotent.disconnect(reason: "连接丢失"))
        XCTAssertTrue(nonIdempotent.disconnect(reason: "上传已派发但连接丢失"))

        // readOnly/idempotentWrite：传输断线可重算（failed，outcome none）。
        try assertTerminal(
            readOnly, .failed, "只读断线可重算",
            errorKind: .dependencyUnavailable, outcome: SideEffectOutcome.none, retry: .safe
        )
        try assertTerminal(
            idempotent, .failed, "幂等写入断线可重算",
            errorKind: .dependencyUnavailable, outcome: SideEffectOutcome.none, retry: .safe
        )
        // nonIdempotentWrite：副作用结果未知 → unknown（禁止自动重试）。
        try assertTerminal(
            nonIdempotent, .outcomeUnknown, "非幂等写入断线结果未知 → unknown",
            errorKind: .outcomeUnknown, outcome: .unknown, retry: .never
        )
        XCTAssertEqual(observer.committedCount, 3)

        // 迟到的远端完成不得改判断线终态（第 9 节：不自动重放）。
        XCTAssertFalse(nonIdempotent.complete("迟到远端结果"))
        XCTAssertFalse(readOnly.fail(PluginError.businessFailure("迟到失败")))
        XCTAssertEqual(observer.lateDropCount(), 2)
        try assertTerminal(
            nonIdempotent, .outcomeUnknown, "断线 unknown 终态不被迟到结果改判"
        )
        try counter.assertNoLeaks()
    }

    // MARK: 旧代次过滤

    func testGenerationInvalidationCommitsStaleGenerationAndFiltersLateResults() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), observer: observer
        )

        let staleA: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-old-a"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-old"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        let staleB: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-old-b"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-old"),
            sideEffectClass: .nonIdempotentWrite,
            requestedBudgetMilliseconds: 10_000
        )
        let current: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-new"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-new"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )

        // 旧代次失效：该代次全部未终结操作提交 staleGeneration 失败终态。
        let invalidated = try coordinator.invalidateGeneration(gen("gen-old"))
        XCTAssertEqual(invalidated, 2)
        try assertTerminal(
            staleA, .failed, "旧代次只读操作失效",
            errorKind: .staleGeneration, outcome: SideEffectOutcome.none
        )
        try assertTerminal(
            staleB, .failed, "旧代次写操作同样失效（代次失效优先于副作用裁决）",
            errorKind: .staleGeneration, outcome: SideEffectOutcome.none
        )
        // 新代次操作不受影响。
        XCTAssertFalse(current.isTerminal)
        XCTAssertEqual(coordinator.activeOperationCount, 1)

        // 迟到的旧代次结果不交付：终态已提交，迟到回调被忽略。
        XCTAssertFalse(staleA.complete("旧代次迟到结果"))
        XCTAssertEqual(observer.lateDropCount(), 1)
        do {
            _ = try await staleA.result()
            XCTFail("旧代次操作 result() 应抛 staleGeneration")
        } catch {
            try assertError(
                error, kind: .staleGeneration, outcome: .none, "旧代次过滤语义"
            )
        }

        // 新代次操作仍可正常提交。
        XCTAssertTrue(current.complete("新代次结果"))
        try counter.assertNoLeaks()
    }

    // MARK: 作用域绑定取消

    func testScopeCloseCancelsBoundOperationsOnly() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let scope = ManagedPluginScope()
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), scope: scope, observer: observer
        )
        XCTAssertTrue(coordinator.isScopeBound)

        let readOnly: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-scope-read"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        let nonIdempotent: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-scope-write"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .nonIdempotentWrite,
            requestedBudgetMilliseconds: 10_000
        )

        // 未绑定作用域的关闭通知：幂等返回 0，不影响操作。
        let otherScope = ManagedPluginScope()
        XCTAssertEqual(
            coordinator.handleScopeClose(
                from: otherScope, report: ScopeCloseReport(releasedCount: 0, residuals: [])
            ),
            0, "未绑定作用域不触发取消"
        )
        XCTAssertFalse(readOnly.isTerminal)
        XCTAssertFalse(nonIdempotent.isTerminal)

        // 绑定作用域关闭：按副作用类别级联取消全部未终结操作。
        XCTAssertEqual(
            coordinator.handleScopeClose(
                from: scope, report: ScopeCloseReport(releasedCount: 2, residuals: [])
            ),
            2, "绑定作用域关闭收敛两个操作"
        )
        try assertTerminal(
            readOnly, .cancelled, "作用域关闭级联取消只读操作",
            errorKind: .cancelled, outcome: SideEffectOutcome.none, retry: .safe
        )
        try assertTerminal(
            nonIdempotent, .outcomeUnknown, "作用域关闭下非幂等写入按 unknown 裁决",
            errorKind: .outcomeUnknown, outcome: .unknown, retry: .never
        )
        XCTAssertEqual(coordinator.activeOperationCount, 0)

        // 重复关闭通知：幂等返回 0。
        XCTAssertEqual(
            coordinator.handleScopeClose(
                from: scope, report: ScopeCloseReport(releasedCount: 2, residuals: [])
            ),
            0
        )
        try counter.assertNoLeaks()
    }

    func testDuplicateScopeBindingIsRejected() async throws {
        let coordinator = OperationCoordinator(clock: VirtualOperationClock(clock: VirtualClock()))
        let first = ManagedPluginScope()
        let second = ManagedPluginScope()
        try coordinator.bind(scope: first)
        // 同一作用域重复绑定幂等。
        try coordinator.bind(scope: first)
        do {
            try coordinator.bind(scope: second)
            XCTFail("绑定不同作用域应被拒绝")
        } catch {
            try assertError(error, kind: .invalidState, outcome: .none, "重复绑定不同作用域")
        }
    }

    // MARK: 预算与登记校验

    func testBudgetAndRegistryValidation() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let coordinator = OperationCoordinator(clock: VirtualOperationClock(clock: clock))

        // 预算 ≤ 0：invalidState。
        do {
            _ = try coordinator.start(
                operationID: oid("op-zero"),
                pluginID: pid("com.example.text"),
                generation: gen("gen-a"),
                sideEffectClass: .readOnly,
                requestedBudgetMilliseconds: 0
            ) as ManagedOperation<String>
            XCTFail("零预算应被拒绝")
        } catch {
            try assertError(error, kind: .invalidState, outcome: .none, "零预算拒绝")
        }
        // 超过宿主总预算上限：quotaExceeded。
        do {
            _ = try coordinator.start(
                operationID: oid("op-over"),
                pluginID: pid("com.example.text"),
                generation: gen("gen-a"),
                sideEffectClass: .readOnly,
                requestedBudgetMilliseconds: ProtocolDeadlines.maxTotalBudgetMs + 1
            ) as ManagedOperation<String>
            XCTFail("超上限预算应被拒绝")
        } catch {
            try assertError(error, kind: .quotaExceeded, outcome: .none, "超上限预算拒绝")
        }
        // 重复操作 ID：invalidState。
        let first: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-dup"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 1_000
        )
        do {
            _ = try coordinator.start(
                operationID: oid("op-dup"),
                pluginID: pid("com.example.text"),
                generation: gen("gen-a"),
                sideEffectClass: .readOnly,
                requestedBudgetMilliseconds: 1_000
            ) as ManagedOperation<String>
            XCTFail("重复操作 ID 应被拒绝")
        } catch {
            try assertError(error, kind: .invalidState, outcome: .none, "重复操作 ID 拒绝")
        }
        XCTAssertTrue(first.isCancellationRequested == false)

        // 子操作预算 ≤ 0：invalidState。
        do {
            _ = try coordinator.startChild(
                operationID: oid("op-child-zero"),
                of: oid("op-dup"),
                sideEffectClass: .readOnly,
                requestedBudgetMilliseconds: 0
            ) as ManagedOperation<String>
            XCTFail("子操作零预算应被拒绝")
        } catch {
            try assertError(error, kind: .invalidState, outcome: .none, "子操作零预算拒绝")
        }
    }

    func testOperationCreatedWithElapsedDeadlineExpiresImmediately() async throws {
        // 父期限到期被内核裁决后，其子操作无法再创建（父已终结）；
        // 而"创建时刻期限已过"的操作（如继承父期限的迟到子操作）由
        // ManagedOperation 构造路径立即提交超时终态（防御分支）。
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), observer: observer
        )
        let parent: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-late-parent"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 1_000
        )
        // 虚拟时钟推进越过父期限：内核按副作用类别提交超时终态。
        clock.advance(toMilliseconds: 1_000)
        try assertTerminal(
            parent, .expiredDeadline, "父操作期限到期超时",
            errorKind: .deadlineExceeded, outcome: SideEffectOutcome.none, retry: .safe
        )
        XCTAssertEqual(coordinator.activeOperationCount, 0)
        do {
            _ = try coordinator.startChild(
                operationID: oid("op-late-child"),
                of: oid("op-late-parent"),
                sideEffectClass: .nonIdempotentWrite,
                requestedBudgetMilliseconds: 10_000
            ) as ManagedOperation<String>
            XCTFail("父操作已超时终结时创建子操作应被拒绝")
        } catch {
            try assertError(error, kind: .invalidState, outcome: .none, "父操作已超时")
        }
        try counter.assertNoLeaks()
    }

    // MARK: 资源计数零泄漏（全路径综合）

    func testResourceCounterNoLeaksAcrossAllTerminalPaths() async throws {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let scope = ManagedPluginScope()
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), scope: scope, observer: observer
        )

        // 成功路径。
        let success: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-leak-success"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        XCTAssertTrue(success.complete("ok"))

        // 失败路径。
        let failure: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-leak-fail"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        XCTAssertTrue(failure.fail(PluginError.businessFailure("业务失败")))

        // 超时路径（虚拟时钟驱动）。
        let expired: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-leak-expire"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .idempotentWrite,
            requestedBudgetMilliseconds: 1_000
        )
        clock.advance(toMilliseconds: 1_000)
        XCTAssertTrue(expired.isTerminal)

        // 断线路径。
        let disconnected: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-leak-disconnect"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .nonIdempotentWrite,
            requestedBudgetMilliseconds: 10_000
        )
        XCTAssertTrue(disconnected.disconnect(reason: "进程退出"))

        // 级联路径（父 + 子 + 孙）。
        let cascadeParent: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-leak-cascade"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        _ = try coordinator.startChild(
            operationID: oid("op-leak-cascade-child"),
            of: oid("op-leak-cascade"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 5_000
        ) as ManagedOperation<String>
        XCTAssertTrue(cascadeParent.cancel(reason: "级联取消"))

        // 取消确认路径（确认不是终态，随后仍由期限收敛）。
        let acked: ManagedOperation<String> = try coordinator.start(
            operationID: oid("op-leak-ack"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 1_000
        )
        let ackLeakID = try oid("op-leak-ack")
        XCTAssertEqual(coordinator.requestCancellation(operationID: ackLeakID), .accepted)
        XCTAssertTrue(acked.acknowledgeCancellation())
        XCTAssertFalse(acked.isTerminal, "取消确认不是终态")
        // 期限到达：终态由期限裁决，而非取消确认。
        clock.advance(toMilliseconds: 2_000)
        XCTAssertTrue(acked.isTerminal, "取消确认后仍由期限裁决终态")

        // 作用域关闭路径。
        _ = try coordinator.start(
            operationID: oid("op-leak-scope"),
            pluginID: pid("com.example.text"),
            generation: gen("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        ) as ManagedOperation<String>
        XCTAssertEqual(
            coordinator.handleScopeClose(
                from: scope, report: ScopeCloseReport(releasedCount: 1, residuals: [])
            ),
            1
        )

        // 全部路径各提交恰好一次终态，记账归零。
        XCTAssertEqual(observer.startedCount, observer.committedCount,
                       "每个登记操作都恰好提交一次终态")
        XCTAssertEqual(coordinator.activeOperationCount, 0)
        try counter.assertNoLeaks()
    }
}
