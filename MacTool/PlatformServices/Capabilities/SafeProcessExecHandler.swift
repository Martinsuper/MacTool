//
// SafeProcessExecHandler.swift
// MacTool 插件平台 · PlatformServices 模块 · Capabilities
//
// process.exec 标准能力后端（design 第 4 节）：
// - Foundation.Process 直启（executableURL + arguments），严禁 shell
//   拼接：不存在 /bin/sh -c 路径，args/stdin 均按原样透传；
// - 白名单硬校验：executable 必须命中 allowedExecutablesProvider(
//   callerPluginID) 注入集合（宿主装配侧由插件清单中 process.exec
//   能力的 destinations 构建，见 allowedExecutables(from:)）；
//   匹配口径与清单约定一致——绝对路径精确匹配，或清单声明基名时按
//   基名匹配；未命中一律 permissionDenied 且绝不启动进程；
// - timeoutMs 到期 SIGKILL 强杀并以 timedOut=true 返回已有截断输出；
//   协作取消（Swift 任务取消或 context.isCancellationRequested）SIGKILL
//   终止并抛 cancelled；stdout/stderr 各自有界截断（不因超限阻塞子进程）；
// - 输出仅 { exitCode, stdout, stderr, timedOut }（design 第 4 节契约）。
//

import Foundation
import PluginSDK

/// process.exec 后端：白名单受控的本地可执行程序直启。
public final class SafeProcessExecHandler: PlatformCapabilityHandling, @unchecked Sendable {
    /// 允许的执行文件提供者：按调用方插件返回白名单（含基名或绝对路径）。
    public typealias AllowedExecutablesProvider = @Sendable (PluginID) -> Set<String>

    /// 每路输出（stdout/stderr）默认保留字节上限。
    public static let defaultMaximumOutputBytesPerStream = 64 * 1024
    /// 缺省超时（毫秒）。
    public static let defaultTimeoutMilliseconds: Int64 = 10_000
    /// 超时上限（毫秒）：超过上限的申请按上限执行，不以拒绝代替夹取。
    public static let maximumTimeoutMilliseconds: Int64 = 60_000

    private let allowedExecutablesProvider: AllowedExecutablesProvider
    private let maximumOutputBytesPerStream: Int
    private let defaultTimeoutMilliseconds: Int64
    private let maximumTimeoutMilliseconds: Int64

    /// 公开构造：注入白名单提供者与可选上限（均至少为 1 的正值语义）。
    public init(
        allowedExecutablesProvider: @escaping AllowedExecutablesProvider,
        maximumOutputBytesPerStream: Int = SafeProcessExecHandler.defaultMaximumOutputBytesPerStream,
        defaultTimeoutMilliseconds: Int64 = SafeProcessExecHandler.defaultTimeoutMilliseconds,
        maximumTimeoutMilliseconds: Int64 = SafeProcessExecHandler.maximumTimeoutMilliseconds
    ) {
        self.allowedExecutablesProvider = allowedExecutablesProvider
        self.maximumOutputBytesPerStream = max(1, maximumOutputBytesPerStream)
        self.defaultTimeoutMilliseconds = max(1, defaultTimeoutMilliseconds)
        self.maximumTimeoutMilliseconds = max(
            1, maximumTimeoutMilliseconds
        )
    }

    /// 便捷构造：固定白名单集合（全插件共用同一集合；生产装配应使用按插件提供者）。
    public convenience init(
        allowedExecutables: Set<String>,
        maximumOutputBytesPerStream: Int = SafeProcessExecHandler.defaultMaximumOutputBytesPerStream,
        defaultTimeoutMilliseconds: Int64 = SafeProcessExecHandler.defaultTimeoutMilliseconds,
        maximumTimeoutMilliseconds: Int64 = SafeProcessExecHandler.maximumTimeoutMilliseconds
    ) {
        self.init(
            allowedExecutablesProvider: { _ in allowedExecutables },
            maximumOutputBytesPerStream: maximumOutputBytesPerStream,
            defaultTimeoutMilliseconds: defaultTimeoutMilliseconds,
            maximumTimeoutMilliseconds: maximumTimeoutMilliseconds
        )
    }

    /// 从插件清单提取 process.exec 白名单：
    /// 清单能力声明 destinations 即允许的可执行文件基名或绝对路径集合。
    public static func allowedExecutables(from manifest: PluginManifest?) -> Set<String> {
        guard let manifest else { return [] }
        guard let declaration = manifest.capabilities.first(where: {
            $0.id == StandardCapabilityID.processExec
        }) else { return [] }
        return Set(declaration.destinations)
    }

    public func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: PlatformCapabilityContext
    ) async throws -> JSONValue {
        try context.checkCancellation()
        guard capability == StandardCapabilityID.processExec else {
            throw PluginError.permissionDenied(
                "能力 \(capability.rawValue) 不属于 process.exec 处理范围",
                operationID: context.childOperationID
            )
        }
        let object = try CapabilityJSONSupport.object(input, capability: capability)
        let executable = try CapabilityJSONSupport.requiredString(
            "executable", in: object, capability: capability
        )
        let arguments = try CapabilityJSONSupport.optionalStringArray("args", in: object)
        let stdinText = try CapabilityJSONSupport.optionalString("stdin", in: object)
        let requestedTimeout = try CapabilityJSONSupport.optionalInt64(
            "timeoutMs", in: object
        )
        if let requestedTimeout {
            guard requestedTimeout > 0 else {
                throw PluginError.invalidState("字段 timeoutMs 必须为正数")
            }
        }
        let timeoutMs = Self.effectiveTimeout(
            requestedMilliseconds: requestedTimeout,
            defaultMilliseconds: defaultTimeoutMilliseconds,
            maximumMilliseconds: maximumTimeoutMilliseconds,
            remainingBudgetMilliseconds: context.remainingBudgetMs
        )

        let resolvedURL = try resolveAllowedExecutable(
            executable, callerPluginID: context.callerPluginID
        )
        try context.checkCancellation()

        let outcome = try await runProcess(
            executableURL: resolvedURL,
            arguments: arguments,
            stdinText: stdinText,
            timeoutMilliseconds: timeoutMs,
            context: context
        )
        try context.checkCancellation()
        return .object([
            "exitCode": .number(.int(Int64(outcome.exitCode))),
            "stdout": .string(Self.lossyUTF8String(outcome.stdout)),
            "stderr": .string(Self.lossyUTF8String(outcome.stderr)),
            "timedOut": .bool(outcome.timedOut)
        ])
    }

    /// 截断可能切断 UTF-8 多字节序列，故用修复式解码而非全有全无转换。
    private static func lossyUTF8String(_ data: Data) -> String {
        String(decoding: Array(data), as: UTF8.self) // swiftlint:disable:this optional_data_string_conversion
    }

    /// 有效超时：缺省值兜底、上限夹取、且绝不超出父操作剩余预算。
    static func effectiveTimeout(
        requestedMilliseconds: Int64?,
        defaultMilliseconds: Int64,
        maximumMilliseconds: Int64,
        remainingBudgetMilliseconds: Int64
    ) -> Int64 {
        var effective = min(
            requestedMilliseconds ?? defaultMilliseconds, maximumMilliseconds
        )
        if remainingBudgetMilliseconds >= 1 {
            effective = min(effective, remainingBudgetMilliseconds)
        }
        return max(1, effective)
    }

    // MARK: - 白名单校验与路径解析

    /// 解析并校验可执行文件：先按白名单裁决（未命中 permissionDenied），
    /// 命中后再定位真实可执行文件（不存在/不可执行 invalidState）。
    private func resolveAllowedExecutable(
        _ executable: String, callerPluginID: PluginID
    ) throws -> URL {
        let malformed = executable.isEmpty || executable.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0)
                || CharacterSet.controlCharacters.contains($0)
        }
        guard !malformed else {
            throw PluginError.invalidState("字段 executable 不合法")
        }
        let allowed = allowedExecutablesProvider(callerPluginID)
        let resolved = Self.resolveExecutablePath(executable)
        guard Self.isAllowed(
            executable: executable, resolvedPath: resolved?.path, allowed: allowed
        ) else {
            // 错误文本只回基名，避免回显插件提供的任意路径细节。
            throw PluginError.permissionDenied(
                "可执行文件 \(Self.baseName(executable)) 不在插件 process.exec 白名单内"
            )
        }
        guard let resolved else {
            throw PluginError.invalidState("可执行文件不存在或不可执行")
        }
        return resolved
    }

    /// 白名单匹配：精确路径、输入原样或「清单基名声明」三种口径任一即命中。
    static func isAllowed(
        executable: String, resolvedPath: String?, allowed: Set<String>
    ) -> Bool {
        if allowed.contains(executable) { return true }
        if let resolvedPath, allowed.contains(resolvedPath) { return true }
        let base = baseName(executable)
        // 清单声明基名（条目本身不含路径分隔符）时按基名放行；
        // 声明绝对路径的条目不会被基名输入绕过（须解析路径精确命中）。
        return allowed.contains { entry in
            !entry.contains("/") && entry == base
        }
    }

    static func baseName(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// 定位真实可执行文件：含路径分隔符时按路径解析，否则在 PATH 中查找。
    static func resolveExecutablePath(_ executable: String) -> URL? {
        if executable.contains("/") {
            let url: URL
            if executable.hasPrefix("/") {
                url = URL(fileURLWithPath: executable)
            } else {
                let cwd = URL(
                    fileURLWithPath: FileManager.default.currentDirectoryPath,
                    isDirectory: true
                )
                url = cwd.appendingPathComponent(executable)
            }
            let standardized = url.standardizedFileURL
            return isExecutableFile(atPath: standardized.path) ? standardized : nil
        }
        var searchDirectories = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init)
        searchDirectories += ["/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen: Set<String> = []
        for directory in searchDirectories where seen.insert(directory).inserted {
            let candidate = (directory as NSString)
                .appendingPathComponent(executable)
            if isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate).standardizedFileURL
            }
        }
        return nil
    }

    private static func isExecutableFile(atPath path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    // MARK: - 进程执行

    struct ProcessOutcome {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
    }

    /// 直启子进程并等待终态；超时强杀、取消终止分别在运行状态机内收敛。
    private func runProcess(
        executableURL: URL,
        arguments: [String],
        stdinText: String?,
        timeoutMilliseconds: Int64,
        context: PlatformCapabilityContext
    ) async throws -> ProcessOutcome {
        // 子进程早退时向已关闭 stdin 写数据会触发 SIGPIPE，先在本进程忽略之。
        signal(SIGPIPE, SIG_IGN)

        let process = Foundation.Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let state = ProcessRunState(
            childOperationID: context.childOperationID,
            maximumOutputBytesPerStream: maximumOutputBytesPerStream
        )
        state.setProcess(process)
        // terminationHandler 与读泵必须在 run() 前挂载，消除早期输出竞态。
        process.terminationHandler = { terminated in
            state.recordTermination(
                status: terminated.terminationStatus,
                reason: terminated.terminationReason
            )
        }
        Self.attachReadPump(pipe: stdoutPipe, state: state, isStdout: true)
        Self.attachReadPump(pipe: stderrPipe, state: state, isStdout: false)

        do {
            try process.run()
        } catch {
            Self.detachReadPump(pipe: stdoutPipe)
            Self.detachReadPump(pipe: stderrPipe)
            throw PluginError.dependencyUnavailable("可执行文件启动失败")
        }

        Self.writeStdin(stdinText, to: stdinPipe)
        let deadline = Date().addingTimeInterval(Double(timeoutMilliseconds) / 1_000)
        let monitor = startMonitor(state: state, context: context, deadline: deadline)
        defer { monitor.cancel() }

        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    state.setContinuation(continuation)
                }
            } onCancel: {
                state.requestCancel()
            }
        } catch is CancellationError {
            throw PluginError.cancelled(
                "process.exec 执行已被取消", operationID: context.childOperationID
            )
        }
    }

    /// 挂载输出读泵：持续排空管道（防子进程写满阻塞），数据进有界缓冲；
    /// EOF（availableData 为空）时摘除并登记。
    private static func attachReadPump(
        pipe: Pipe, state: ProcessRunState, isStdout: Bool
    ) {
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { readable in
            let data = readable.availableData
            if data.isEmpty {
                readable.readabilityHandler = nil
                state.recordEOF(isStdout: isStdout)
                return
            }
            state.appendOutput(data, isStdout: isStdout)
        }
    }

    private static func detachReadPump(pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = nil
    }

    /// 写入 stdin 并关闭写端（空输入直接关闭）；写入失败不吞没子进程终态。
    private static func writeStdin(_ stdinText: String?, to pipe: Pipe) {
        let writeHandle = pipe.fileHandleForWriting
        guard let stdinText, !stdinText.isEmpty else {
            try? writeHandle.close()
            return
        }
        let payload = Data(stdinText.utf8)
        DispatchQueue.global(qos: .utility).async {
            try? writeHandle.write(contentsOf: payload)
            try? writeHandle.close()
        }
    }

    /// 监督循环：协作取消与期限到达时强杀；终止后短暂宽限排空输出。
    /// 这是进程监督而非业务等待，10ms 步长仅驱动强杀判定。
    private func startMonitor(
        state: ProcessRunState,
        context: PlatformCapabilityContext,
        deadline: Date
    ) -> Task<Void, Never> {
        Task { [state] in
            while !Task.isCancelled {
                if state.isFinished { break }
                if context.isCancellationRequested {
                    state.requestCancel()
                    break
                }
                if Date() >= deadline {
                    state.markTimedOutAndKill()
                }
                if state.finishIfTerminationGracePeriodElapsed() { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
    }
}

// MARK: - 运行状态机

/// 单次进程运行的共享状态：终止/EOF/超时/取消竞速收敛为唯一续体唤醒。
private final class ProcessRunState: @unchecked Sendable {
    /// 终止后等待管道 EOF 的宽限期上限：孙进程持有管道写端时不无限挂起。
    static let terminationGracePeriod: TimeInterval = 0.25

    private let lock = NSLock()
    private var continuation: CheckedContinuation<SafeProcessExecHandler.ProcessOutcome, Error>?
    private var process: Foundation.Process?
    private var finished = false
    private var cancelled = false
    private var timedOut = false
    private var terminationStatus: Int32?
    private var terminatedAt: Date?
    private var stdoutEOF = false
    private var stderrEOF = false

    let childOperationID: OperationID
    let stdoutBuffer: BoundedOutputBuffer
    let stderrBuffer: BoundedOutputBuffer

    init(childOperationID: OperationID, maximumOutputBytesPerStream: Int) {
        self.childOperationID = childOperationID
        self.stdoutBuffer = BoundedOutputBuffer(capacity: maximumOutputBytesPerStream)
        self.stderrBuffer = BoundedOutputBuffer(capacity: maximumOutputBytesPerStream)
    }

    /// 是否已唤醒等待续体（监督循环退出条件）。
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func setProcess(_ process: Foundation.Process) {
        lock.lock()
        self.process = process
        lock.unlock()
    }

    /// 登记等待续体；登记前已取消/已完成时立即按既定终态唤醒（不挂起泄漏）。
    /// 快速进程可能在续体登记前即终止并完成 EOF，此时按已认领终态快照唤醒。
    func setContinuation(
        _ newContinuation: CheckedContinuation<SafeProcessExecHandler.ProcessOutcome, Error>
    ) {
        lock.lock()
        if cancelled {
            finished = true
            lock.unlock()
            newContinuation.resume(throwing: Self.cancelledError(operationID: childOperationID))
            return
        }
        if finished {
            let status = terminationStatus ?? -1
            let isTimedOut = timedOut
            lock.unlock()
            newContinuation.resume(returning: SafeProcessExecHandler.ProcessOutcome(
                exitCode: status,
                stdout: stdoutBuffer.snapshot(),
                stderr: stderrBuffer.snapshot(),
                timedOut: isTimedOut
            ))
            return
        }
        continuation = newContinuation
        lock.unlock()
    }

    func appendOutput(_ data: Data, isStdout: Bool) {
        if isStdout {
            stdoutBuffer.append(data)
        } else {
            stderrBuffer.append(data)
        }
    }

    func recordTermination(status: Int32, reason: Foundation.Process.TerminationReason) {
        _ = reason
        lock.lock()
        if terminationStatus == nil {
            terminationStatus = status
            terminatedAt = Date()
        }
        let action = readyActionLocked()
        lock.unlock()
        resume(action)
    }

    func recordEOF(isStdout: Bool) {
        lock.lock()
        if isStdout { stdoutEOF = true } else { stderrEOF = true }
        let action = readyActionLocked()
        lock.unlock()
        resume(action)
    }

    /// 期限到达：标记 timedOut 并 SIGKILL；终态仍由终止/EOF 条件收敛。
    func markTimedOutAndKill() {
        lock.lock()
        if !timedOut && !finished {
            timedOut = true
        }
        let target = process
        lock.unlock()
        Self.killProcess(target)
    }

    /// 协作取消（任务取消或 context 取消）：终止进程并立即以 cancelled 唤醒。
    func requestCancel() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        cancelled = true
        finished = true
        let pending = continuation
        continuation = nil
        let target = process
        lock.unlock()
        Self.killProcess(target)
        pending?.resume(throwing: Self.cancelledError(operationID: childOperationID))
    }

    /// 进程已终止但管道 EOF 未到（孙进程持有写端）时，宽限期满强制收敛。
    @discardableResult
    func finishIfTerminationGracePeriodElapsed() -> Bool {
        lock.lock()
        guard !finished, let terminatedAt, terminationStatus != nil,
            Date().timeIntervalSince(terminatedAt) >= Self.terminationGracePeriod else {
            lock.unlock()
            return false
        }
        let action = forcedActionLocked()
        lock.unlock()
        resume(action)
        return true
    }

    // MARK: 收敛判定（调用时须持 lock）

    /// 终止 + 双路 EOF 齐备（或已取消标记）时的续体动作。
    private func readyActionLocked() -> CheckedContinuation<SafeProcessExecHandler.ProcessOutcome, Error>? {
        guard !finished, terminationStatus != nil, stdoutEOF, stderrEOF else { return nil }
        return claimFinishLocked()
    }

    private func forcedActionLocked() -> CheckedContinuation<SafeProcessExecHandler.ProcessOutcome, Error>? {
        claimFinishLocked()
    }

    /// 在持锁状态下认领终态并摘除续体；返回待唤醒续体。
    private func claimFinishLocked() -> CheckedContinuation<SafeProcessExecHandler.ProcessOutcome, Error>? {
        guard !finished else { return nil }
        finished = true
        let pending = continuation
        continuation = nil
        return pending
    }

    /// 在锁外唤醒续体：取消优先，其次以当前状态快照完成。
    private func resume(
        _ pending: CheckedContinuation<SafeProcessExecHandler.ProcessOutcome, Error>?
    ) {
        guard let pending else { return }
        lock.lock()
        let isCancelled = cancelled
        let status = terminationStatus ?? -1
        let isTimedOut = timedOut
        lock.unlock()
        if isCancelled {
            pending.resume(throwing: Self.cancelledError(operationID: childOperationID))
            return
        }
        pending.resume(returning: SafeProcessExecHandler.ProcessOutcome(
            exitCode: status,
            stdout: stdoutBuffer.snapshot(),
            stderr: stderrBuffer.snapshot(),
            timedOut: isTimedOut
        ))
    }

    private static func cancelledError(operationID: OperationID) -> PluginError {
        PluginError.cancelled("process.exec 执行已被取消", operationID: operationID)
    }

    /// SIGKILL 强杀（期限强杀语义；SIGKILL 不可被子进程忽略）。
    private static func killProcess(_ process: Foundation.Process?) {
        guard let process, process.isRunning, process.processIdentifier > 0 else { return }
        kill(process.processIdentifier, SIGKILL)
    }
}

/// 有界输出缓冲：超限部分丢弃但继续排空管道，保证子进程不被写满阻塞。
private final class BoundedOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var storage = Data()

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        let room = capacity - storage.count
        guard room > 0 else { return }
        if chunk.count <= room {
            storage.append(chunk)
        } else {
            storage.append(chunk.prefix(room))
        }
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
