//
// ExternalProcessSession.swift
// MacTool 插件平台 · ExtensionTransport 模块 · Process
//
// 外部进程会话：启动 → plugin.initialize（host.hello→plugin.hello 语义）握手 → 健康探测 → 终止回收
// （docs/plugin-sdk-protocol.md 第 6、7、12、13 节，T18）：
// - 每次启动分配唯一定向 SessionID；启动后经 T17 BidirectionalRPCChannel
//   发送 plugin.initialize（含主机额度与要求）并校验 plugin.hello；
// - 准入拒绝：身份/版本/协议/必需特性不符时绝不进入就绪/业务状态，
//   以结构化错误拒绝并立即关闭通道、强杀回收子进程；
// - 协商生效额度一律取 min(host, plugin)（HandshakeValidator 固化）；
// - healthProbe() 经通道 health.ping（传输内置控制方法，仅验证消息循环
//   与状态，不发起业务）探测存活并记录诊断；
// - terminate(gracePeriodMs:)：先 EOF 优雅关闭（plugin.deactivate 由内核
//   执行器在调用本方法前发出），在注入时钟期限到达仍未退出时升级
//   SIGTERM，再到期仍不退出则 SIGKILL 并 waitUntilExit 收割——
//   绝无孤儿或僵尸子进程残留；
// - 全部等待与超时判定由注入的 RPCClock（虚拟/单调时钟）驱动，
//   本模块自身绝不使用 Task.sleep 或忙等待轮询。
//

import Darwin
import Foundation
import PluginSDK

// MARK: - 会话状态

/// 会话状态（对齐第 7 节连接状态机握手前段；激活段由内核执行器管理）。
public enum ExternalProcessSessionState: Equatable, Sendable, CustomStringConvertible {
    /// 已构造，尚未启动。
    case initialized
    /// 正在启动/握手中。
    case handshaking
    /// 握手通过，就绪（可进入业务）。
    case ready
    /// 启动但未握手（诊断/测试入口 launchWithoutHandshake）。
    case launchedUnverified
    /// 握手拒绝（携带结构化原因描述），绝不进入业务。
    case rejected(String)
    /// 已终止回收。
    case terminated

    public var description: String {
        switch self {
        case .initialized: return "initialized"
        case .handshaking: return "handshaking"
        case .ready: return "ready"
        case .launchedUnverified: return "launchedUnverified"
        case .rejected(let reason): return "rejected(\(reason))"
        case .terminated: return "terminated"
        }
    }
}

/// 握手/启动失败（结构化）。
public enum ExternalHandshakeFailure: Error, Equatable, Sendable, CustomStringConvertible {
    /// start() 已被调用过（不可重复握手）。
    case alreadyStarted
    /// 会话已终止。
    case sessionTerminated
    /// 握手期限到期（注入时钟判定）。
    case handshakeTimeout
    /// 握手期间通道断开（携带结构化断线原因描述）。
    case channelClosed(String)
    /// plugin.hello 形态/字段非法。
    case malformedHello(String)
    /// 准入拒绝（身份/版本/协议/必需特性不符）。
    case rejected(HandshakeRejection)

    public var description: String {
        switch self {
        case .alreadyStarted: return "会话已启动，不可重复握手"
        case .sessionTerminated: return "会话已终止"
        case .handshakeTimeout: return "握手期限已到（plugin.initialize 未在期限前获得 plugin.hello）"
        case .channelClosed(let reason): return "握手期间通道断开：\(reason)"
        case .malformedHello(let detail): return "plugin.hello 非法：\(detail)"
        case .rejected(let rejection): return "握手准入拒绝：\(rejection)"
        }
    }
}

/// 健康探测结果。
public struct HealthProbeOutcome: Equatable, Sendable, CustomStringConvertible {
    /// 是否健康（health.ping 在期限前获得应答）。
    public let isHealthy: Bool
    /// 往返毫秒数（健康时有值）。
    public let pongRoundTripMilliseconds: Int64?
    /// 失败原因（健康时为 nil）。
    public let failureDescription: String?

    public static func unhealthy(_ failure: String) -> HealthProbeOutcome {
        HealthProbeOutcome(
            isHealthy: false, pongRoundTripMilliseconds: nil, failureDescription: failure
        )
    }

    public var description: String {
        isHealthy ? "healthy(\(pongRoundTripMilliseconds ?? -1)ms)" : "unhealthy(\(failureDescription ?? ""))"
    }
}

/// 终止回收报告。
public struct ExternalTerminationReport: Equatable, Sendable {
    /// 是否观察到进程退出。
    public let didExit: Bool
    /// 终止状态（未观察到退出为 nil）。
    public let exitStatus: Int32?
    /// 依序发送过的信号（SIGTERM=15 / SIGKILL=9）。
    public let signalsSent: [Int32]
    /// 终止阶段序列（诊断）。
    public let phases: [String]
}

/// 会话诊断快照。
public struct ExternalProcessDiagnostics: Equatable, Sendable, CustomStringConvertible {
    /// 唯一定向 SessionID。
    public var sessionID: String
    /// 子进程 PID（测试假进程为 nil）。
    public var processIdentifier: Int32?
    /// 会话状态。
    public var state: ExternalProcessSessionState
    /// 握手失败描述（无失败为 nil）。
    public var handshakeFailureDescription: String?
    /// stderr 累计接收字节数。
    public var stderrReceivedByteCount: Int
    /// stderr 截断丢弃字节数。
    public var stderrDroppedByteCount: Int
    /// stderr 是否截断。
    public var stderrTruncated: Bool
    /// 依序发送过的信号。
    public var signalsSent: [Int32]
    /// 终止阶段序列。
    public var terminationPhases: [String]
    /// 终止状态。
    public var exitStatus: Int32?
    /// 健康探测次数。
    public var healthProbeCount: Int
    /// 最近一次健康探测失败描述。
    public var lastHealthFailure: String?

    public var description: String {
        "ExternalProcessDiagnostics(session: \(sessionID), state: \(state), "
            + "pid: \(processIdentifier.map(String.init) ?? "nil"), "
            + "signals: \(signalsSent), exit: \(exitStatus.map(String.init) ?? "pending"))"
    }
}

// MARK: - 会话

/// 外部进程会话（actor）：进程启动、握手核验、健康探测与终止回收。
public actor ExternalProcessSession {
    /// 启动规格（直接启动，不经 shell）。
    public let spec: ExternalProcessSpec
    /// 握手期望（固化身份/版本/特性/额度）。
    public let expectations: HandshakeExpectations
    /// 唯一定向 SessionID。
    public let sessionID: SessionID
    /// 握手期限毫秒数（默认第 13 节 initialize 5 秒）。
    public let handshakeTimeoutMilliseconds: Int64

    private let launcher: any ExternalProcessLauncher
    private let clock: any RPCClock
    private let rpcLimits: RPCLimits
    private let stderrBuffer: BoundedStderrBuffer
    private let stderrSink: @Sendable (Data) -> Void

    // 运行状态
    private var state: ExternalProcessSessionState = .initialized
    private var channel: BidirectionalRPCChannel?
    private var transport: (any RPCFrameTransport)?
    private var handle: (any ExternalProcessHandle)?
    private var handshakeOutcome: HandshakeOutcome?
    private var handshakeFailureDescription: String?
    private var connectionClosed = false

    // 退出收割
    private var exitMonitorTask: Task<Void, Never>?
    private var pendingExitGate: ExitRaceGate?
    private var exitStatus: Int32?
    private var signalsSent: [Int32] = []
    private var phases: [String] = []

    // 健康与终止
    private var healthProbeCount = 0
    private var lastHealthFailure: String?
    private var terminationReport: ExternalTerminationReport?
    private var terminationInFlightTask: Task<ExternalTerminationReport, Never>?

    /// 公开构造（stderr 上限默认受 ProtocolQuotas 约束）。
    public init(
        spec: ExternalProcessSpec,
        expectations: HandshakeExpectations,
        launcher: any ExternalProcessLauncher = FoundationProcessLauncher(),
        clock: (any RPCClock)? = nil,
        rpcLimits: RPCLimits = .standard,
        handshakeTimeoutMilliseconds: Int64 = ProtocolDeadlines.initializeMs,
        stderrByteLimit: Int = ExternalProcessSpec.defaultStderrLimitBytes
    ) throws {
        self.spec = spec
        self.expectations = expectations
        self.launcher = launcher
        self.clock = clock ?? SystemRPCClock()
        self.rpcLimits = rpcLimits
        self.handshakeTimeoutMilliseconds = handshakeTimeoutMilliseconds
        self.stderrBuffer = try BoundedStderrBuffer(byteLimit: stderrByteLimit)
        let buffer = self.stderrBuffer
        self.stderrSink = { data in buffer.append(data) }
        self.sessionID = expectations.params.sessionID
    }

    // MARK: 启动与握手

    /// 启动进程并发起 plugin.initialize（host.hello→plugin.hello 语义）握手。
    /// 准入拒绝/期限/断线时：绝不进入就绪状态，立即结构化拒绝、
    /// 关闭通道并强杀回收子进程，随后抛出结构化失败。
    @discardableResult
    public func start() async throws -> HandshakeOutcome {
        guard state == .initialized else {
            throw state == .terminated
                ? ExternalHandshakeFailure.sessionTerminated
                : ExternalHandshakeFailure.alreadyStarted
        }
        state = .handshaking
        do {
            let launch = try await launcher.launch(spec, stderrSink: stderrSink)
            self.handle = launch.handle
            self.transport = launch.transport
            ensureExitMonitor()
            let channel = BidirectionalRPCChannel(
                identifier: "host-process-\(sessionID.rawValue)",
                transport: launch.transport,
                limits: rpcLimits,
                controlPolicy: .standard,
                clock: clock
            )
            self.channel = channel
            await channel.start()
            let result = try await channel.call(
                method: HandshakeProtocol.handshakeMethod,
                params: expectations.params.jsonRepresentation,
                lane: .control,
                timeoutMilliseconds: handshakeTimeoutMilliseconds
            )
            let hello: InitializeResult
            do {
                hello = try InitializeResult(json: result, path: .root)
            } catch {
                throw ExternalHandshakeFailure.malformedHello("\(error)")
            }
            let outcome = try HandshakeValidator(expectations: expectations).validate(hello)
            state = .ready
            handshakeOutcome = outcome
            return outcome
        } catch {
            let failure = Self.handshakeFailure(from: error)
            handshakeFailureDescription = failure.description
            await rejectAndReclaim(failure)
            throw failure
        }
    }

    /// 诊断/测试入口：只启动进程并开启 RPC 通道（不发送握手（plugin.initialize）、
    /// 不握手；真实子进程终止回收测试与内核诊断使用）。未握手绝不
    /// 进入业务就绪态。
    public func launchWithoutHandshake() async throws {
        guard state == .initialized else {
            throw state == .terminated
                ? ExternalHandshakeFailure.sessionTerminated
                : ExternalHandshakeFailure.alreadyStarted
        }
        state = .handshaking
        let launch = try await launcher.launch(spec, stderrSink: stderrSink)
        self.handle = launch.handle
        self.transport = launch.transport
        ensureExitMonitor()
        let channel = BidirectionalRPCChannel(
            identifier: "host-process-\(sessionID.rawValue)",
            transport: launch.transport,
            limits: rpcLimits,
            controlPolicy: .standard,
            clock: clock
        )
        self.channel = channel
        await channel.start()
        state = .launchedUnverified
    }

    /// 握手结果快照（未通过/未完成为 nil）。
    public func currentHandshakeOutcome() -> HandshakeOutcome? {
        handshakeOutcome
    }

    /// 诊断快照。
    public func snapshotDiagnostics() -> ExternalProcessDiagnostics {
        ExternalProcessDiagnostics(
            sessionID: sessionID.rawValue,
            processIdentifier: handle?.processIdentifier,
            state: state,
            handshakeFailureDescription: handshakeFailureDescription,
            stderrReceivedByteCount: stderrBuffer.totalReceivedByteCount,
            stderrDroppedByteCount: stderrBuffer.droppedByteCount,
            stderrTruncated: stderrBuffer.isTruncated,
            signalsSent: signalsSent,
            terminationPhases: phases,
            exitStatus: exitStatus,
            healthProbeCount: healthProbeCount,
            lastHealthFailure: lastHealthFailure
        )
    }

    /// 握手已定态（就绪/拒绝/终止）后不再重复收尾。
    private static func hasResolvedHandshakeState(_ state: ExternalProcessSessionState) -> Bool {
        switch state {
        case .ready, .rejected, .terminated: return true
        case .initialized, .handshaking, .launchedUnverified: return false
        }
    }

    /// 把底层错误归类为结构化握手失败。
    private static func handshakeFailure(from error: Error) -> ExternalHandshakeFailure {
        switch error {
        case let failure as ExternalHandshakeFailure:
            return failure
        case let channelError as RPCChannelError:
            switch channelError {
            case .deadlineExceeded:
                return .handshakeTimeout
            case .closed(let reason):
                return .channelClosed(String(describing: reason))
            default:
                return .malformedHello(String(describing: channelError))
            }
        case let rejection as HandshakeRejection:
            return .rejected(rejection)
        default:
            return .malformedHello(String(describing: error))
        }
    }

    /// 准入拒绝收尾：结构化拒绝 → 关闭通道 → 立即强杀回收子进程
    /// （从未进入业务的进程无宽限义务，直接 SIGKILL 绝无残留）。
    private func rejectAndReclaim(_ failure: ExternalHandshakeFailure) async {
        if Self.hasResolvedHandshakeState(state) { return }
        state = .rejected(failure.description)
        await closeConnection()
        guard let handle else { return }
        phases.append("handshakeRejectionKill")
        if handle.sendSignal(SIGKILL) {
            signalsSent.append(SIGKILL)
        }
        let status = await handle.waitUntilExit()
        recordExit(status)
    }

    // MARK: 健康探测

    /// 健康探测：经通道发送 health.ping（传输内置控制方法，仅验证消息
    /// 循环与状态，不发起任何网络业务）；期限由注入时钟驱动。
    /// 握手就绪（ready）与启动未握手（launchedUnverified，诊断场景）
    /// 均可探测；拒绝/终止态一律不健康。
    public func healthProbe(
        timeoutMilliseconds: Int64 = ProtocolDeadlines.healthMs
    ) async -> HealthProbeOutcome {
        healthProbeCount += 1
        let probeAllowed =
            state == .ready || state == .launchedUnverified
        guard probeAllowed, let channel else {
            let failure = "会话未就绪或通道已关闭（state: \(state)）"
            lastHealthFailure = failure
            return .unhealthy(failure)
        }
        let startedAt = clock.nowMilliseconds()
        do {
            _ = try await channel.call(
                method: HandshakeProtocol.healthPingMethod,
                params: .object([:]),
                lane: .control,
                timeoutMilliseconds: timeoutMilliseconds
            )
            lastHealthFailure = nil
            return HealthProbeOutcome(
                isHealthy: true,
                pongRoundTripMilliseconds: clock.nowMilliseconds() - startedAt,
                failureDescription: nil
            )
        } catch {
            let failure = String(describing: error)
            lastHealthFailure = failure
            return .unhealthy(failure)
        }
    }

    // MARK: 终止与回收

    /// 终止并回收子进程（幂等；首次调用的期限参数生效）：
    /// 1. EOF 优雅关闭（关闭 RPC 通道/stdin 写端；plugin.deactivate 由
    ///    内核执行器在调用本方法前发出）；
    /// 2. 注入时钟期限到达仍未退出 → SIGTERM；
    /// 3. 再过一个宽限期仍不退出 → SIGKILL，并 waitUntilExit 收割。
    /// 绝无孤儿或僵尸子进程残留。
    @discardableResult
    public func terminate(gracePeriodMs: Int64) async -> ExternalTerminationReport {
        if let report = terminationReport { return report }
        if let inFlight = terminationInFlightTask { return await inFlight.value }
        let task = Task { await self.performTermination(gracePeriodMs: gracePeriodMs) }
        terminationInFlightTask = task
        return await task.value
    }

    private func performTermination(gracePeriodMs: Int64) async -> ExternalTerminationReport {
        let grace = max(1, gracePeriodMs)
        if !connectionClosed {
            await closeConnection()
        }
        guard let handle else {
            // 从未启动（构造后直接终止）：无需回收。
            phases.append("terminatedWithoutLaunch")
            state = .terminated
            let report = ExternalTerminationReport(
                didExit: false, exitStatus: nil, signalsSent: signalsSent, phases: phases
            )
            terminationReport = report
            terminationInFlightTask = nil
            return report
        }
        ensureExitMonitor()
        // 1. 宽限等待（EOF 优雅关闭已发出）
        var deadline = clock.nowMilliseconds() + grace
        var exited = await awaitExitUntil(deadline)
        // 2. 期限到达仍未退出：升级 SIGTERM
        if !exited {
            phases.append("sigterm")
            if handle.sendSignal(SIGTERM) {
                signalsSent.append(SIGTERM)
            }
            deadline = clock.nowMilliseconds() + grace
            exited = await awaitExitUntil(deadline)
        }
        // 3. 仍不退出：升级 SIGKILL 并收割（绝无僵尸残留）
        if !exited {
            phases.append("sigkill")
            if handle.sendSignal(SIGKILL) {
                signalsSent.append(SIGKILL)
            }
            let status = await handle.waitUntilExit()
            recordExit(status)
        }
        finalizeStderrCapture()
        state = .terminated
        phases.append("terminated")
        let report = ExternalTerminationReport(
            didExit: exitStatus != nil,
            exitStatus: exitStatus,
            signalsSent: signalsSent,
            phases: phases
        )
        terminationReport = report
        terminationInFlightTask = nil
        return report
    }

    // MARK: 内部：通道与进程收尾

    private func closeConnection() async {
        guard !connectionClosed else { return }
        connectionClosed = true
        if let channel {
            await channel.close()
        } else if let transport {
            await transport.close()
        }
    }

    private func ensureExitMonitor() {
        guard exitMonitorTask == nil, let handle else { return }
        let capturedHandle = handle
        exitMonitorTask = Task { [weak self] in
            let status = await capturedHandle.waitUntilExit()
            await self?.processDidExit(status: status)
        }
    }

    private func processDidExit(status: Int32) {
        recordExit(status)
        pendingExitGate?.completeExit()
    }

    private func recordExit(_ status: Int32) {
        guard exitStatus == nil else { return }
        exitStatus = status
        phases.append("exit(\(status))")
    }

    private func finalizeStderrCapture() {
        guard let stderrHandle = handle?.stderrReadHandle else { return }
        stderrHandle.readabilityHandler = nil
        try? stderrHandle.close()
    }

    /// 退出/期限竞速：任一先到即返回；退出方完全事件驱动，
    /// 期限方由注入时钟驱动（虚拟时钟测试可确定性推进）。
    private func awaitExitUntil(_ deadlineMilliseconds: Int64) async -> Bool {
        if exitStatus != nil { return true }
        let gate = ExitRaceGate()
        pendingExitGate = gate
        let clock = self.clock
        let deadlineTask = Task {
            await clock.sleepUntil(deadlineMilliseconds: deadlineMilliseconds)
            gate.completeDeadline()
        }
        let exited = await gate.wait()
        pendingExitGate = nil
        deadlineTask.cancel()
        return exited
    }
}

// MARK: - 退出/期限竞速门（单次完成，先到者胜出）

/// 单次完成门：退出事件与注入时钟期限竞速，先完成者胜出；
/// 并发完成安全（首 claim 生效），等待者恰好被唤醒一次。
private final class ExitRaceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var result = false
    private var continuation: CheckedContinuation<Bool, Never>?

    /// 进程已退出（胜出值为 true）。
    func completeExit() {
        finish(true)
    }

    /// 期限已到（胜出值为 false）。
    func completeDeadline() {
        finish(false)
    }

    private func finish(_ value: Bool) {
        let resumed: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard !completed else { return nil }
            completed = true
            result = value
            return continuation
        }
        resumed?.resume(returning: value)
    }

    /// 挂起等待任一方完成；已完成时立即返回。
    func wait() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var immediate: Bool?
            lock.lock()
            if completed {
                immediate = result
            } else {
                self.continuation = continuation
            }
            lock.unlock()
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }
}
