//
// ExternalProcessManagerTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T18 进程管理与握手测试（docs/plugin-sdk-protocol.md 第 6、7、12、13 节）：
// - 直接启动核验：不经 shell——真实直启子进程传参含空格/元字符
//   （如 `; echo pwned`、`$(touch ...)`）不会被 shell 解释，进程正常退出，
//   且命令替换的副作用文件绝不存在；
// - plugin.initialize（host.hello→plugin.hello 语义）握手成功与协商取较小额度（min(host, plugin)）；
// - 身份不符（PluginID 错误）、协议版本不兼容、缺失必需特性三种握手
//   拒绝：拒绝后未进入业务态、会话/通道已关闭、子进程被强杀回收；
// - BoundedStderrBuffer 有界截断（超出上限只保留最新窗口字节）；
// - 健康检查 health.ping 正常应答与注入虚拟时钟期限超时失败；
// - 真实子进程超时强杀无残留：直接启动 /bin/sleep 与忽略 SIGTERM 的
//   perl 纯子进程（不经 shell），推进 VirtualClock 触发 SIGTERM→SIGKILL
//   升级回收，waitUntilExit 完成后用 kill(pid, 0) == -1 (ESRCH) 确认
//   进程彻底消亡；
// - 全程零真实 Task.sleep：期限判定全部由 VirtualClock 推进驱动，
//   并发测试任务用 ResourceCounter 记账，结尾 assertNoLeaks() 归零。
//

import Darwin
import ExtensionTransport
import Foundation
import PluginSDK
import XCTest

final class ExternalProcessManagerTests: XCTestCase {
    // MARK: 夹具

    /// 虚拟时钟 → RPCClock 适配器（测试注入，无真实睡眠）。
    private struct VirtualClockAdapter: RPCClock {
        let clock: VirtualClock

        func nowMilliseconds() -> Int64 {
            clock.currentMilliseconds
        }

        func sleepUntil(deadlineMilliseconds: Int64) async {
            await clock.armSleep(untilMilliseconds: deadlineMilliseconds).wait()
        }
    }

    /// 并发事件记录（顺序断言）。
    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []

        func record(_ event: String) {
            lock.withLock { events.append(event) }
        }

        func snapshot() -> [String] {
            lock.withLock { events }
        }
    }

    /// 记账式并发任务：登记 ResourceCounter，完成/失败后核销。
    @discardableResult
    private func spawn<T: Sendable>(
        _ counter: ResourceCounter,
        identifier: String,
        _ body: @escaping @Sendable () async throws -> T
    ) -> Task<T, Error> {
        counter.acquire(.task, identifier: identifier)
        return Task.detached {
            defer { counter.release(.task, identifier: identifier) }
            return try await body()
        }
    }

    /// 测试假进程句柄：收到任何信号即退出（记录信号序列），
    /// 退出可由测试主动模拟；PID 为 nil（kill(pid, 0) 检查仅用于真实进程）。
    /// transportEndpoint 是宿主侧端点（pair.local）；插件侧通道挂 pair.remote。
    private final class FakeProcessHandle: ExternalProcessHandle, @unchecked Sendable {
        private let lock = NSLock()
        let transportEndpoint: InMemoryRPCTransportEndpoint
        private var signals: [Int32] = []
        private var exited = false
        private var exitStatusStored: Int32 = 0
        private var waiters: [CheckedContinuation<Int32, Never>] = []

        init(transportEndpoint: InMemoryRPCTransportEndpoint) {
            self.transportEndpoint = transportEndpoint
        }

        var recordedSignals: [Int32] {
            lock.withLock { signals }
        }

        var didExit: Bool {
            lock.withLock { exited }
        }

        var processIdentifier: Int32? { nil }
        var isRunning: Bool { lock.withLock { !exited } }
        var stdinWriteHandle: FileHandle? { nil }
        var stderrReadHandle: FileHandle? { nil }

        @discardableResult
        func sendSignal(_ signalNumber: Int32) -> Bool {
            let shouldExit = lock.withLock {
                guard !exited else { return false }
                signals.append(signalNumber)
                return true
            }
            if shouldExit { simulateExit(status: signalNumber) }
            return shouldExit
        }

        /// 测试主动模拟进程退出（干净 EOF 退出等场景）。
        func simulateExit(status: Int32) {
            let woken: [CheckedContinuation<Int32, Never>] = lock.withLock {
                guard !exited else { return [] }
                exited = true
                exitStatusStored = status
                let drained = waiters
                waiters.removeAll()
                return drained
            }
            for waiter in woken { waiter.resume(returning: status) }
        }

        func waitUntilExit() async -> Int32 {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Int32, Never>) in
                var immediate: Int32?
                lock.lock()
                if exited {
                    immediate = exitStatusStored
                } else {
                    waiters.append(continuation)
                }
                lock.unlock()
                if let immediate { continuation.resume(returning: immediate) }
            }
        }
    }

    /// 假启动器：返回注入的假进程句柄与内存传输端点（确定性握手测试）。
    private struct FakeLauncher: ExternalProcessLauncher {
        let handle: FakeProcessHandle

        func launch(
            _ spec: ExternalProcessSpec,
            stderrSink: @escaping @Sendable (Data) -> Void
        ) async throws -> ExternalProcessLaunch {
            ExternalProcessLaunch(handle: handle, transport: handle.transportEndpoint)
        }
    }

    /// plugin.hello 自报结果 JSON（握手测试夹具）。
    private func pluginHelloJSON(
        pluginID: String,
        version: String,
        protocolVersion: Int,
        features: [String],
        limits: NegotiationLimits
    ) -> JSONValue {
        .object([
            "pluginID": .string(pluginID),
            "pluginVersion": .string(version),
            "protocolVersion": .number(.int(Int64(protocolVersion))),
            "features": .array(features.map { .string($0) }),
            "limits": limits.jsonRepresentation,
            "serviceContracts": .array([])
        ])
    }

    /// plugin.initialize 期望夹具（清单固化：ID / 版本范围 / 必需特性 / 额度提案）。
    private func makeExpectations(sessionID: SessionID) throws -> HandshakeExpectations {
        try HandshakeExpectations.make(
            pluginID: PluginID("com.example.proc-tools"),
            sessionID: sessionID,
            protocolVersions: [.v1],
            hostAPI: SemanticVersion(parsing: "1.0.0"),
            requiredFeatures: ["typedCommands"],
            hostLimits: .defaults,
            allowedPluginVersions: VersionRange(parsing: ">=1.0.0 <2.0.0")
        )
    }

    /// 构造经内存传输对的会话（真实启动器不参与；进程为假句柄）。
    private func makeInMemorySession(
        handle: FakeProcessHandle,
        expectations: HandshakeExpectations,
        clock: VirtualClock
    ) throws -> ExternalProcessSession {
        try ExternalProcessSession(
            spec: try ExternalProcessSpec(executablePath: "/usr/bin/true", arguments: []),
            expectations: expectations,
            launcher: FakeLauncher(handle: handle),
            clock: VirtualClockAdapter(clock: clock)
        )
    }

    /// 构造握手成功（ready）的会话夹具：内存传输对 + 应答 plugin.initialize（host.hello 语义）的
    /// 插件侧通道 + 已完成握手。
    private func makeReadySession(
        clock: VirtualClock,
        sessionID: SessionID,
        pluginLimits: NegotiationLimits,
        onHello: (@Sendable (InitializeParams) -> Void)? = nil
    ) async throws -> (
        session: ExternalProcessSession,
        handle: FakeProcessHandle,
        pair: InMemoryRPCTransportPair,
        pluginChannel: BidirectionalRPCChannel
    ) {
        let pair = InMemoryRPCTransportPair()
        let handle = FakeProcessHandle(transportEndpoint: pair.local)
        let session = try makeInMemorySession(
            handle: handle, expectations: try makeExpectations(sessionID: sessionID), clock: clock
        )
        let hello = pluginHelloJSON(
            pluginID: "com.example.proc-tools",
            version: "1.4.2",
            protocolVersion: 1,
            features: ["typedCommands", "streamAppend"],
            limits: pluginLimits
        )
        let pluginChannel = BidirectionalRPCChannel(
            identifier: "plugin", transport: pair.remote,
            clock: VirtualClockAdapter(clock: clock)
        )
        await pluginChannel.setRequestHandler(HandshakeProtocol.handshakeMethod) { request in
            if let onHello, let params = try? InitializeParams(json: request.params, path: .root) {
                onHello(params)
            }
            return hello
        }
        await pluginChannel.start()
        _ = try await session.start()
        return (session, handle, pair, pluginChannel)
    }

    // MARK: BoundedStderrBuffer 有界截断

    func testBoundedStderrBufferKeepsOnlyLatestWindow() throws {
        let buffer = try BoundedStderrBuffer(byteLimit: 8)
        buffer.append(Data([1, 2, 3]))
        XCTAssertEqual(buffer.currentByteCount, 3)
        XCTAssertEqual(buffer.droppedByteCount, 0)
        XCTAssertFalse(buffer.isTruncated)

        // 累计 10 字节 > 8 上限：丢弃最旧 2 字节，保留最新窗口
        buffer.append(Data([4, 5, 6, 7, 8, 9, 10]))
        XCTAssertEqual(buffer.totalReceivedByteCount, 10)
        XCTAssertEqual(buffer.droppedByteCount, 2)
        XCTAssertTrue(buffer.isTruncated)
        XCTAssertEqual(Array(buffer.currentData), [3, 4, 5, 6, 7, 8, 9, 10])

        // 后续追加继续只保留最新窗口字节，总数受控
        buffer.append(Data(repeating: 0xAA, count: 100))
        XCTAssertEqual(buffer.currentByteCount, 8)
        XCTAssertEqual(buffer.totalReceivedByteCount, 110)
        XCTAssertEqual(buffer.droppedByteCount, 102)

        // 上限必须为正数
        XCTAssertThrowsError(try BoundedStderrBuffer(byteLimit: 0))
    }

    // MARK: 直接启动核验（不经 shell）

    func testDirectLaunchPassesArgumentsLiterallyWithoutShell() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter, identifier: "t18-direct-launch")
        defer { storage.cleanup() }
        let stderrBuffer = try BoundedStderrBuffer(byteLimit: 4096)

        // 命令替换注入参数：若经 shell 会被解释执行并创建标记文件
        let markerPath = storage.rootDirectoryURL
            .appendingPathComponent("pwned-marker").path
        let injectionArgument = "$(touch \(markerPath))"
        let spec = try ExternalProcessSpec(
            executablePath: "/bin/echo",
            arguments: ["RAW;", "echo pwned", "a b|c", injectionArgument],
            workingDirectoryURL: storage.rootDirectoryURL
        )

        let launcher = FoundationProcessLauncher()
        let launch = try await launcher.launch(spec, stderrSink: { stderrBuffer.append($0) })

        // 读取全部 stdout（帧流传输端点）直到 EOF
        var stdout = Data()
        while let chunk = try await launch.transport.read() {
            stdout.append(chunk)
        }
        let status = await launch.handle.waitUntilExit()
        await launch.transport.close()

        XCTAssertEqual(status, 0, "子进程应正常退出")
        XCTAssertFalse(launch.handle.isRunning)

        // 参数逐条按字面量传递（含空格与元字符）；无 shell 解释产生的额外输出
        let text = String(decoding: stdout, as: UTF8.self)
        XCTAssertEqual(text, "RAW; echo pwned a b|c \(injectionArgument)\n")

        // 命令替换绝未执行：标记文件不存在
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: markerPath),
            "若经 shell，$(touch …) 会被解释执行并创建标记文件"
        )

        // stderr 独立管道采集（echo 不写 stderr）
        XCTAssertEqual(stderrBuffer.totalReceivedByteCount, 0)

        // 进程已被收割：kill(pid, 0) == -1 且 errno == ESRCH
        let pid = try XCTUnwrap(launch.handle.processIdentifier)
        let alive = kill(pid, 0)
        let savedErrno = errno
        XCTAssertEqual(alive, -1)
        XCTAssertEqual(savedErrno, ESRCH)

        // 先显式清理临时存储并核销计数，再做泄漏断言
        storage.cleanup()
        try counter.assertNoLeaks()
    }

    // MARK: 握手成功与协商取较小额度

    func testHandshakeSuccessNegotiatesMinimumQuotas() async throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        let sessionID = try SessionID("session-hello-1")
        // 插件侧额度全部小于宿主提案：协商生效额度应逐字段取插件值
        let pluginLimits = try NegotiationLimits(
            maxFrameBytes: 1024,
            maxChunkBytes: 512,
            maxResourceReadsInFlight: 2,
            maxRequestsInFlight: 8
        )
        let log = EventLog()
        let fixture = try await makeReadySession(
            clock: clock, sessionID: sessionID, pluginLimits: pluginLimits,
            onHello: { params in
                log.record("pluginID=\(params.pluginID.rawValue)")
                log.record("sessionID=\(params.sessionID.rawValue)")
                log.record("required=\(params.requiredFeatures.joined(separator: ","))")
                log.record("hostMaxFrame=\(params.limits.maxFrameBytes)")
            }
        )

        // 插件侧实际收到的 plugin.initialize 参数核验（定向会话/必需特性/额度提案）
        let entries = log.snapshot()
        XCTAssertTrue(entries.contains("pluginID=com.example.proc-tools"), "\(entries)")
        XCTAssertTrue(entries.contains("sessionID=session-hello-1"), "\(entries)")
        XCTAssertTrue(entries.contains("required=typedCommands"), "\(entries)")
        XCTAssertTrue(
            entries.contains("hostMaxFrame=\(NegotiationLimits.defaults.maxFrameBytes)"),
            "\(entries)"
        )

        let outcomeSnapshot = await fixture.session.currentHandshakeOutcome()
        let outcome = try XCTUnwrap(outcomeSnapshot)
        XCTAssertEqual(outcome.pluginID.rawValue, "com.example.proc-tools")
        XCTAssertEqual(outcome.pluginVersion.description, "1.4.2")
        XCTAssertEqual(outcome.protocolVersion.major, 1)
        XCTAssertTrue(outcome.declaredFeatures.contains("typedCommands"))
        // 协商取较小额度：min(host, plugin) 全部取插件侧较小值
        XCTAssertEqual(outcome.negotiatedLimits.maxFrameBytes, 1024)
        XCTAssertEqual(outcome.negotiatedLimits.maxChunkBytes, 512)
        XCTAssertEqual(outcome.negotiatedLimits.maxResourceReadsInFlight, 2)
        XCTAssertEqual(outcome.negotiatedLimits.maxRequestsInFlight, 8)

        let diagnostics = await fixture.session.snapshotDiagnostics()
        XCTAssertEqual(diagnostics.state, .ready)
        XCTAssertEqual(diagnostics.sessionID, "session-hello-1")

        // 收尾：干净退出后终止（无需信号与时钟推进）
        fixture.handle.simulateExit(status: 0)
        let report = await fixture.session.terminate(gracePeriodMs: 1000)
        XCTAssertTrue(report.didExit)
        XCTAssertEqual(report.exitStatus, 0)
        XCTAssertTrue(report.signalsSent.isEmpty)
        let final = await fixture.session.snapshotDiagnostics()
        XCTAssertEqual(final.state, .terminated)
        await fixture.pluginChannel.close()
        await fixture.pair.local.close()
        try counter.assertNoLeaks()
    }

    // MARK: 三种握手拒绝（身份/协议/必需特性）

    func testHandshakeRejectsWrongPluginID() async throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        // 插件自报身份与期望/清单不符
        let hello = pluginHelloJSON(
            pluginID: "com.example.other-plugin",
            version: "1.0.0",
            protocolVersion: 1,
            features: ["typedCommands"],
            limits: .defaults
        )
        try await assertHandshakeRejected(
            clock: clock, counter: counter, hello: hello,
            expectedRejection: .rejected(.pluginIDMismatch(
                expected: "com.example.proc-tools", actual: "com.example.other-plugin"
            ))
        )
    }

    func testHandshakeRejectsIncompatibleProtocolVersion() async throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        // 插件选定协议版本 2，宿主仅支持 [1]
        let hello = pluginHelloJSON(
            pluginID: "com.example.proc-tools",
            version: "1.0.0",
            protocolVersion: 2,
            features: ["typedCommands"],
            limits: .defaults
        )
        try await assertHandshakeRejected(
            clock: clock, counter: counter, hello: hello,
            expectedRejection: .rejected(.protocolVersionIncompatible(
                hostVersions: [1], pluginVersion: 2
            ))
        )
    }

    func testHandshakeRejectsMissingRequiredFeature() async throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        // 插件声明缺少必需特性 typedCommands
        let hello = pluginHelloJSON(
            pluginID: "com.example.proc-tools",
            version: "1.0.0",
            protocolVersion: 1,
            features: ["streamAppend"],
            limits: .defaults
        )
        try await assertHandshakeRejected(
            clock: clock, counter: counter, hello: hello,
            expectedRejection: .rejected(.requiredFeatureMissing(
                feature: "typedCommands", declaredFeatures: ["streamAppend"]
            ))
        )
    }

    /// 拒绝路径公共断言：未进入业务态、通道已关闭、子进程被强杀回收。
    private func assertHandshakeRejected(
        clock: VirtualClock,
        counter: ResourceCounter,
        hello: JSONValue,
        expectedRejection: ExternalHandshakeFailure
    ) async throws {
        let pair = InMemoryRPCTransportPair()
        let handle = FakeProcessHandle(transportEndpoint: pair.local)
        let session = try makeInMemorySession(
            handle: handle,
            expectations: try makeExpectations(sessionID: try SessionID("session-reject-1")),
            clock: clock
        )
        let pluginChannel = BidirectionalRPCChannel(
            identifier: "plugin", transport: pair.remote,
            clock: VirtualClockAdapter(clock: clock)
        )
        await pluginChannel.setRequestHandler(HandshakeProtocol.handshakeMethod) { _ in hello }
        await pluginChannel.start()

        do {
            _ = try await session.start()
            XCTFail("握手应当被拒绝")
        } catch let failure as ExternalHandshakeFailure {
            XCTAssertEqual(failure, expectedRejection)
        }

        // 拒绝后未进入业务态（无准入快照、状态为 rejected）
        let rejectedOutcome = await session.currentHandshakeOutcome()
        XCTAssertNil(rejectedOutcome)
        let diagnostics = await session.snapshotDiagnostics()
        guard case .rejected = diagnostics.state else {
            XCTFail("状态应为 rejected，实际 \(diagnostics.state)")
            return
        }
        // 会话/通道已关闭（EOF 传播到插件侧端点）
        XCTAssertTrue(pair.remote.isTornDown, "拒绝后通道必须关闭")
        // 子进程被立即强杀回收
        XCTAssertTrue(handle.didExit, "拒绝后子进程必须被回收")
        XCTAssertTrue(handle.recordedSignals.contains(SIGKILL))

        // 终止收尾幂等
        let report = await session.terminate(gracePeriodMs: 1000)
        XCTAssertTrue(report.didExit)
        await pluginChannel.close()
        try counter.assertNoLeaks()
    }

    // MARK: 握手期限（注入虚拟时钟）

    func testHandshakeTimeoutKillsProcessAndClosesChannel() async throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        let pair = InMemoryRPCTransportPair()
        let handle = FakeProcessHandle(transportEndpoint: pair.local)
        let session = try makeInMemorySession(
            handle: handle,
            expectations: try makeExpectations(sessionID: try SessionID("session-timeout-1")),
            clock: clock
        )
        let barrier = TaskBarrier(name: "handshake-timeout")
        defer { barrier.releaseAll() }
        let pluginChannel = BidirectionalRPCChannel(
            identifier: "plugin", transport: pair.remote,
            clock: VirtualClockAdapter(clock: clock)
        )
        await pluginChannel.setRequestHandler(HandshakeProtocol.handshakeMethod) { _ in
            // 插件侧不回应：卡在屏障直到通道关闭被取消
            try await barrier.arriveAndWait(at: "blocked")
            return .object([:])
        }
        await pluginChannel.start()

        let startTask = spawn(counter, identifier: "start") { try await session.start() }
        // 等握手期限睡眠注册完成，再推进虚拟时钟触发期限
        await clock.waitForArmedSleepers(1)
        clock.advance(byMilliseconds: 5_000)

        do {
            _ = try await startTask.value
            XCTFail("握手应当超时")
        } catch let failure as ExternalHandshakeFailure {
            XCTAssertEqual(failure, .handshakeTimeout)
        }

        XCTAssertTrue(handle.didExit, "握手超时后子进程必须被回收")
        XCTAssertTrue(handle.recordedSignals.contains(SIGKILL))
        XCTAssertTrue(pair.remote.isTornDown, "超时后通道必须关闭")
        let diagnostics = await session.snapshotDiagnostics()
        guard case .rejected = diagnostics.state else {
            XCTFail("状态应为 rejected，实际 \(diagnostics.state)")
            return
        }
        XCTAssertEqual(diagnostics.handshakeFailureDescription, ExternalHandshakeFailure.handshakeTimeout.description)

        await pluginChannel.close()
        try counter.assertNoLeaks()
    }

    // MARK: 健康检查

    func testHealthProbeAnswersPongAfterHandshake() async throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        let pluginLimits = try NegotiationLimits(
            maxFrameBytes: 1024,
            maxChunkBytes: 512,
            maxResourceReadsInFlight: 2,
            maxRequestsInFlight: 8
        )
        let fixture = try await makeReadySession(
            clock: clock, sessionID: try SessionID("session-health-ok-1"),
            pluginLimits: pluginLimits
        )

        let outcome = await fixture.session.healthProbe(timeoutMilliseconds: 2_000)
        XCTAssertTrue(outcome.isHealthy, "health.ping 应获得 pong：\(outcome)")
        XCTAssertNotNil(outcome.pongRoundTripMilliseconds)

        let diagnostics = await fixture.session.snapshotDiagnostics()
        XCTAssertEqual(diagnostics.healthProbeCount, 1)
        XCTAssertNil(diagnostics.lastHealthFailure)

        fixture.handle.simulateExit(status: 0)
        _ = await fixture.session.terminate(gracePeriodMs: 1000)
        await fixture.pluginChannel.close()
        try counter.assertNoLeaks()
    }

    func testHealthProbeDeadlineExceededOnVirtualClock() async throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        let pair = InMemoryRPCTransportPair()
        // 对端不挂任何插件通道：health.ping 永远无人应答
        let handle = FakeProcessHandle(transportEndpoint: pair.local)
        let session = try makeInMemorySession(
            handle: handle,
            expectations: try makeExpectations(sessionID: try SessionID("session-health-1")),
            clock: clock
        )
        try await session.launchWithoutHandshake()

        let probeTask = spawn(counter, identifier: "probe") {
            await session.healthProbe(timeoutMilliseconds: 2_000)
        }
        // 等期限睡眠注册完成，再推进虚拟时钟触发期限
        await clock.waitForArmedSleepers(1)
        clock.advance(byMilliseconds: 2_000)
        let outcome = try await probeTask.value
        XCTAssertFalse(outcome.isHealthy)
        XCTAssertTrue(
            outcome.failureDescription?.contains("期限已到") == true
                || outcome.failureDescription?.contains("deadlineExceeded") == true,
            "失败应指明期限到期，实际：\(outcome.failureDescription ?? "nil")"
        )

        // 终止回收：EOF → 宽限期限（虚拟时钟推进）→ SIGTERM（假进程收到即退出）
        let terminateTask = spawn(counter, identifier: "terminate") {
            await session.terminate(gracePeriodMs: 500)
        }
        await clock.waitForArmedSleepers(1)
        clock.advance(byMilliseconds: 500)
        let report = try await terminateTask.value
        XCTAssertTrue(report.didExit)
        XCTAssertTrue(report.signalsSent.contains(SIGTERM))
        XCTAssertFalse(report.phases.contains("sigkill"))

        try counter.assertNoLeaks()
    }

    // MARK: 真实子进程超时强杀无残留

    /// 真实 /bin/sleep：优雅 EOF 关闭 → 注入时钟期限 → SIGTERM → 收割。
    func testRealSleepChildGracefulTerminateLeavesNoResidue() async throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        let session = try ExternalProcessSession(
            spec: try ExternalProcessSpec(executablePath: "/bin/sleep", arguments: ["60"]),
            expectations: try makeExpectations(sessionID: try SessionID("session-real-sleep-1")),
            launcher: FoundationProcessLauncher(),
            clock: VirtualClockAdapter(clock: clock)
        )
        try await session.launchWithoutHandshake()
        let diagnostics = await session.snapshotDiagnostics()
        XCTAssertEqual(diagnostics.state, .launchedUnverified)
        let pid = try XCTUnwrap(diagnostics.processIdentifier)

        let terminateTask = spawn(counter, identifier: "terminate") {
            await session.terminate(gracePeriodMs: 500)
        }
        // 等宽限期限睡眠注册完成，再推进虚拟时钟触发 SIGTERM
        await clock.waitForArmedSleepers(1)
        clock.advance(byMilliseconds: 500)

        let report = try await terminateTask.value
        XCTAssertTrue(report.didExit, "sleep 子进程应在 SIGTERM 后退出")
        XCTAssertEqual(report.signalsSent, [SIGTERM])
        XCTAssertFalse(report.phases.contains("sigkill"))

        // 进程彻底消亡：kill(pid, 0) == -1 且 errno == ESRCH
        let alive = kill(pid, 0)
        let savedErrno = errno
        XCTAssertEqual(alive, -1)
        XCTAssertEqual(savedErrno, ESRCH)

        try counter.assertNoLeaks()
    }

    /// 忽略 SIGTERM 的真实 perl 子进程：SIGTERM →（虚拟时钟到期）→
    /// SIGKILL 升级收割，kill(pid, 0) == -1 (ESRCH) 确认无残留。
    func testRealChildEscalatesSigtermToSigkillAndReaps() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/perl") else {
            throw XCTSkip("本机缺少 /usr/bin/perl，跳过 SIGTERM→SIGKILL 升级测试")
        }
        let clock = VirtualClock()
        let counter = ResourceCounter()
        let session = try ExternalProcessSession(
            spec: try ExternalProcessSpec(
                executablePath: "/usr/bin/perl",
                arguments: ["-e", "$SIG{TERM} = 'IGNORE'; sleep 60"]
            ),
            expectations: try makeExpectations(sessionID: try SessionID("session-real-perl-1")),
            launcher: FoundationProcessLauncher(),
            clock: VirtualClockAdapter(clock: clock)
        )
        try await session.launchWithoutHandshake()
        let diagnostics = await session.snapshotDiagnostics()
        let pid = try XCTUnwrap(diagnostics.processIdentifier)

        let terminateTask = spawn(counter, identifier: "terminate") {
            await session.terminate(gracePeriodMs: 500)
        }
        // 第 1 个宽限期限：SIGTERM（被 perl 忽略）
        await clock.waitForArmedSleepers(1)
        clock.advance(byMilliseconds: 500)
        // 第 2 个宽限期限：SIGKILL 升级
        await clock.waitForArmedSleepers(1)
        clock.advance(byMilliseconds: 500)

        let report = try await terminateTask.value
        XCTAssertEqual(report.signalsSent, [SIGTERM, SIGKILL])
        XCTAssertTrue(report.phases.contains("sigterm"))
        XCTAssertTrue(report.phases.contains("sigkill"))
        XCTAssertTrue(report.didExit)

        // 进程彻底消亡：kill(pid, 0) == -1 且 errno == ESRCH
        let alive = kill(pid, 0)
        let savedErrno = errno
        XCTAssertEqual(alive, -1)
        XCTAssertEqual(savedErrno, ESRCH)

        try counter.assertNoLeaks()
    }
}
