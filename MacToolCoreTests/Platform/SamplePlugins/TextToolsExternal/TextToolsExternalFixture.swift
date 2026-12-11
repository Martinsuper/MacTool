//
// TextToolsExternalFixture.swift
// MacTool 插件平台 · MacToolPlatformTests · SamplePlugins/TextToolsExternal
//
// T21 文本整理外部示例的宿主侧夹具（仅测试目标使用，不随子进程编译）：
// - `TextToolsExternalProcessBuilder`：在临时 SPM 工程中以纯
//   Foundation + PluginSDK + ExtensionTransport + T15 同源
//   `TextToolsDomain.swift` 源码构建真实独立外部子进程可执行文件
//   （`swift build` 直接启动、不经 shell；子进程入口文件
//   `TextToolsExternalPluginMain.swift` 以嵌入源码字符串写入
//   临时工程（故意不用 `main.swift` 命名以避免脚本模式顶层代码
//   与 `@main` 冲突），绝不在本测试目标出现顶层 `@main`）；
//   构建产物全程复用一次，复制进每个测试的
//   `TemporaryPluginStorage` 后直接启动；
// - `TextToolsExternalSessionAdapter`：把 `FoundationProcessLauncher`
//   启动的真实进程句柄 + `BidirectionalRPCChannel` 适配为 T20
//   `ExternalPluginSessionProtocol`，与 T20 生命周期协调器完成
//   `plugin.initialize` / `plugin.activate` / `command.execute` /
//   `task.cancel` / `settings.snapshot`（反向）/ `plugin.deactivate` /
//   `terminate` 全链路（握手只发送一次，由适配器 `initialize()`
//   发起并复用同一通道，此后不再重复 `plugin.initialize`）；
// - 终止语义镜像 T18：先关闭通道（stdin EOF 优雅停用），注入的
//   `VirtualClock` 宽限期到达仍未退出时升级 SIGTERM，再到期
//   SIGKILL 并收割；全程零真实睡眠等待（期限由虚拟时钟推进或
//   进程退出事件驱动）；
// - stdout 纯净性：宿主侧传输包装记录子进程 stdout 的全部字节，
//   测试结束可逐字节以帧读取器复核（`finishAtEOF`）；stderr 经
//   `BoundedStderrBuffer` 独立捕获，绝不混入 stdout 帧流。//

import CoreTypes
import Darwin
import ExtensionTransport
import Foundation
import PluginKernel
import PluginSDK

// MARK: - 退出/期限竞速门

/// 单次完成门：进程退出事件与注入虚拟时钟期限竞速，先到者胜出。
private final class TextToolsExternalExitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var result = false
    private var continuation: CheckedContinuation<Bool, Never>?

    func completeExit() { finish(true) }
    func completeDeadline() { finish(false) }

    private func finish(_ value: Bool) {
        let resumed: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard !completed else { return nil }
            completed = true
            result = value
            return continuation
        }
        resumed?.resume(returning: value)
    }

    func wait() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            var immediate: Bool?
            lock.lock()
            if completed {
                immediate = result
            } else {
                continuation = cont
            }
            lock.unlock()
            if let immediate { cont.resume(returning: immediate) }
        }
    }
}

// MARK: - 记录与断线信号传输包装

/// 宿主侧传输包装：记录子进程 stdout 全部字节（纯净性复核），
/// 读侧 EOF / 写端故障 / 本地关闭时向会话适配器广播断线。
public final class TextToolsExternalRecordingTransport:
    RPCFrameTransport, @unchecked Sendable {
    private let underlying: any RPCFrameTransport
    private let note: @Sendable (String) -> Void
    private let lock = NSLock()
    private var recorded = Data()
    private var fired = false

    public init(
        underlying: any RPCFrameTransport,
        note: @escaping @Sendable (String) -> Void
    ) {
        self.underlying = underlying
        self.note = note
    }

    public func read() async throws -> Data? {
        let chunk = try await underlying.read()
        if let chunk {
            lock.withLock { recorded.append(chunk) }
        } else {
            fire("子进程 stdout EOF")
        }
        return chunk
    }

    public func write(_ data: Data) async throws {
        do {
            try await underlying.write(data)
        } catch {
            fire("写端故障")
            throw error
        }
    }

    public func close() async {
        fire("本地关闭")
        await underlying.close()
    }

    /// 子进程 stdout 的全部原始字节（帧纯净性复核用）。
    public func recordedData() -> Data {
        lock.withLock { recorded }
    }

    private func fire(_ reason: String) {
        let shouldFire: Bool = lock.withLock {
            guard !fired else { return false }
            fired = true
            return true
        }
        if shouldFire { note(reason) }
    }
}

// MARK: - 真实子进程会话适配器（T20 协议）

/// 把真实外部进程通道适配为 T20 `ExternalPluginSessionProtocol`：
/// 传输错误归类为 `ExternalSessionError`（断线/期限/形态非法），
/// 对端结构化错误原样重抛为 `PluginError`（保留 kind 与副作用事实）。
/// 出站请求序号与通道内部单调序列镜像登记，供 `rpc.cancel` 精确
/// 命中在途请求的传输层请求 ID。
public actor TextToolsExternalSessionAdapter: ExternalPluginSessionProtocol {
    public let sessionID: SessionID

    private let channel: BidirectionalRPCChannel
    private let handle: any ExternalProcessHandle
    private let recordingTransport: TextToolsExternalRecordingTransport
    private let initializeParams: JSONValue
    private let clock: VirtualClock
    private let stderrBuffer: BoundedStderrBuffer
    private let counter: ResourceCounter
    private let childTaskIdentifier: String

    private var disconnectHandlers: [@Sendable (String) async -> Void] = []
    private var requestSequence = 0
    private var lastCommandRequestID: RequestID?
    private var handshakeSummaryValue: ExternalHandshakeSummary?
    private var didTerminate = false
    private var terminationSignals: [Int32] = []
    private var exitStatusValue: Int32?

    init(
        channel: BidirectionalRPCChannel,
        handle: any ExternalProcessHandle,
        recordingTransport: TextToolsExternalRecordingTransport,
        sessionID: SessionID,
        initializeParams: JSONValue,
        clock: VirtualClock,
        stderrBuffer: BoundedStderrBuffer,
        counter: ResourceCounter,
        childTaskIdentifier: String
    ) {
        self.channel = channel
        self.handle = handle
        self.recordingTransport = recordingTransport
        self.sessionID = sessionID
        self.initializeParams = initializeParams
        self.clock = clock
        self.stderrBuffer = stderrBuffer
        self.counter = counter
        self.childTaskIdentifier = childTaskIdentifier
    }

    // MARK: 断线广播与诊断访问器

    /// 传输包装回调的断线通知入口（快照后逐个广播，不重入适配器）。
    public func noteDisconnected(reason: String) {
        let handlers = disconnectHandlers
        for handler in handlers {
            Task { await handler(reason) }
        }
    }

    /// 子进程 PID（真实进程）。
    public func processIdentifierValue() -> Int32? {
        handle.processIdentifier
    }

    /// 子进程是否仍在运行。
    public func isChildRunning() -> Bool {
        handle.isRunning
    }

    /// 向子进程发送信号（SIGKILL 突杀用例直接使用）。
    @discardableResult
    public func sendChildSignal(_ signalNumber: Int32) -> Bool {
        handle.sendSignal(signalNumber)
    }

    /// 等待并返回子进程退出状态（已退出时立即返回）。
    public func waitForExitStatus() async -> Int32 {
        await handle.waitUntilExit()
    }

    /// 最近一次 `command.execute` 的传输层请求 ID（rpc.cancel 命中用）。
    public func lastCommandRequestIDValue() -> RequestID? {
        lastCommandRequestID
    }

    /// 握手协商摘要（`initialize()` 成功后非空，只发送一次握手）。
    public func handshakeSummaryValuePublic() -> ExternalHandshakeSummary? {
        handshakeSummaryValue
    }

    /// 子进程 stdout 的全部原始字节（帧纯净性复核用）。
    public func recordedStdoutData() -> Data {
        recordingTransport.recordedData()
    }

    /// 子进程 stderr 文本（独立管道捕获，不含混入帧流的日志）。
    public func stderrTextValue() -> String {
        String(decoding: stderrBuffer.currentData, as: UTF8.self)
    }

    /// 终止时发送过的信号序列（诊断）。
    public func terminationSignalsValue() -> [Int32] {
        terminationSignals
    }

    /// 观测到的退出状态（终止完成后非空）。
    public func exitStatusValuePublic() -> Int32? {
        exitStatusValue
    }

    // MARK: 出站请求（序号镜像登记）

    /// 经适配器统一出站：序号在发送前登记（与通道单调序列一致），
    /// `command.execute` 的请求 ID 额外留存供 rpc.cancel 精确命中。
    private func callTracked(
        method: String,
        params: JSONValue,
        lane: RPCLane? = nil,
        tracking: ExternalRequestTracking? = nil
    ) async throws -> JSONValue {
        requestSequence += 1
        let requestID = try RequestID("req-\(requestSequence)")
        tracking?.record(requestID)
        if method == ProtocolMethod.commandExecute.rawValue {
            lastCommandRequestID = requestID
        }
        do {
            return try await channel.call(method: method, params: params, lane: lane)
        } catch {
            throw Self.map(error)
        }
    }

    // MARK: ExternalPluginSessionProtocol

    public func initialize() async throws -> ExternalHandshakeSummary {
        let result = try await callTracked(
            method: ProtocolMethod.pluginInitialize.rawValue,
            params: initializeParams,
            lane: .control
        )
        let parsed: InitializeResult
        do {
            parsed = try InitializeResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
        let summary = ExternalHandshakeSummary(
            pluginID: parsed.pluginID,
            pluginVersion: parsed.pluginVersion,
            protocolVersion: parsed.protocolVersion,
            declaredFeatures: parsed.features,
            negotiatedLimits: parsed.limits,
            serviceContracts: parsed.serviceContracts
        )
        handshakeSummaryValue = summary
        return summary
    }

    public func activate(
        generation: GenerationID, grantedCapabilities: [JSONValue]
    ) async throws -> ExternalActivationBindings {
        let params = try ActivateParams(
            json: .object([
                "sessionID": .string(sessionID.rawValue),
                "generation": .string(generation.rawValue),
                "grantedCapabilities": .array(grantedCapabilities)
            ]),
            path: .root
        )
        let result = try await callTracked(
            method: ProtocolMethod.pluginActivate.rawValue,
            params: params.jsonRepresentation,
            lane: .control
        )
        let parsed: ActivateResult
        do {
            parsed = try ActivateResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
        return ExternalActivationBindings(
            generation: parsed.generation,
            commandIDs: parsed.commandIDs,
            providerIDs: parsed.providerIDs
        )
    }

    public func deactivate(
        generation: GenerationID, reason: DeactivationReason
    ) async throws -> ExternalDeactivationSummary {
        let params = try DeactivateParams(
            json: .object([
                "sessionID": .string(sessionID.rawValue),
                "generation": .string(generation.rawValue),
                "reason": .string(reason.rawValue)
            ]),
            path: .root
        )
        let result = try await callTracked(
            method: ProtocolMethod.pluginDeactivate.rawValue,
            params: params.jsonRepresentation,
            lane: .control
        )
        let parsed: DeactivateResult
        do {
            parsed = try DeactivateResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
        return ExternalDeactivationSummary(
            generation: parsed.generation,
            released: parsed.released,
            residuals: parsed.residuals.map(\.jsonRepresentation)
        )
    }

    public func healthSnapshot() async throws -> ExternalHealthSnapshot {
        let params = try HealthParams(
            json: .object(["sessionID": .string(sessionID.rawValue)]), path: .root
        )
        let result = try await callTracked(
            method: ProtocolMethod.pluginHealth.rawValue,
            params: params.jsonRepresentation,
            lane: .control
        )
        let parsed: HealthResult
        do {
            parsed = try HealthResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
        return ExternalHealthSnapshot(
            state: parsed.state,
            generation: parsed.generation,
            activeOperations: parsed.activeOperations,
            resourceCount: parsed.resourceCount
        )
    }

    public func executeCommand(
        _ params: CommandExecuteParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        let result = try await callTracked(
            method: ProtocolMethod.commandExecute.rawValue,
            params: params.jsonRepresentation,
            tracking: tracking
        )
        do {
            return try InvocationResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
    }

    public func invokeService(
        _ params: ServiceInvokeParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        let result = try await callTracked(
            method: ProtocolMethod.serviceInvoke.rawValue,
            params: params.jsonRepresentation,
            tracking: tracking
        )
        do {
            return try InvocationResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
    }

    public func cancelTask(_ params: TaskCancelParams) async throws -> TaskCancelResult {
        let result = try await callTracked(
            method: ProtocolMethod.taskCancel.rawValue,
            params: params.jsonRepresentation,
            lane: .control
        )
        do {
            return try TaskCancelResult(json: result, path: .root)
        } catch {
            throw ExternalSessionError.malformedResponse("\(error)")
        }
    }

    public func cancelRPC(
        _ requestID: RequestID, reason: String
    ) async throws -> ExternalRPCCancelOutcome {
        // rpc.cancel 自身消耗一个出站请求序号，先行同步镜像计数。
        requestSequence += 1
        let outcome: BidirectionalRPCChannel.RPCCancelOutcome
        do {
            outcome = try await channel.cancelRequest(requestID, reason: reason)
        } catch {
            throw Self.map(error)
        }
        return ExternalRPCCancelOutcome(rawValue: outcome.rawValue) ?? .notFound
    }

    /// 终止回收（幂等）：关闭通道令子进程 stdin EOF 优雅退出；
    /// 注入虚拟时钟宽限期到达仍未退出时 SIGTERM，再到期 SIGKILL。
    public func terminate(gracePeriodMs: Int64) async {
        if didTerminate { return }
        didTerminate = true
        await channel.close()
        var exited = await awaitExitOrGrace(gracePeriodMs)
        if !exited {
            if handle.sendSignal(SIGTERM) { terminationSignals.append(SIGTERM) }
            exited = await awaitExitOrGrace(gracePeriodMs)
        }
        if !exited {
            if handle.sendSignal(SIGKILL) { terminationSignals.append(SIGKILL) }
            _ = await handle.waitUntilExit()
        }
        exitStatusValue = await handle.waitUntilExit()
        counter.release(.task, identifier: childTaskIdentifier)
    }

    /// 退出/虚拟期限竞速：任一先到立即返回（退出事件驱动优先）。
    private func awaitExitOrGrace(_ graceMilliseconds: Int64) async -> Bool {
        if !handle.isRunning { return true }
        let gate = TextToolsExternalExitGate()
        let clock = self.clock
        let grace = max(1, graceMilliseconds)
        let exitTask = Task { [handle] in
            _ = await handle.waitUntilExit()
            gate.completeExit()
        }
        let deadlineTask = Task {
            await clock.sleep(milliseconds: grace)
            gate.completeDeadline()
        }
        let exited = await gate.wait()
        exitTask.cancel()
        deadlineTask.cancel()
        return exited
    }

    public func setInboundRequestHandler(
        _ method: String, _ handler: ExternalInboundRequestHandler?
    ) async {
        let wrapped: RPCRequestHandler?
        if let handler {
            wrapped = { request in
                do {
                    return try await handler(request.params)
                } catch let pluginError as PluginError {
                    throw try Self.rpcFailure(from: pluginError)
                }
            }
        } else {
            wrapped = nil
        }
        await channel.setRequestHandler(method, wrapped)
    }

    public func setDisconnectHandler(
        _ handler: (@Sendable (String) async -> Void)?
    ) async {
        disconnectHandlers = handler.map { [$0] } ?? []
    }

    // MARK: 错误映射

    /// 传输/通道错误 → ExternalSessionError；对端结构化错误 → PluginError。
    private static func map(_ error: Error) -> Error {
        switch error {
        case let channelError as RPCChannelError:
            switch channelError {
            case .closed(let reason):
                return ExternalSessionError.disconnected(reason.description)
            case .deadlineExceeded(let method):
                return ExternalSessionError.requestTimeout(method)
            default:
                return ExternalSessionError.malformedResponse("\(channelError)")
            }
        case let responseError as RPCResponseError:
            return pluginError(from: responseError)
        default:
            return error
        }
    }

    /// 对端结构化错误响应 → PluginError（保留 kind 与副作用事实）。
    private static func pluginError(from error: RPCResponseError) -> PluginError {
        if let data = error.response.error?.errorData {
            return PluginError(
                kind: data.kind,
                message: error.message,
                outcome: data.outcome,
                retry: data.retry,
                operationID: data.operationID,
                details: data.details
            )
        }
        if let kind = PlatformErrorKind(reservedRPCCode: error.code) {
            return PluginError(kind: kind, message: error.message)
        }
        if let applicationCode = try? ApplicationErrorCode(error.code) {
            return PluginError(
                applicationCode: applicationCode, message: error.message
            )
        }
        return PluginError.businessFailure(error.message)
    }

    /// 入站处理器抛出的 PluginError → 结构化 RPC 失败。
    private static func rpcFailure(from pluginError: PluginError) throws -> RPCRequestFailure {
        let code: ProtocolErrorCode
        if let kind = pluginError.kind {
            code = .platform(kind)
        } else if let applicationCode = pluginError.applicationCode {
            code = .application(applicationCode)
        } else {
            code = .standard(.internalError)
        }
        return try RPCRequestFailure(
            code: code,
            message: pluginError.message,
            data: pluginError.errorData.jsonRepresentation
        )
    }
}

// MARK: - 子进程构建器（SPM 临时工程，直接启动不经 shell）

/// 构建产物收集盒（swift build 输出诊断）。
private final class TextToolsExternalOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.withLock { data.append(chunk) }
    }

    func text() -> String {
        let snapshot = lock.withLock { data }
        return String(decoding: snapshot, as: UTF8.self)
    }
}

/// 真实外部子进程构建与启动夹具：SPM 工程只在临时目录组装，
/// 共享构建产物缓存一次（避免每个测试重复编译），测试结束由
/// 测试类统一清理；子进程一律经 `FoundationProcessLauncher`
/// 直接启动（不经 shell）到 `TemporaryPluginStorage` 中的副本。
public enum TextToolsExternalProcessBuilder {
    private static let lock = NSLock()
    // 缓存读写均经 lock 保护。
    nonisolated(unsafe) private static var cachedBinaryURL: URL?
    nonisolated(unsafe) private static var sharedBuildDirectory: URL?

    /// 子进程入口源码（嵌入字符串写入临时工程；本测试目标不出现
    /// 顶层 `@main`，避免与 MacToolPlatformTests 链接冲突）。
    static let childMainSource = #"""
    import ExtensionTransport
    import Foundation
    import PluginSDK

    @main
    struct TextToolsExternalPluginMain {
        static func main() async {
            guard let descriptor = try? TextToolsExternalDescriptorFactory.makeDescriptor() else {
                return
            }
            await ExternalPluginProcessEntry.runStandardIO(
                descriptor: descriptor,
                makeInstance: { try TextToolsExternalDescriptorFactory.makeInstance() }
            )
        }
    }
    """#

    /// 临时 SPM 工程清单（模块图与 project.yml 依赖一致）。
    static let packageManifestSource = #"""
    // swift-tools-version:5.9
    import PackageDescription

    let package = Package(
        name: "TextToolsExternalPluginPackage",
        platforms: [.macOS(.v14)],
        targets: [
            .target(name: "CoreTypes", path: "Sources/CoreTypes"),
            .target(
                name: "ServiceContracts",
                dependencies: ["CoreTypes"],
                path: "Sources/ServiceContracts"
            ),
            .target(
                name: "PluginSDK",
                dependencies: ["CoreTypes", "ServiceContracts"],
                path: "Sources/PluginSDK"
            ),
            .target(
                name: "ExtensionTransport",
                dependencies: ["PluginSDK"],
                path: "Sources/ExtensionTransport"
            ),
            // @main 入口需 -parse-as-library：旧 SwiftPM 对名为
            // main.swift 的入口文件不传该标志（CI 实测报错），
            // 入口文件改名之外此处再显式声明，双重保险。
            .executableTarget(
                name: "TextToolsExternalPlugin",
                dependencies: ["ExtensionTransport", "PluginSDK", "CoreTypes"],
                path: "Sources/TextToolsExternalPlugin",
                swiftSettings: [.unsafeFlags(["-parse-as-library"])]
            ),
        ]
    )
    """#

    /// 取得共享构建的真实子进程可执行文件（首次调用时构建一次）。
    public static func sharedBinaryURL() async throws -> URL {
        if let cached = cachedBinaryValue() { return cached }
        let built = try await buildSharedBinary()
        storeBuiltBinary(built)
        return built
    }

    private static func cachedBinaryValue() -> URL? {
        lock.withLock { cachedBinaryURL }
    }

    private static func storeBuiltBinary(_ url: URL) {
        lock.withLock { cachedBinaryURL = url }
    }

    private static func recordBuildDirectory(_ url: URL) {
        lock.withLock { sharedBuildDirectory = url }
    }

    /// 清理共享 SPM 构建目录（测试类收尾调用，幂等）。
    public static func removeSharedBuildDirectory() {
        lock.lock()
        let directory = sharedBuildDirectory
        cachedBinaryURL = nil
        sharedBuildDirectory = nil
        lock.unlock()
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// 把共享二进制复制进测试的临时存储（直接启动不经 shell）。
    public static func copyBinary(
        to storage: TemporaryPluginStorage
    ) async throws -> URL {
        let source = try await sharedBinaryURL()
        let binDirectory = storage.rootDirectoryURL
            .appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(
            at: binDirectory, withIntermediateDirectories: true
        )
        let destination = binDirectory.appendingPathComponent("text-tools")
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: destination.path
        )
        return destination
    }

    /// 直接启动真实子进程并建立宿主通道，返回 T20 会话适配器。
    public static func launchSession(
        binaryURL: URL,
        workingDirectoryURL: URL,
        sessionID: SessionID,
        barrier: TaskBarrier,
        clock: VirtualClock,
        counter: ResourceCounter
    ) async throws -> TextToolsExternalSessionAdapter {
        let childTaskIdentifier = "text-tools-ext-child-\(sessionID.rawValue)"
        counter.acquire(.task, identifier: childTaskIdentifier)
        do {
            let stderrBuffer = try BoundedStderrBuffer(byteLimit: 256 * 1024)
            let spec = try ExternalProcessSpec(
                executableURL: binaryURL,
                arguments: [],
                workingDirectoryURL: workingDirectoryURL,
                environment: ExternalProcessSpec.makeMinimalEnvironment()
            )
            let launch = try await FoundationProcessLauncher().launch(
                spec, stderrSink: { data in stderrBuffer.append(data) }
            )

            // 断线广播盒：传输包装先于适配器构造，经盒解耦。
            final class AdapterBox: @unchecked Sendable {
                weak var adapter: TextToolsExternalSessionAdapter?
            }
            let adapterBox = AdapterBox()
            let recordingTransport = TextToolsExternalRecordingTransport(
                underlying: launch.transport
            ) { reason in
                Task { await adapterBox.adapter?.noteDisconnected(reason: reason) }
            }
            let channel = BidirectionalRPCChannel(
                identifier: "host-text-tools-ext-\(sessionID.rawValue)",
                transport: recordingTransport,
                limits: .standard,
                controlPolicy: .standard
            )
            let adapter = TextToolsExternalSessionAdapter(
                channel: channel,
                handle: launch.handle,
                recordingTransport: recordingTransport,
                sessionID: sessionID,
                initializeParams: .object([
                    "pluginID": .string(TextToolsManifestBuilder.pluginIDRaw),
                    "sessionID": .string(sessionID.rawValue),
                    "protocolVersions": .array([.number(.int(1))]),
                    "hostAPI": .string("1.0.0"),
                    "requiredFeatures": .array([.string("typedCommands")]),
                    "optionalFeatures": .array([]),
                    "limits": NegotiationLimits.defaults.jsonRepresentation
                ]),
                clock: clock,
                stderrBuffer: stderrBuffer,
                counter: counter,
                childTaskIdentifier: childTaskIdentifier
            )
            adapterBox.adapter = adapter
            // 子进程门闩进度通知 → 宿主屏障（确定性同步，无轮询）。
            await channel.setNotificationHandler(
                ProtocolMethod.taskProgress.rawValue
            ) { _ in
                barrier.arrive(at: TextToolsExternalGate.enteredPhase)
            }
            await channel.start()
            return adapter
        } catch {
            counter.release(.task, identifier: childTaskIdentifier)
            throw error
        }
    }

    // MARK: 内部构建

    /// 从本夹具文件路径向上定位仓库根目录（含 project.yml 与模块目录）。
    private static func repositoryRoot() throws -> URL {
        var directory = URL(fileURLWithPath: #filePath)
        for _ in 0..<12 {
            directory = directory.deletingLastPathComponent()
            let candidate = directory
            if FileManager.default.fileExists(
                atPath: candidate.appendingPathComponent("project.yml").path
            ), FileManager.default.fileExists(
                atPath: candidate.appendingPathComponent("MacTool/PluginSDK").path
            ) {
                return candidate
            }
        }
        throw PluginError.invalidState("未定位仓库根目录（夹具路径异常）")
    }

    /// 组装临时 SPM 工程并构建真实子进程可执行文件。
    private static func buildSharedBinary() async throws -> URL {
        let root = try repositoryRoot()
        let buildDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "MacToolT21ExternalBuild-\(UUID().uuidString)", isDirectory: true
            )
        recordBuildDirectory(buildDirectory)
        let sourcesDirectory = buildDirectory.appendingPathComponent(
            "Sources", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: sourcesDirectory, withIntermediateDirectories: true
        )

        // 1) 平台模块源码（保留子目录层级）。
        for module in ["CoreTypes", "ServiceContracts", "PluginSDK", "ExtensionTransport"] {
            try copyModuleSources(
                from: root.appendingPathComponent("MacTool/\(module)", isDirectory: true),
                to: sourcesDirectory.appendingPathComponent(module, isDirectory: true)
            )
        }

        // 2) 子进程可执行源码：同源插件实现 + T15 领域层 + 清单构建器
        //    + 嵌入的 @main 入口字符串（单一事实源，绝不复制领域代码）。
        let executableDirectory = sourcesDirectory.appendingPathComponent(
            "TextToolsExternalPlugin", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: executableDirectory, withIntermediateDirectories: true
        )
        let sampleRoot = root.appendingPathComponent(
            "MacToolCoreTests/Platform/SamplePlugins", isDirectory: true
        )
        let externalSources = [
            sampleRoot.appendingPathComponent(
                "TextToolsExternal/TextToolsExternalPlugin.swift"),
            sampleRoot.appendingPathComponent("TextTools/TextToolsDomain.swift"),
            sampleRoot.appendingPathComponent("TextTools/TextToolsManifest.swift")
        ]
        for source in externalSources {
            try FileManager.default.copyItem(
                at: source,
                to: executableDirectory.appendingPathComponent(source.lastPathComponent)
            )
        }
        try childMainSource.write(
            to: executableDirectory.appendingPathComponent(
                "TextToolsExternalPluginMain.swift"
            ),
            atomically: true,
            encoding: .utf8
        )
        try packageManifestSource.write(
            to: buildDirectory.appendingPathComponent("Package.swift"),
            atomically: true,
            encoding: .utf8
        )

        // 3) 直接启动 swift build（不经 shell；输出有界收集以便诊断）。
        _ = try await runSwiftBuild(packagePath: buildDirectory.path)
        let binary = buildDirectory
            .appendingPathComponent(".build/release", isDirectory: true)
            .appendingPathComponent("TextToolsExternalPlugin")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw PluginError.invalidState(
                "SPM 构建产物缺失或不可执行：\(binary.path)"
            )
        }
        return binary
    }

    /// 递归复制模块内全部 Swift 源文件（保留相对层级）。
    private static func copyModuleSources(from sourceRoot: URL, to destRoot: URL) throws {
        try FileManager.default.createDirectory(
            at: destRoot, withIntermediateDirectories: true
        )
        guard let enumerator = FileManager.default.enumerator(
            at: sourceRoot, includingPropertiesForKeys: [.isRegularFileKey]
        ) else {
            throw PluginError.invalidState("模块源目录不可枚举：\(sourceRoot.path)")
        }
        let rootPrefix = sourceRoot.standardizedFileURL.path + "/"
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.standardizedFileURL.path.dropFirst(rootPrefix.count))
            let dest = destRoot.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: dest.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: url, to: dest)
        }
    }

    /// 直接启动 `swift build -c release`（不经 shell），收集输出诊断。
    private static func runSwiftBuild(packagePath: String) async throws -> String {
        let process = Foundation.Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        process.arguments = ["build", "-c", "release", "--package-path", packagePath]
        process.environment = Foundation.ProcessInfo.processInfo.environment
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let outputBox = TextToolsExternalOutputBox()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            outputBox.append(handle.availableData)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            outputBox.append(handle.availableData)
        }
        let status: Int32 = await withCheckedContinuation { continuation in
            process.terminationHandler = { terminated in
                continuation.resume(returning: terminated.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: -1)
            }
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        let output = outputBox.text()
        guard status == 0 else {
            throw PluginError.invalidState(
                "外部子进程 SPM 构建失败（status \(status)）：\(output.suffix(4000))"
            )
        }
        return output
    }
}
