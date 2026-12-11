//
// WorkflowExecutorTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T43 声明式工作流执行器单元测试（docs/plugin-implementation-tasks.md T43）：
// - 假执行器（T43FakeNodeExecutor）+ 虚拟时钟 + 任务屏障编排，
//   严禁真实 Task.sleep；节点超时与总期限由 advance 驱动；
// - 预执行拒绝全表（环/悬挂/自引用/无效引用语法/重复节点/缺命令引用/
//   输入不符 schema）零执行；运行时输出不符 outputSchema 记
//   outputValidation；
// - 拓扑与映射：菱形确定性次序、整串引用替换（含对象/数组输出嵌入）、
//   隐式引用排序边、字面量不变；
// - 策略：abort 中途停全部剩余、continue 传递跳过且独立分支继续、
//   部分成功汇总；引用目标未成功时按节点策略处置；
// - 授权：未授权命令零调用且类别 permissionDenied；
// - 超时：节点超时分类 timeout 且迟到输出不入结果与下游；
//   总期限到达 deadlineExceeded 停止后续；
// - 取消：父任务取消时在途节点协作取消、后续不执行；
// - 结尾以 ResourceCounter 断言资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身

/// T07 VirtualClock 的 PluginPlatformClock 适配器：睡眠经 armSleep
/// 注册，由测试 advance 推进（绝不使用真实等待）。
private struct T43VirtualPlatformClock: PluginPlatformClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func sleep(untilMilliseconds deadline: Int64) async {
        await clock.armSleep(untilMilliseconds: deadline).wait()
    }
}

/// 工作流节点假执行器：按命令 ID 配置成功/失败/挂起行为，记录全部
/// 调用（命令、节点、参数）、协作取消与完成信号；以
/// ResourceCounter 为每次执行记账（进入登记、退出核销）。
private final class T43FakeNodeExecutor: WorkflowNodeExecuting, @unchecked Sendable {
    typealias Handler = @Sendable (
        CommandID, [String: JSONValue]
    ) async throws -> JSONValue

    /// 单次调用记录。
    struct RecordedCall: Sendable {
        let commandID: String
        let nodeID: String
        let params: [String: JSONValue]
    }

    private let counter: ResourceCounter
    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]
    private var callsStorage: [RecordedCall] = []
    private var cancelledStorage: [String] = []
    private var finishedStorage: Set<String> = []
    private var finishWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    /// 全部调用记录（按发生次序）。
    var calls: [RecordedCall] {
        let lockGuard1 = LockGuardBox(lock)
        return callsStorage
    }

    /// 被调用命令 ID（按发生次序）。
    var calledCommandIDs: [String] { calls.map(\.commandID) }

    /// 观察到协作取消的命令 ID（按发生次序）。
    var cancelledCommandIDs: [String] {
        let lockGuard2 = LockGuardBox(lock)
        return cancelledStorage
    }

    /// 指定命令最近一次调用的参数（映射后）。
    func params(forCommand raw: String) -> [String: JSONValue]? {
        calls.last(where: { $0.commandID == raw })?.params
    }

    /// 配置命令处理闭包。
    func setHandler(command raw: String, handler: @escaping Handler) {
        let lockGuard5 = LockGuardBox(lock)
        handlers[raw] = handler
    }

    /// 配置命令恒成功返回固定输出。
    func succeed(command raw: String, output: JSONValue) {
        setHandler(command: raw) { _, _ in output }
    }

    /// 配置命令恒抛固定结构化错误。
    func fail(command raw: String, error: PluginError) {
        setHandler(command: raw) { _, _ in throw error }
    }

    /// 配置命令挂起于屏障：放行后返回 output；任务被取消时记录
    /// 取消，并按 lateOutputOnCancellation 决定迟到返回或重抛取消
    /// （用于迟到输出丢弃与协作取消两类场景）。
    func suspend(
        command raw: String,
        barrier: TaskBarrier,
        phase: String,
        output: JSONValue,
        lateOutputOnCancellation: JSONValue? = nil
    ) {
        setHandler(command: raw) { [weak self] _, _ in
            do {
                try await barrier.arriveAndWait(at: phase)
                return output
            } catch is CancellationError {
                self?.recordCancellation(command: raw)
                if let lateOutputOnCancellation { return lateOutputOnCancellation }
                throw CancellationError()
            }
        }
    }

    /// 确定性等待指定节点执行结束（成功/失败/取消退出均算）。
    func waitForFinish(nodeID: String) async {
        await withCheckedContinuation {
            (continuation: CheckedContinuation<Void, Never>) in
            let lockGuard4 = LockGuardBox(lock)
            if finishedStorage.contains(nodeID) {
                continuation.resume()
                return
            }
            finishWaiters[nodeID, default: []].append(continuation)
        }
    }

    func executeNode(
        commandID: CommandID,
        params: [String: JSONValue],
        context: WorkflowNodeExecutionContext
    ) async throws -> JSONValue {
        let handler = lock.withLock { () -> Handler? in
            callsStorage.append(RecordedCall(
                commandID: commandID.rawValue, nodeID: context.nodeID, params: params
            ))
            return handlers[commandID.rawValue]
        }

        counter.acquire(.task, identifier: "node-\(context.nodeID)")
        defer {
            counter.release(.task, identifier: "node-\(context.nodeID)")
            signalFinish(nodeID: context.nodeID)
        }
        guard let handler else {
            throw PluginError.businessFailure(
                "假执行器未配置命令：\(commandID.rawValue)"
            )
        }
        return try await handler(commandID, params)
    }

    private func recordCancellation(command raw: String) {
        let lockGuard2 = LockGuardBox(lock)
        cancelledStorage.append(raw)
    }

    private func signalFinish(nodeID: String) {
        let lockGuard1 = LockGuardBox(lock)
        finishedStorage.insert(nodeID)
        let waiters = finishWaiters.removeValue(forKey: nodeID) ?? []
        for waiter in waiters { waiter.resume() }
    }
}

// MARK: - 测试主体

/// @unchecked Sendable 盒子：让非 Sendable 测试替身跨入 Task 闭包（测试串行执行）。
private struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
}

final class WorkflowExecutorTests: XCTestCase {
    // MARK: 构造辅助

    /// 命令原始 ID（节点 c → com.example.flow.c）。
    private func cmd(_ nodeID: String) -> String { "com.example.flow.\(nodeID)" }

    /// 构造节点 JSON 值（command 缺省为 cmd(id)）。
    private func nodeJSON(
        id: String,
        command: String? = nil,
        dependsOn: [String] = [],
        params: [String: JSONValue] = [:],
        policy: WorkflowErrorPolicy? = nil,
        timeoutMs: Int? = nil
    ) -> JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "type": .string("command"),
            "command": .string(command ?? cmd(id))
        ]
        if !dependsOn.isEmpty {
            object["dependsOn"] = .array(dependsOn.map { .string($0) })
        }
        if !params.isEmpty { object["params"] = .object(params) }
        if let policy { object["errorPolicy"] = .string(policy.rawValue) }
        if let timeoutMs { object["timeoutMs"] = .number(.int(Int64(timeoutMs))) }
        return .object(object)
    }

    /// 组装工作流定义并经冻结模型解码。
    private func definition(
        inputSchema: JSONValue? = nil,
        outputSchema: JSONValue? = nil,
        nodes: [JSONValue]
    ) throws -> WorkflowDefinition {
        var object: [String: JSONValue] = [
            "workflowVersion": .number(.int(1)),
            "id": .string("com.example.flow.main"),
            "nodes": .array(nodes)
        ]
        if let inputSchema { object["inputSchema"] = inputSchema }
        if let outputSchema { object["outputSchema"] = outputSchema }
        return try WorkflowDefinition(json: .object(object), path: .root)
    }

    /// 本轮授权集（字面量命令原始 ID → CommandID 集）。
    private func authorized(_ raws: String...) -> Set<CommandID> {
        Set(raws.map { try! CommandID($0) })
    }

    /// 定义内全部节点命令构成的授权集（拒绝用例取全集以排除授权干扰）。
    private func allCommands(of definition: WorkflowDefinition) -> Set<CommandID> {
        Set(definition.nodes.compactMap { $0.command })
    }

    /// 组装执行器（假执行器 + 虚拟时钟适配）。
    private func makeExecutor(
        fake: T43FakeNodeExecutor, clock: VirtualClock
    ) -> WorkflowExecutor {
        WorkflowExecutor(
            nodeExecutor: fake, clock: T43VirtualPlatformClock(clock: clock)
        )
    }

    /// 预执行拒绝断言：结构化拒绝、零执行、资源计数归零。
    private func assertRejected(
        definition: WorkflowDefinition,
        category: WorkflowFailureCategory,
        input: JSONValue = .object([:]),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: input,
            authorizedCommands: allCommands(of: definition)
        )
        XCTAssertEqual(result.status, .rejected, "应预执行拒绝", file: file, line: line)
        XCTAssertEqual(result.failureCategory, category, file: file, line: line)
        XCTAssertTrue(result.nodeResults.isEmpty, "拒绝时无节点记录", file: file, line: line)
        XCTAssertNil(result.output, "拒绝时无最终输出", file: file, line: line)
        XCTAssertFalse(result.rejectionIssues.isEmpty, "拒绝须带问题清单", file: file, line: line)
        XCTAssertTrue(fake.calls.isEmpty, "预执行拒绝须零执行：\(fake.calls)", file: file, line: line)
        assertNoLeaks(counter, "预执行拒绝资源归零", file: file, line: line)
    }

    // MARK: 拓扑与参数映射

    /// 菱形依赖：声明序打乱时拓扑仍确定（声明序为同层决胜），
    /// 参数引用整串替换为上游输出对象，汇点组装为最终输出。
    func testDiamondDependenciesDeterministicOrderAndMapping() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.succeed(command: cmd("a"), output: .object(["v": .string("A")]))
        fake.succeed(command: cmd("b"), output: .object(["v": .string("B")]))
        fake.succeed(command: cmd("c"), output: .object(["v": .string("C")]))
        fake.succeed(command: cmd("d"), output: .object(["v": .string("D")]))
        // 声明序 d,c,b,a：拓扑须为 a,c,b,d（同层按声明序决胜）。
        let definition = try definition(nodes: [
            nodeJSON(id: "d", dependsOn: ["b", "c"], params: [
                "fromB": .string("${node.b.output}"),
                "fromC": .string("${node.c.output}")
            ]),
            nodeJSON(id: "c", dependsOn: ["a"]),
            nodeJSON(id: "b", dependsOn: ["a"], params: [
                "fromA": .string("${node.a.output}")
            ]),
            nodeJSON(id: "a")
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("a"), cmd("b"), cmd("c"), cmd("d"))
        )

        XCTAssertEqual(result.status, .succeeded)
        XCTAssertNil(result.failureCategory)
        XCTAssertEqual(fake.calledCommandIDs, [cmd("a"), cmd("c"), cmd("b"), cmd("d")])
        XCTAssertEqual(result.nodeResults.map(\.nodeID), ["a", "c", "b", "d"])
        XCTAssertTrue(result.nodeResults.allSatisfy { $0.status == .succeeded })
        // 整串引用替换为被引节点输出对象（任意 JSON 值原样嵌入）。
        XCTAssertEqual(
            fake.params(forCommand: cmd("b"))?["fromA"],
            .object(["v": .string("A")])
        )
        XCTAssertEqual(
            fake.params(forCommand: cmd("d"))?["fromB"],
            .object(["v": .string("B")])
        )
        XCTAssertEqual(
            fake.params(forCommand: cmd("d"))?["fromC"],
            .object(["v": .string("C")])
        )
        // 最终输出仅含汇点 d（键为节点 ID）。
        XCTAssertEqual(
            result.output,
            .object(["d": .object(["v": .string("D")])])
        )
        assertNoLeaks(counter)
    }

    /// 隐式引用边：消费者声明在前、无 dependsOn，仅靠参数引用
    /// `${node.producer.output}` 排序到生产者之后执行；嵌套数组/
    /// 对象中的整串引用同样替换，字面量（含非整串引用形态）不变。
    func testImplicitReferenceOrderingAndRecursiveMapping() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        let producerOutput: JSONValue = .object([
            "items": .array([.number(.int(1)), .number(.int(2))])
        ])
        fake.succeed(command: cmd("producer"), output: producerOutput)
        fake.succeed(command: cmd("consumer"), output: .string("done"))
        let definition = try definition(nodes: [
            nodeJSON(id: "consumer", params: [
                "payload": .string("${node.producer.output}"),
                "nested": .object([
                    "arr": .array([
                        .string("${node.producer.output}"),
                        .string("price=$5")
                    ])
                ]),
                "count": .number(.int(3)),
                "flag": .bool(true),
                "nothing": .null,
                "prefix": .string("pre-${node.producer.output}")
            ]),
            nodeJSON(id: "producer")
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("producer"), cmd("consumer"))
        )

        XCTAssertEqual(result.status, .succeeded)
        // 隐式边使排序为 producer → consumer（与声明序相反）。
        XCTAssertEqual(fake.calledCommandIDs, [cmd("producer"), cmd("consumer")])
        let mapped = try XCTUnwrap(fake.params(forCommand: cmd("consumer")))
        // 整串引用 → 对象输出原样嵌入（含嵌套数组元素）。
        XCTAssertEqual(mapped["payload"], producerOutput)
        XCTAssertEqual(
            mapped["nested"],
            .object([
                "arr": .array([producerOutput, .string("price=$5")])
            ])
        )
        // 字面量不变。
        XCTAssertEqual(mapped["count"], .number(.int(3)))
        XCTAssertEqual(mapped["flag"], .bool(true))
        XCTAssertEqual(mapped["nothing"], .null)
        // 非整串引用形态为纯字面量，不替换。
        XCTAssertEqual(mapped["prefix"], .string("pre-${node.producer.output}"))
        XCTAssertEqual(result.output, .object(["consumer": .string("done")]))
        assertNoLeaks(counter)
    }

    /// 数组输出整串嵌入：引用值替换为数组本体而非字符串形态。
    func testArrayOutputEmbeddedWholly() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.succeed(
            command: cmd("src"),
            output: .array([.string("x"), .number(.int(2)), .bool(false)])
        )
        fake.succeed(command: cmd("dst"), output: .number(.int(9)))
        let definition = try definition(nodes: [
            nodeJSON(id: "src"),
            nodeJSON(id: "dst", params: ["in": .string("${node.src.output}")])
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("src"), cmd("dst"))
        )

        XCTAssertEqual(result.status, .succeeded)
        XCTAssertEqual(
            fake.params(forCommand: cmd("dst"))?["in"],
            .array([.string("x"), .number(.int(2)), .bool(false)])
        )
        assertNoLeaks(counter)
    }

    /// 节点耗时由注入时钟测得：假处理推进虚拟时钟 7ms 后返回，
    /// 节点记录耗时为 7ms；后继节点自身不推进则耗时 0。
    func testNodeDurationMeasuredByInjectedClock() async throws {
        let counter = ResourceCounter()
        let clock = VirtualClock()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.setHandler(command: cmd("a")) { _, _ in
            clock.advance(byMilliseconds: 7)
            return .string("A")
        }
        fake.succeed(command: cmd("b"), output: .string("B"))
        let definition = try definition(nodes: [
            nodeJSON(id: "a"),
            nodeJSON(id: "b", dependsOn: ["a"])
        ])
        let executor = makeExecutor(fake: fake, clock: clock)
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("a"), cmd("b"))
        )

        XCTAssertEqual(result.status, .succeeded)
        XCTAssertEqual(result.nodeResult(for: "a")?.durationMilliseconds, 7)
        XCTAssertEqual(result.nodeResult(for: "b")?.durationMilliseconds, 0)
        assertNoLeaks(counter)
    }

    // MARK: 错误策略

    /// abort（缺省）：中途节点失败即停全部剩余，独立分支亦不执行，
    /// 整体失败且汇点类别为失败节点类别。
    func testAbortStopsAllRemainingNodes() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.succeed(command: cmd("a"), output: .string("A"))
        fake.fail(
            command: cmd("b"),
            error: PluginError.businessFailure("节点 b 业务失败")
        )
        fake.succeed(command: cmd("c"), output: .string("C"))
        fake.succeed(command: cmd("d"), output: .string("D"))
        let definition = try definition(nodes: [
            nodeJSON(id: "a"),
            nodeJSON(id: "b"),
            nodeJSON(id: "c"),
            nodeJSON(id: "d")
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("a"), cmd("b"), cmd("c"), cmd("d"))
        )

        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.failureCategory, .businessFailure)
        XCTAssertNil(result.output)
        XCTAssertEqual(fake.calledCommandIDs, [cmd("a"), cmd("b")])
        XCTAssertEqual(result.nodeResult(for: "a")?.status, .succeeded)
        XCTAssertEqual(result.nodeResult(for: "b")?.status, .failed)
        XCTAssertEqual(result.nodeResult(for: "b")?.failureCategory, .businessFailure)
        XCTAssertEqual(result.nodeResult(for: "c")?.status, .skipped)
        XCTAssertEqual(result.nodeResult(for: "d")?.status, .skipped)
        assertNoLeaks(counter)
    }

    /// continue：失败节点记账，其传递依赖者跳过，独立分支继续；
    /// 整体部分成功，最终输出只含成功汇点。
    func testContinueSkipsDependentsTransitivelyAndPartialSuccess() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.fail(
            command: cmd("a"),
            error: PluginError.businessFailure("节点 a 业务失败")
        )
        fake.succeed(command: cmd("b"), output: .string("B"))
        fake.succeed(command: cmd("c"), output: .string("C"))
        fake.succeed(command: cmd("d"), output: .string("D"))
        let definition = try definition(nodes: [
            nodeJSON(id: "a", policy: .continue),
            nodeJSON(id: "b", dependsOn: ["a"], policy: .continue),
            nodeJSON(id: "c", dependsOn: ["b"], policy: .continue),
            nodeJSON(id: "d")
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("a"), cmd("b"), cmd("c"), cmd("d"))
        )

        XCTAssertEqual(result.status, .partiallySucceeded)
        XCTAssertNil(result.failureCategory)
        XCTAssertEqual(fake.calledCommandIDs, [cmd("a"), cmd("d")])
        XCTAssertEqual(result.nodeResult(for: "a")?.status, .failed)
        XCTAssertEqual(result.nodeResult(for: "b")?.status, .skipped)
        XCTAssertEqual(
            result.nodeResult(for: "b")?.failureCategory, .dependencyUnavailable
        )
        XCTAssertEqual(result.nodeResult(for: "c")?.status, .skipped)
        XCTAssertEqual(
            result.nodeResult(for: "c")?.failureCategory, .dependencyUnavailable
        )
        XCTAssertEqual(result.nodeResult(for: "d")?.status, .succeeded)
        // 汇点 c（跳过）与 d（成功）：仅 d 进入最终输出。
        XCTAssertEqual(result.output, .object(["d": .string("D")]))
        assertNoLeaks(counter)
    }

    /// 引用目标失败（隐式依赖未成功）且消费者策略为 continue：
    /// 消费者跳过、不以空值冒充输出、执行缝隙零调用；独立汇点继续。
    func testReferenceToFailedNodeContinueSkipsConsumer() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.fail(
            command: cmd("p"),
            error: PluginError.businessFailure("生产者失败")
        )
        fake.succeed(command: cmd("consumer"), output: .string("never"))
        fake.succeed(command: cmd("s"), output: .string("S"))
        let definition = try definition(nodes: [
            nodeJSON(id: "p", policy: .continue),
            nodeJSON(
                id: "consumer",
                params: ["in": .string("${node.p.output}")],
                policy: .continue
            ),
            nodeJSON(id: "s")
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("p"), cmd("consumer"), cmd("s"))
        )

        XCTAssertEqual(result.status, .partiallySucceeded)
        XCTAssertEqual(fake.calledCommandIDs, [cmd("p"), cmd("s")])
        XCTAssertEqual(result.nodeResult(for: "consumer")?.status, .skipped)
        XCTAssertEqual(
            result.nodeResult(for: "consumer")?.failureCategory,
            .dependencyUnavailable
        )
        XCTAssertEqual(result.output, .object(["s": .string("S")]))
        assertNoLeaks(counter)
    }

    /// 引用目标失败且消费者策略为 abort（缺省）：整单失败，
    /// 后续独立节点亦跳过。
    func testReferenceToFailedNodeAbortFailsWholeRun() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.fail(
            command: cmd("p"),
            error: PluginError.businessFailure("生产者失败")
        )
        fake.succeed(command: cmd("consumer"), output: .string("never"))
        fake.succeed(command: cmd("t"), output: .string("T"))
        let definition = try definition(nodes: [
            nodeJSON(id: "p", policy: .continue),
            nodeJSON(id: "consumer", params: ["in": .string("${node.p.output}")]),
            nodeJSON(id: "t")
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("p"), cmd("consumer"), cmd("t"))
        )

        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.failureCategory, .dependencyUnavailable)
        XCTAssertNil(result.output)
        XCTAssertEqual(fake.calledCommandIDs, [cmd("p")])
        XCTAssertEqual(result.nodeResult(for: "consumer")?.status, .skipped)
        XCTAssertEqual(result.nodeResult(for: "t")?.status, .skipped)
        assertNoLeaks(counter)
    }

    // MARK: 授权

    /// 未授权命令：节点以 permissionDenied 失败、执行缝隙零调用、
    /// 其输出不进入下游（依赖者跳过），独立分支继续（部分成功）。
    func testUnauthorizedCommandNeverInvokesExecutor() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.succeed(command: cmd("a"), output: .string("A"))
        fake.succeed(command: cmd("b"), output: .string("secret-out"))
        fake.succeed(command: cmd("c"), output: .string("C"))
        fake.succeed(command: cmd("d"), output: .string("D"))
        let definition = try definition(nodes: [
            nodeJSON(id: "a"),
            nodeJSON(id: "b", policy: .continue),
            nodeJSON(id: "c", dependsOn: ["b"], policy: .continue),
            nodeJSON(id: "d")
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        // 授权集独缺 b 的命令（非授权不继承）。
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("a"), cmd("c"), cmd("d"))
        )

        XCTAssertEqual(result.status, .partiallySucceeded)
        XCTAssertEqual(fake.calledCommandIDs, [cmd("a"), cmd("d")])
        XCTAssertEqual(result.nodeResult(for: "b")?.status, .failed)
        XCTAssertEqual(
            result.nodeResult(for: "b")?.failureCategory, .permissionDenied
        )
        XCTAssertEqual(result.nodeResult(for: "b")?.durationMilliseconds, 0)
        XCTAssertEqual(result.nodeResult(for: "c")?.status, .skipped)
        XCTAssertEqual(result.nodeResult(for: "d")?.status, .succeeded)
        XCTAssertEqual(result.output, .object(["a": .string("A"), "d": .string("D")]))
        assertNoLeaks(counter)
    }

    /// 未授权且策略为 abort（缺省）：整单失败，类别 permissionDenied，
    /// 后续节点不执行。
    func testUnauthorizedAbortFailsRun() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.succeed(command: cmd("a"), output: .string("A"))
        fake.succeed(command: cmd("b"), output: .string("B"))
        let definition = try definition(nodes: [
            nodeJSON(id: "a"),
            nodeJSON(id: "b")
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized()
        )

        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.failureCategory, .permissionDenied)
        XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertEqual(result.nodeResult(for: "a")?.status, .failed)
        XCTAssertEqual(result.nodeResult(for: "a")?.failureCategory, .permissionDenied)
        XCTAssertEqual(result.nodeResult(for: "b")?.status, .skipped)
        assertNoLeaks(counter)
    }

    // MARK: 超时与总期限

    /// 节点超时：注入时钟竞速胜出，类别 timeout；迟到输出（执行器
    /// 忽略取消而返回）被丢弃，不进入结果、不喂给下游；依赖者跳过，
    /// 独立分支继续（部分成功）。
    func testNodeTimeoutDiscardsLateOutput() async throws {
        let counter = ResourceCounter()
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "t43-node-timeout")
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.suspend(
            command: cmd("a"), barrier: barrier, phase: "a-hold",
            output: .string("on-time"),
            lateOutputOnCancellation: .string("LATE")
        )
        fake.succeed(command: cmd("b"), output: .string("B"))
        fake.succeed(command: cmd("c"), output: .string("C"))
        let definition = try definition(nodes: [
            nodeJSON(id: "a", policy: .continue, timeoutMs: 100),
            nodeJSON(id: "b", dependsOn: ["a"], policy: .continue),
            nodeJSON(id: "c")
        ])
        let executor = makeExecutor(fake: fake, clock: clock)
        let executorBox = SendableBox(value: executor)
        let authorizedCommands = authorized(cmd("a"), cmd("b"), cmd("c"))
        let runTask = Task {
            await executorBox.value.run(
                definition: definition, input: .object([:]),
                authorizedCommands: authorizedCommands
            )
        }
        try await barrier.waitForArrivals(1, at: "a-hold")
        // 等待竞速睡眠登记后推进虚拟时钟到节点期限。
        await clock.waitForArmedSleepers(1)
        clock.advance(byMilliseconds: 100)
        let result = await runTask.value
        // 迟到返回已在后台发生并被竞速盒丢弃后，再行断言。
        await fake.waitForFinish(nodeID: "a")

        XCTAssertEqual(result.status, .partiallySucceeded)
        XCTAssertEqual(result.nodeResult(for: "a")?.status, .failed)
        XCTAssertEqual(result.nodeResult(for: "a")?.failureCategory, .timeout)
        XCTAssertEqual(result.nodeResult(for: "a")?.durationMilliseconds, 100)
        XCTAssertEqual(result.nodeResult(for: "b")?.status, .skipped)
        XCTAssertEqual(
            result.nodeResult(for: "b")?.failureCategory, .dependencyUnavailable
        )
        XCTAssertEqual(result.nodeResult(for: "c")?.status, .succeeded)
        // 迟到输出不入结果、不喂下游：b 从未被调用，输出仅含 c。
        XCTAssertEqual(fake.calledCommandIDs, [cmd("a"), cmd("c")])
        XCTAssertEqual(result.output, .object(["c": .string("C")]))
        XCTAssertEqual(fake.cancelledCommandIDs, [cmd("a")])
        assertNoLeaks(counter)
    }

    /// 总期限到达：停止后续节点，整体以 deadlineExceeded 汇总失败；
    /// 在途节点按总期限裁决（非节点 timeout）。
    func testOverallDeadlineStopsSubsequentNodes() async throws {
        let counter = ResourceCounter()
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "t43-overall-deadline")
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.suspend(
            command: cmd("a"), barrier: barrier, phase: "a-hold",
            output: .string("A")
        )
        fake.succeed(command: cmd("b"), output: .string("B"))
        let definition = try definition(nodes: [
            nodeJSON(id: "a"),
            nodeJSON(id: "b", dependsOn: ["a"])
        ])
        let executor = makeExecutor(fake: fake, clock: clock)
        let executorBox = SendableBox(value: executor)
        let authorizedCommands = authorized(cmd("a"), cmd("b"))
        let runTask = Task {
            await executorBox.value.run(
                definition: definition, input: .object([:]),
                authorizedCommands: authorizedCommands,
                options: WorkflowRunOptions(overallDeadlineMilliseconds: 500)
            )
        }
        try await barrier.waitForArrivals(1, at: "a-hold")
        await clock.waitForArmedSleepers(1)
        clock.advance(byMilliseconds: 500)
        let result = await runTask.value
        await fake.waitForFinish(nodeID: "a")

        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.failureCategory, .deadlineExceeded)
        XCTAssertNil(result.output)
        XCTAssertEqual(result.nodeResult(for: "a")?.status, .failed)
        XCTAssertEqual(
            result.nodeResult(for: "a")?.failureCategory, .deadlineExceeded
        )
        XCTAssertEqual(result.nodeResult(for: "a")?.durationMilliseconds, 500)
        XCTAssertEqual(result.nodeResult(for: "b")?.status, .skipped)
        XCTAssertEqual(
            result.nodeResult(for: "b")?.failureCategory, .deadlineExceeded
        )
        XCTAssertEqual(fake.calledCommandIDs, [cmd("a")])
        assertNoLeaks(counter)
    }

    // MARK: 取消

    /// 父任务取消：在途节点经协作取消收敛（类别 cancelled），
    /// 后续节点不执行，整体状态 cancelled。
    func testParentCancellationCancelsInFlightAndSkipsRest() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "t43-parent-cancel")
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.suspend(
            command: cmd("a"), barrier: barrier, phase: "a-hold",
            output: .string("A")
        )
        fake.succeed(command: cmd("b"), output: .string("B"))
        fake.succeed(command: cmd("c"), output: .string("C"))
        let definition = try definition(nodes: [
            nodeJSON(id: "a"),
            nodeJSON(id: "b", dependsOn: ["a"]),
            nodeJSON(id: "c")
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let executorBox = SendableBox(value: executor)
        let authorizedCommands = authorized(cmd("a"), cmd("b"), cmd("c"))
        let runTask = Task {
            await executorBox.value.run(
                definition: definition, input: .object([:]),
                authorizedCommands: authorizedCommands
            )
        }
        try await barrier.waitForArrivals(1, at: "a-hold")
        runTask.cancel()
        let result = await runTask.value
        await fake.waitForFinish(nodeID: "a")

        XCTAssertEqual(result.status, .cancelled)
        XCTAssertEqual(result.failureCategory, .cancelled)
        XCTAssertNil(result.output)
        XCTAssertEqual(result.nodeResult(for: "a")?.status, .cancelled)
        XCTAssertEqual(result.nodeResult(for: "a")?.failureCategory, .cancelled)
        XCTAssertEqual(result.nodeResult(for: "b")?.status, .skipped)
        XCTAssertEqual(result.nodeResult(for: "b")?.failureCategory, .cancelled)
        XCTAssertEqual(result.nodeResult(for: "c")?.status, .skipped)
        XCTAssertEqual(result.nodeResult(for: "c")?.failureCategory, .cancelled)
        XCTAssertEqual(fake.calledCommandIDs, [cmd("a")])
        XCTAssertEqual(fake.cancelledCommandIDs, [cmd("a")])
        assertNoLeaks(counter)
    }

    // MARK: 预执行拒绝全表

    /// 依赖环（显式 dependsOn 互指）→ invalidWorkflow 拒绝。
    func testCycleViaDependsOnRejected() async throws {
        let definition = try definition(nodes: [
            nodeJSON(id: "a", dependsOn: ["b"]),
            nodeJSON(id: "b", dependsOn: ["a"])
        ])
        await assertRejected(definition: definition, category: .invalidWorkflow)
    }

    /// 仅靠参数引用构成的环（校验器的环检测只看 dependsOn）→
    /// 执行器拓扑计算（含隐式引用边）拒绝，零执行。
    func testCycleViaReferencesOnlyRejected() async throws {
        let definition = try definition(nodes: [
            nodeJSON(id: "a", params: ["in": .string("${node.b.output}")]),
            nodeJSON(id: "b", params: ["in": .string("${node.a.output}")])
        ])
        await assertRejected(definition: definition, category: .invalidWorkflow)
    }

    /// 悬挂依赖（dependsOn 不存在节点）→ invalidWorkflow 拒绝。
    func testDanglingDependencyRejected() async throws {
        let definition = try definition(nodes: [
            nodeJSON(id: "a", dependsOn: ["ghost"])
        ])
        await assertRejected(definition: definition, category: .invalidWorkflow)
    }

    /// 自引用（节点引用自身输出）→ invalidWorkflow 拒绝。
    func testSelfReferenceRejected() async throws {
        let definition = try definition(nodes: [
            nodeJSON(id: "a", params: ["in": .string("${node.a.output}")])
        ])
        await assertRejected(definition: definition, category: .invalidWorkflow)
    }

    /// 无效引用语法（非 .output 后缀）→ invalidWorkflow 拒绝。
    func testInvalidReferenceSyntaxRejected() async throws {
        let definition = try definition(nodes: [
            nodeJSON(id: "a"),
            nodeJSON(id: "b", params: ["in": .string("${node.a.result}")])
        ])
        await assertRejected(definition: definition, category: .invalidWorkflow)
    }

    /// 节点 ID 重复 → invalidWorkflow 拒绝。
    func testDuplicateNodeIDRejected() async throws {
        let definition = try definition(nodes: [
            nodeJSON(id: "a", command: cmd("a")),
            nodeJSON(id: "a", command: cmd("a2"))
        ])
        await assertRejected(definition: definition, category: .invalidWorkflow)
    }

    /// 命令节点缺命令引用 → invalidWorkflow 拒绝（冻结校验口径）。
    func testMissingCommandReferenceRejected() async throws {
        let definition = try definition(nodes: [
            .object([
                "id": .string("a"),
                "type": .string("command")
            ])
        ])
        await assertRejected(definition: definition, category: .invalidWorkflow)
    }

    /// 输入不符 inputSchema → inputValidation 拒绝，零执行。
    func testInputSchemaMismatchRejected() async throws {
        let inputSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("text")]),
            "properties": .object([
                "text": .object(["type": .string("string")])
            ])
        ])
        let definition = try definition(
            inputSchema: inputSchema,
            nodes: [nodeJSON(id: "a")]
        )
        await assertRejected(
            definition: definition, category: .inputValidation,
            input: .object(["text": .number(.int(3))])
        )
    }

    // MARK: 输出校验

    /// 最终输出不符 outputSchema（运行时）：节点记录成功，整体以
    /// outputValidation 失败，组装输出不交付。
    func testOutputSchemaMismatchFailsWithOutputValidation() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.succeed(command: cmd("a"), output: .object(["wrong": .bool(true)]))
        let outputSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("a")]),
            "properties": .object([
                "a": .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("text")]),
                    "properties": .object([
                        "text": .object(["type": .string("string")])
                    ])
                ])
            ])
        ])
        let definition = try definition(
            outputSchema: outputSchema,
            nodes: [nodeJSON(id: "a")]
        )
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("a"))
        )

        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.failureCategory, .outputValidation)
        XCTAssertNil(result.output)
        XCTAssertEqual(result.nodeResult(for: "a")?.status, .succeeded)
        assertNoLeaks(counter)
    }

    /// 最终输出符合 outputSchema 时正常交付（对照正例）。
    func testOutputSchemaMatchSucceeds() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.succeed(command: cmd("a"), output: .object(["text": .string("hi")]))
        let outputSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("a")]),
            "properties": .object([
                "a": .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("text")]),
                    "properties": .object([
                        "text": .object(["type": .string("string")])
                    ])
                ])
            ])
        ])
        let definition = try definition(
            outputSchema: outputSchema,
            nodes: [nodeJSON(id: "a")]
        )
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("a"))
        )

        XCTAssertEqual(result.status, .succeeded)
        XCTAssertEqual(
            result.output,
            .object(["a": .object(["text": .string("hi")])])
        )
        assertNoLeaks(counter)
    }

    // MARK: 脱敏

    /// 失败摘要脱敏：执行缝隙错误信息中的令牌形态经既有口径遮蔽，
    /// 结果记录不回显秘密明文。
    func testFailureSummaryRedactsSecrets() async throws {
        let counter = ResourceCounter()
        let fake = T43FakeNodeExecutor(counter: counter)
        fake.fail(
            command: cmd("a"),
            error: PluginError.businessFailure(
                "上游返回 token=sk-live-secret-value 与 Bearer abcdefghijklmnop 拒绝"
            )
        )
        fake.succeed(command: cmd("b"), output: .string("B"))
        let definition = try definition(nodes: [
            nodeJSON(id: "a", policy: .continue),
            nodeJSON(id: "b")
        ])
        let executor = makeExecutor(fake: fake, clock: VirtualClock())
        let result = await executor.run(
            definition: definition, input: .object([:]),
            authorizedCommands: authorized(cmd("a"), cmd("b"))
        )

        XCTAssertEqual(result.status, .partiallySucceeded)
        let nodeA = try XCTUnwrap(result.nodeResult(for: "a"))
        XCTAssertEqual(nodeA.status, .failed)
        XCTAssertEqual(nodeA.failureCategory, .businessFailure)
        let summary = try XCTUnwrap(nodeA.summary)
        XCTAssertTrue(
            summary.contains("[REDACTED]"),
            "摘要应经脱敏：\(summary)"
        )
        XCTAssertFalse(summary.contains("sk-live-secret-value"))
        XCTAssertFalse(summary.contains("abcdefghijklmnop"))
        assertNoLeaks(counter)
    }
}
