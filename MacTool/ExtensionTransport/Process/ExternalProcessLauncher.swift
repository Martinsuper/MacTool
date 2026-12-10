//
// ExternalProcessLauncher.swift
// MacTool 插件平台 · ExtensionTransport 模块 · Process
//
// 外部进程启动抽象与 Foundation 直接启动实现（T18；
// docs/plugin-sdk-protocol.md 第 6、7、13 节）：
// - 直接启动，不经 shell：FoundationProcessLauncher 以 Foundation.Process
//   直接设置 executableURL 与 arguments，stdin/stdout/stderr 各绑定独立
//   Pipe；严禁任何 shell 命令拼接（不存在 /bin/sh -c 路径）；
// - 可替换抽象：ExternalProcessLauncher 协议让测试注入假进程（与
//   InMemoryRPCTransportPair 组合做确定性握手测试），真实进程共用同一
//   ExternalProcessSession 生命周期逻辑；
// - stdout 通道经 PipeFrameTransport 承载 Content-Length RPC 帧；
//   stderr 经独立 Pipe 泵给调用方提供的有界 sink（BoundedStderrBuffer），
//   绝不混入 stdout RPC 帧流；
// - 收割契约：waitUntilExit 支持多个并发等待者；进程退出由
//   terminationHandler 事件驱动（无忙等待轮询）。
//

import Darwin
import Foundation
import PluginSDK

/// 启动失败错误。
public enum ExternalProcessLaunchError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Foundation.Process.run() 抛错。
    case launchFailed(description: String)

    public var description: String {
        switch self {
        case .launchFailed(let description): return "进程启动失败：\(description)"
        }
    }
}

/// 已启动外部进程的句柄抽象：真实进程与测试假进程共用。
/// 信号发送、退出收割均以事件驱动，绝不忙等待轮询。
public protocol ExternalProcessHandle: AnyObject, Sendable {
    /// 进程 PID（测试假进程可为 nil）。
    var processIdentifier: Int32? { get }
    /// 是否仍在运行。
    var isRunning: Bool { get }
    /// 发送信号（SIGTERM / SIGKILL）；返回是否送达（进程已退出返回 false）。
    @discardableResult
    func sendSignal(_ signalNumber: Int32) -> Bool
    /// 等待进程退出并返回终止状态；支持多个并发等待者；
    /// 已退出时立即返回（ Foundation 侧经 terminationHandler 事件唤醒）。
    func waitUntilExit() async -> Int32
    /// 宿主写入侧 stdin 句柄（EOF 优雅关闭用；可为 nil）。
    var stdinWriteHandle: FileHandle? { get }
    /// 宿主读取侧 stderr 句柄（诊断采集收尾用；可为 nil）。
    var stderrReadHandle: FileHandle? { get }
}

/// 启动结果：进程句柄 + 承载 RPC 帧流的全双工传输端点。
/// transport 的读侧是子进程 stdout、写侧是子进程 stdin（帧传输）。
public struct ExternalProcessLaunch: Sendable {
    /// 进程句柄。
    public let handle: any ExternalProcessHandle
    /// RPC 帧流传输（stdout/stdin 管道或测试注入端点）。
    public let transport: any RPCFrameTransport

    public init(handle: any ExternalProcessHandle, transport: any RPCFrameTransport) {
        self.handle = handle
        self.transport = transport
    }
}

/// 进程启动器抽象：生产用 FoundationProcessLauncher，测试注入假实现。
public protocol ExternalProcessLauncher: Sendable {
    /// 启动进程；stderrSink 接收子进程 stderr 字节（由调用方保证有界，
    /// 见 BoundedStderrBuffer）。launcher 必须在返回前完成 stderr 泵挂载，
    /// 避免竞态丢失早期输出。
    func launch(
        _ spec: ExternalProcessSpec,
        stderrSink: @escaping @Sendable (Data) -> Void
    ) async throws -> ExternalProcessLaunch
}

// MARK: - Foundation 直接启动实现

/// Foundation.Process 直接启动器：executableURL + arguments 直传，
/// stdin/stdout/stderr 各绑定独立 Pipe；绝不调用 /bin/sh -c。
public struct FoundationProcessLauncher: ExternalProcessLauncher {
    public init() {}

    public func launch(
        _ spec: ExternalProcessSpec,
        stderrSink: @escaping @Sendable (Data) -> Void
    ) async throws -> ExternalProcessLaunch {
        try spec.validate()
        let process = Foundation.Process()
        process.executableURL = spec.executableURL
        process.arguments = spec.arguments
        process.environment = spec.resolvedEnvironment
        if let workingDirectoryURL = spec.workingDirectoryURL {
            process.currentDirectoryURL = workingDirectoryURL
        }
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // 退出收割状态：handler 在 run() 之前挂载（无竞态窗口）；
        // 闭包只捕获状态对象，不捕获 process 本身（避免保留环）。
        let terminationState = ProcessTerminationState()
        process.terminationHandler = { [terminationState] terminatedProcess in
            terminationState.record(terminatedProcess.terminationStatus)
        }

        // stderr 泵：EOF（availableData 为空）自动摘除，输出交给有界 sink。
        let stderrReadHandle = stderrPipe.fileHandleForReading
        stderrReadHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            stderrSink(data)
        }

        do {
            try process.run()
        } catch {
            stderrReadHandle.readabilityHandler = nil
            throw ExternalProcessLaunchError.launchFailed(
                description: "executable=\(spec.executableURL.path)：\(error)"
            )
        }

        // RPC 帧流传输：读侧 = 子进程 stdout，写侧 = 子进程 stdin。
        let transport = PipeFrameTransport(
            readHandle: stdoutPipe.fileHandleForReading,
            writeHandle: stdinPipe.fileHandleForWriting
        )
        let handle = FoundationProcessHandle(
            process: process,
            terminationState: terminationState,
            stdinPipe: stdinPipe,
            stdoutPipe: stdoutPipe,
            stderrPipe: stderrPipe
        )
        return ExternalProcessLaunch(handle: handle, transport: transport)
    }
}

/// 退出状态记录（terminationHandler 与 waitUntilExit 的共享状态）。
final class ProcessTerminationState: @unchecked Sendable {
    private let lock = NSLock()
    private var exited = false
    private var status: Int32 = 0
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    /// terminationHandler 调用：记录状态并唤醒全部等待者（幂等）。
    func record(_ terminationStatus: Int32) {
        let woken: [CheckedContinuation<Int32, Never>] = lock.withLock {
            guard !exited else { return [] }
            exited = true
            status = terminationStatus
            let drained = waiters
            waiters.removeAll()
            return drained
        }
        for waiter in woken { waiter.resume(returning: terminationStatus) }
    }

    /// 注册等待者；已退出时返回状态（非 nil）。
    func addWaiter(_ continuation: CheckedContinuation<Int32, Never>) -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        if exited { return status }
        waiters.append(continuation)
        return nil
    }
}

/// Foundation.Process 句柄实现。
public final class FoundationProcessHandle: ExternalProcessHandle, @unchecked Sendable {
    private let process: Foundation.Process
    private let terminationState: ProcessTerminationState
    // Pipe 实例必须保持存活到子进程退出，避免管道早闭导致假 EOF。
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe

    fileprivate init(
        process: Foundation.Process,
        terminationState: ProcessTerminationState,
        stdinPipe: Pipe,
        stdoutPipe: Pipe,
        stderrPipe: Pipe
    ) {
        self.process = process
        self.terminationState = terminationState
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
    }

    public var processIdentifier: Int32? {
        let pid = process.processIdentifier
        return pid > 0 ? pid : nil
    }

    public var isRunning: Bool {
        process.isRunning
    }

    public func sendSignal(_ signalNumber: Int32) -> Bool {
        guard let pid = processIdentifier, process.isRunning else { return false }
        return kill(pid, signalNumber) == 0
    }

    public func waitUntilExit() async -> Int32 {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
            if let immediate = terminationState.addWaiter(continuation) {
                continuation.resume(returning: immediate)
            }
        }
    }

    public var stdinWriteHandle: FileHandle? {
        stdinPipe.fileHandleForWriting
    }

    public var stderrReadHandle: FileHandle? {
        stderrPipe.fileHandleForReading
    }
}
