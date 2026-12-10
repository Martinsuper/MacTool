//
// ComplianceRunnerTests.swift
// MacTool 插件平台 · MacToolPluginToolTests
//
// T38 合规运行器单元测试（假时钟 + 内存通道，严禁真实 Task.sleep）：
// - 引擎单测：假执行器给出全通过/各类失败结果时，报告分类、双
//   执行器一致性判定与退出码语义逐项断言；
// - 原生夹具全场景通过（含流式保序、权限拒绝分类、资源往返与
//   篡改拒绝断言）；
// - 外部夹具（内存通道）全场景通过且与原生结果逐场景一致（负例
//   分类集合口径同上）；
// - 超时场景：假时钟推进下判定超时且无挂起泄漏（原生挂起以可
//   取消等待实现，外部挂起经通道取消）；
// - 报告序列化不含正文样例中的秘密形态（预置标记断言）、失败
//   分类枚举完整；结尾资源计数归零。
//
// 本文件自带虚拟时钟（不依赖 TestKit/VirtualClock 编译单元）：
// 时间只由 advance 驱动，睡眠与期限回调均经显式推进唤醒。

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 自带虚拟时钟（OperationClock + ComplianceClock 双适配）

/// 测试虚拟时钟：单调推进、确定性唤醒睡眠者与到期定时器。
final class ComplianceTestVirtualClock: @unchecked Sendable, ComplianceClock {
    private struct SleeperRecord {
        let id: UUID
        let deadline: Int64
        var continuation: CheckedContinuation<Void, Never>?
    }

    private struct TimerRecord {
        let id: Int
        let deadline: Int64
        let callback: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var currentMillisecondsStorage: Int64 = 0
    private var sleepers: [SleeperRecord] = []
    private var timers: [TimerRecord] = []
    private var nextTimerID = 0

    init() {}

    var currentMilliseconds: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return currentMillisecondsStorage
    }

    func nowMilliseconds() -> Int64 { currentMilliseconds }

    /// 推进虚拟毫秒并按序唤醒到期睡眠者与定时器。
    @discardableResult
    func advance(byMilliseconds delta: Int64) -> Int64 {
        let dueSleepers: [CheckedContinuation<Void, Never>]
        let dueTimers: [@Sendable () -> Void]
        lock.lock()
        currentMillisecondsStorage += delta
        let now = currentMillisecondsStorage
        var readySleepers = sleepers.filter { $0.deadline <= now }
        sleepers.removeAll { $0.deadline <= now }
        readySleepers.sort { ($0.deadline, $0.id.uuidString) < ($1.deadline, $1.id.uuidString) }
        dueSleepers = readySleepers.compactMap(\.continuation)
        var readyTimers = timers.filter { $0.deadline <= now }
        timers.removeAll { $0.deadline <= now }
        readyTimers.sort { $0.id < $1.id }
        dueTimers = readyTimers.map(\.callback)
        lock.unlock()
        for continuation in dueSleepers { continuation.resume() }
        for callback in dueTimers { callback() }
        return currentMilliseconds
    }

    func scheduleTimer(
        deadlineMilliseconds: Int64,
        callback: @escaping @Sendable () -> Void
    ) -> Int {
        lock.lock()
        defer { lock.unlock() }
        nextTimerID += 1
        timers.append(TimerRecord(id: nextTimerID, deadline: deadlineMilliseconds, callback: callback))
        return nextTimerID
    }

    func cancelTimer(id: Int) {
        lock.lock()
        defer { lock.unlock() }
        timers.removeAll { $0.id == id }
    }

    /// 虚拟睡眠：注册后等待推进或取消（绝不真实睡眠）。
    func sleep(milliseconds: Int64) async throws {
        let deadline: Int64 = lock.withLock { currentMillisecondsStorage + milliseconds }
        if deadline <= currentMilliseconds { return }
        let id = UUID()
        lock.lock()
        sleepers.append(SleeperRecord(id: id, deadline: deadline, continuation: nil))
        lock.unlock()
        await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if Task.isCancelled {
                    sleepers.removeAll { $0.id == id }
                    lock.unlock()
                    continuation.resume()
                    return
                }
                if let index = sleepers.firstIndex(where: { $0.id == id }) {
                    sleepers[index].continuation = continuation
                    lock.unlock()
                } else {
                    lock.unlock()
                    continuation.resume()
                }
            }
        } onCancel: {
            [weak self] in
            self?.cancelSleep(id: id)
        }
    }

    private func cancelSleep(id: UUID) {
        lock.lock()
        guard let index = sleepers.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let continuation = sleepers[index].continuation
        sleepers.remove(at: index)
        lock.unlock()
        continuation?.resume()
    }
}

/// 虚拟时钟期限句柄。
private struct ComplianceTestDeadlineHandle: OperationDeadlineHandle {
    let clock: ComplianceTestVirtualClock
    let timerID: Int

    func cancel() {
        clock.cancelTimer(id: timerID)
    }
}

/// 虚拟时钟到 OperationClock 的适配器。
private struct ComplianceTestOperationClock: OperationClock {
    let clock: ComplianceTestVirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds: Int64, identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        _ = identifier
        let timerID = clock.scheduleTimer(
            deadlineMilliseconds: deadlineMilliseconds, callback: fire
        )
        return ComplianceTestDeadlineHandle(clock: clock, timerID: timerID)
    }
}

// MARK: - 计数观察者

/// 操作记账观察者：start 记 .task，终态核销。
private final class ComplianceCountingOperationObserver:
    OperationCoordinatorObserver, @unchecked Sendable {
    let counter: ResourceCounter

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    func operationDidStart(_ snapshot: OperationSnapshot) {
        counter.acquire(.task, identifier: snapshot.operationID.rawValue)
    }

    func operationDidCommitTerminal(_ snapshot: OperationTerminalSnapshot) {
        counter.release(.task, identifier: snapshot.operationID.rawValue)
    }

    func operationDidAcknowledgeCancellation(
        _ operationID: OperationID, atMilliseconds: Int64
    ) {}

    func operationDidRequestCancellation(_ operationID: OperationID) {}
}

/// 租约记账观察者：issue/release 映射到计数器。
private final class ComplianceLeaseObserver:
    ResourceLeaseLifecycleObserver, @unchecked Sendable {
    let counter: ResourceCounter

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    func leaseDidIssue(_ snapshot: ResourceLeaseSnapshot) async {
        counter.acquire(.lease, identifier: snapshot.leaseID.rawValue)
    }

    func leaseDidRelease(_ snapshot: ResourceLeaseSnapshot) async {
        counter.release(.lease, identifier: snapshot.leaseID.rawValue)
    }
}

// MARK: - 假执行器（引擎单测）

/// 脚本化假执行器：按场景 ID 返回预置原始观察。
@MainActor
private final class ComplianceFakeExecutor: ComplianceExecutor {
    let executorName: String
    private let outcomes: [String: ComplianceObserved]

    init(name: String, outcomes: [String: ComplianceObserved]) {
        self.executorName = name
        self.outcomes = outcomes
    }

    func run(scenario: ComplianceScenario) async -> ComplianceObserved {
        outcomes[scenario.id] ?? .failure(kind: nil, hint: nil)
    }
}

// MARK: - 测试主体

@MainActor
final class ComplianceRunnerTests: XCTestCase {
    // MARK: 通过态观察构造

    private func passingOutcomes() -> [String: ComplianceObserved] {
        let chunks = ["alpha-01", "bravo-02", "charlie-03", "delta-04"]
        return [
            "echo-transform": .success(
                value: .object([
                    "text": .string("compliance-ok"),
                    "changed": .bool(true)
                ]),
                chunks: [],
                lastSeq: nil
            ),
            "permission-denied": .failure(kind: .permissionDenied, hint: nil),
            "stream-ordered-backpressure": .success(
                value: .object([
                    "streamID": .string(ComplianceFixtureIDs.streamIDRaw),
                    "chunkCount": .number(.int(4)),
                    "lastSeq": .number(.int(4))
                ]),
                chunks: chunks,
                lastSeq: 4
            ),
            "resource-roundtrip-tamper": .success(
                value: .object([
                    "sha256": .string(
                        ResourceObjectStore.sha256Hex(
                            Data(ComplianceFixtureDomain.resourceContent.utf8)
                        )
                    ),
                    "byteLength": .number(
                        .int(Int64(ComplianceFixtureDomain.resourceContent.utf8.count))
                    ),
                    "roundtrip": .string(ComplianceFixtureDomain.resourceContent),
                    "tamperRejected": .bool(true)
                ]),
                chunks: [],
                lastSeq: nil
            ),
            "timeout-hang-cancelled": .failure(kind: .deadlineExceeded, hint: nil)
        ]
    }

    private func makeRunner(
        executors: [any ComplianceExecutor],
        scenarios: [ComplianceScenario] = ComplianceScenario.all
    ) -> ComplianceRunner {
        ComplianceRunner(
            mode: .all,
            executors: executors,
            clock: ComplianceTestVirtualClock(),
            scenarios: scenarios
        )
    }

    // MARK: - 引擎单测：全通过与报告/退出码

    func testEngineAllPassReportConsistentAndExitZero() async throws {
        let outcomes = passingOutcomes()
        let runner = makeRunner(executors: [
            ComplianceFakeExecutor(name: "native", outcomes: outcomes),
            ComplianceFakeExecutor(name: "external", outcomes: outcomes)
        ])
        let report = await runner.run()

        XCTAssertTrue(report.passed, report.textSummary)
        XCTAssertEqual(report.exitCode, 0)
        XCTAssertEqual(report.passedCount, 5)
        XCTAssertTrue(report.scenarioResults.allSatisfy(\.consistent))
        XCTAssertTrue(report.scenarioResults.allSatisfy(\.passed))
        // 报告结构化形态：工具标识、计数与退出码一致。
        guard case .object(let object) = report.jsonValue else {
            return XCTFail("报告应为对象形态")
        }
        XCTAssertEqual(object["tool"], .string("mactool-plugin-compliance"))
        XCTAssertEqual(object["passed"], .bool(true))
        XCTAssertEqual(object["exitCode"], .number(.int(0)))
        XCTAssertEqual(object["scenarioCount"], .number(.int(5)))
    }

    func testEngineCrossExecutorInconsistencyFails() async throws {
        var externalOutcomes = passingOutcomes()
        externalOutcomes["echo-transform"] = .success(
            value: .object([
                "text": .string("compliance-DIFFERENT"),
                "changed": .bool(true)
            ]),
            chunks: [],
            lastSeq: nil
        )
        let runner = makeRunner(executors: [
            ComplianceFakeExecutor(name: "native", outcomes: passingOutcomes()),
            ComplianceFakeExecutor(name: "external", outcomes: externalOutcomes)
        ])
        let report = await runner.run()

        XCTAssertFalse(report.passed, "双执行器不一致必须失败")
        XCTAssertNotEqual(report.exitCode, 0)
        let echo = try XCTUnwrap(
            report.scenarioResults.first { $0.scenarioID == "echo-transform" }
        )
        XCTAssertFalse(echo.consistent)
        // 不一致场景的外部侧应被引擎判为断言不符。
        let externalEcho = try XCTUnwrap(
            echo.executorOutcomes.first { $0.executorName == "external" }
        )
        XCTAssertFalse(externalEcho.passed)
        XCTAssertEqual(externalEcho.category, .assertionMismatch)
    }

    // MARK: - 引擎单测：各类失败分类逐项断言

    func testEngineFailureCategories() async throws {
        let chunks = ["alpha-01", "bravo-02", "charlie-03", "delta-04"]
        let tamperedResource: JSONValue = .object([
            "sha256": .string(
                ResourceObjectStore.sha256Hex(
                    Data(ComplianceFixtureDomain.resourceContent.utf8)
                )
            ),
            "byteLength": .number(
                .int(Int64(ComplianceFixtureDomain.resourceContent.utf8.count))
            ),
            "roundtrip": .string(ComplianceFixtureDomain.resourceContent),
            "tamperRejected": .bool(false)
        ])
        let cases: [(scenarioID: String, observed: ComplianceObserved, category: ComplianceFailureCategory)] = [
            // 成功但值错误 → 断言不符。
            ("echo-transform", .success(
                value: .object([
                    "text": .string("wrong"),
                    "changed": .bool(true)
                ]),
                chunks: [], lastSeq: nil
            ), .assertionMismatch),
            // 无类别失败（非结构化错误）→ 协议类。
            ("echo-transform", .failure(kind: nil, hint: nil), .protocolCategory),
            // 进程层提示 → 进程类。
            (
                "echo-transform",
                .failure(kind: nil, hint: .process),
                .process
            ),
            // 权限形态错误（成功冒充拒绝）→ 权限类。
            ("permission-denied", .success(
                value: .object(["text": .string("x")]),
                chunks: [], lastSeq: nil
            ), .permission),
            // 流块序列错误 → 流式类。
            ("stream-ordered-backpressure", .success(
                value: .object([
                    "streamID": .string(ComplianceFixtureIDs.streamIDRaw),
                    "chunkCount": .number(.int(4)),
                    "lastSeq": .number(.int(4))
                ]),
                chunks: Array(chunks.dropLast()), lastSeq: 3
            ), .stream),
            // 篡改未被拒绝 → 资源类。
            ("resource-roundtrip-tamper", .success(
                value: tamperedResource, chunks: [], lastSeq: nil
            ), .resource),
            // 超时场景误成功 → 超时类。
            ("timeout-hang-cancelled", .success(
                value: .object(["text": .string("done")]),
                chunks: [], lastSeq: nil
            ), .timeout),
            // 超时场景错误类别不符 → 超时类。
            (
                "timeout-hang-cancelled",
                .failure(kind: .permissionDenied, hint: nil),
                .timeout
            )
        ]
        for entry in cases {
            let scenario = try XCTUnwrap(
                ComplianceScenario.all.first { $0.id == entry.scenarioID }
            )
            let runner = makeRunner(
                executors: [
                    ComplianceFakeExecutor(
                        name: "native",
                        outcomes: [entry.scenarioID: entry.observed]
                    )
                ],
                scenarios: [scenario]
            )
            let report = await runner.run()
            XCTAssertFalse(report.passed, "\(entry.scenarioID) 应失败")
            XCTAssertNotEqual(report.exitCode, 0)
            let outcome = try XCTUnwrap(report.scenarioResults.first?.executorOutcomes.first)
            XCTAssertEqual(
                outcome.category, entry.category,
                "\(entry.scenarioID) 分类应为 \(entry.category.rawValue)，实际 \(String(describing: outcome.category))"
            )
        }
    }

    func testFailureCategoryEnumComplete() {
        XCTAssertEqual(ComplianceFailureCategory.allCases.count, 7)
        XCTAssertEqual(
            Set(ComplianceFailureCategory.allCases.map(\.rawValue)),
            ["assertionMismatch", "timeout", "permission", "stream", "resource", "protocol", "process"]
        )
    }

    // MARK: - 引擎单测：报告不含正文秘密形态

    func testReportSerializationExcludesBodyMarker() async throws {
        let marker = "SECRET-COMPLIANCE-MARKER-9f27d1-body-sample"
        let commandID = try CommandID(ComplianceFixtureIDs.echoCommandIDRaw)
        let scenario = ComplianceScenario(
            id: "marker-echo",
            kind: .echo,
            commandID: commandID,
            input: .object([
                "text": .string(marker),
                "suffix": .string("!")
            ])
        )
        let expectedOutput: JSONValue = .object([
            "text": .string(marker + "!"),
            "changed": .bool(true)
        ])
        let fake = ComplianceFakeExecutor(
            name: "native",
            outcomes: [
                "marker-echo": .success(value: expectedOutput, chunks: [], lastSeq: nil)
            ]
        )
        let runner = ComplianceRunner(
            mode: .native,
            executors: [fake],
            clock: ComplianceTestVirtualClock(),
            scenarios: [scenario]
        )
        let report = await runner.run()
        XCTAssertTrue(report.passed, report.textSummary)
        let serialized = StrictJSON.encodeString(report.jsonValue)
        XCTAssertFalse(
            serialized.contains(marker),
            "结构化报告不得包含正文样例秘密形态"
        )
        XCTAssertFalse(
            report.textSummary.contains(marker),
            "文本摘要不得包含正文样例秘密形态"
        )
        // 摘要仍记录输出哈希（不记录原文）。
        XCTAssertTrue(serialized.contains("outputSHA256"))
    }

    // MARK: - CLI 解析单测

    func testComplianceCLIParsing() throws {
        XCTAssertEqual(
            try PackageTool.parseArguments(["test"]),
            .test(mode: .all)
        )
        XCTAssertEqual(
            try PackageTool.parseArguments(["test", "--mode", "native"]),
            .test(mode: .native)
        )
        XCTAssertEqual(
            try PackageTool.parseArguments(["test", "--mode=external"]),
            .test(mode: .external)
        )
        XCTAssertEqual(
            try PackageTool.parseArguments(["compliance-fixture"]),
            .complianceFixture
        )
        XCTAssertThrowsError(
            try PackageTool.parseArguments(["compliance-fixture", "extra"])
        )
        XCTAssertThrowsError(
            try PackageTool.parseArguments(["test", "--mode", "bogus"])
        )
        XCTAssertTrue(
            PackageTool.usageText.contains("test [--mode native|external|all]"),
            "Usage 应含 test 子命令增行"
        )
        XCTAssertFalse(
            PackageTool.usageText.contains("compliance-fixture"),
            "隐藏子命令不得出现在帮助文本"
        )
    }

    func testFixtureManifestsValidate() {
        for mode in [PluginExecutionMode.inProcess, .process] {
            let issues = ManifestValidator.validateManifest(
                ComplianceFixtureManifestBuilder.manifestJSON(mode: mode)
            )
            XCTAssertTrue(issues.isEmpty, "夹具清单 \(mode) 应通过校验：\(issues)")
        }
    }

    // MARK: - 原生夹具全场景（假时钟推进超时）

    func testNativeFixtureAllScenariosPass() async throws {
        let clock = ComplianceTestVirtualClock()
        let operationClock = ComplianceTestOperationClock(clock: clock)
        let counter = ResourceCounter()
        let executor = try ComplianceNativeExecutor(
            operationClock: operationClock,
            clock: clock,
            operationObserver: ComplianceCountingOperationObserver(counter: counter),
            leaseObserver: ComplianceLeaseObserver(counter: counter)
        )
        let runner = ComplianceRunner(
            mode: .native, executors: [executor], clock: clock
        )
        let runnerTask = Task { await runner.run() }
        await executor.hangGate.waitUntilOpen()
        clock.advance(byMilliseconds: 1_001)
        let report = await runnerTask.value

        XCTAssertTrue(report.passed, report.textSummary)
        XCTAssertEqual(report.exitCode, 0)
        let byID = Dictionary(
            uniqueKeysWithValues: report.scenarioResults.map { ($0.scenarioID, $0) }
        )
        XCTAssertEqual(byID["echo-transform"]?.passed, true)
        XCTAssertEqual(byID["permission-denied"]?.passed, true)
        XCTAssertEqual(byID["stream-ordered-backpressure"]?.passed, true)
        XCTAssertEqual(byID["resource-roundtrip-tamper"]?.passed, true)
        XCTAssertEqual(byID["timeout-hang-cancelled"]?.passed, true)
        XCTAssertEqual(executor.activeOperationCount, 0, "超时后无挂起操作残留")
        try counter.assertNoLeaks()
    }

    // MARK: - 外部内存夹具全场景 + 与原生逐场景一致

    func testExternalMemoryFixtureConsistentWithNative() async throws {
        let clock = ComplianceTestVirtualClock()
        let operationClock = ComplianceTestOperationClock(clock: clock)
        let nativeCounter = ResourceCounter()
        let externalCounter = ResourceCounter()
        let native = try ComplianceNativeExecutor(
            operationClock: operationClock,
            clock: clock,
            operationObserver: ComplianceCountingOperationObserver(counter: nativeCounter),
            leaseObserver: ComplianceLeaseObserver(counter: nativeCounter)
        )
        let external = try ComplianceExternalExecutor(
            operationClock: operationClock,
            clock: clock,
            mode: .memory,
            operationObserver: ComplianceCountingOperationObserver(counter: externalCounter),
            leaseObserver: ComplianceLeaseObserver(counter: externalCounter)
        )
        let runner = ComplianceRunner(
            mode: .all, executors: [native, external], clock: clock
        )
        let runnerTask = Task { await runner.run() }
        // 超时场景按执行器顺序推进假时钟（原生挂起→推进；外部挂起→推进）。
        await native.hangGate.waitUntilOpen()
        clock.advance(byMilliseconds: 1_001)
        await external.hangGate.waitUntilOpen()
        clock.advance(byMilliseconds: 1_001)
        let report = await runnerTask.value

        XCTAssertTrue(report.passed, report.textSummary)
        XCTAssertEqual(report.exitCode, 0)
        for result in report.scenarioResults {
            XCTAssertTrue(result.consistent, "\(result.scenarioID) 双执行器应一致")
            XCTAssertTrue(result.passed, "\(result.scenarioID) 应通过")
        }
        XCTAssertEqual(native.activeOperationCount, 0)
        XCTAssertEqual(external.activeOperationCount, 0)
        try nativeCounter.assertNoLeaks()
        try externalCounter.assertNoLeaks()
    }
}
