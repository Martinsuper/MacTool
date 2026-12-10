//
// BusinessPluginRegressionTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T57 四类业务插件回归（docs/plugin-implementation-tasks.md T57）：
// - 启动器：搜索→启动→停用快照禁用→再启动全链路（假目录后端次序
//   断言）、未知目标结构化拒绝；
// - 输入增强：规则命中→停用直通→权限撤回降级直通→重新激活恢复
//   （假权限供给切换驱动）、合成事件零命中、停用幂等；
// - 剪贴板：采集入存储→停用停订阅且数据保留→重新激活续采、粘贴
//   经假写缝隙整表一致、归档进出口往返（与 T46 存储面联动）；
// - 截图：建会→采集（假后端）→编辑标注→导出租约→经共享枢纽 OCR
//   假提供方识别（含坐标换算断言）→双会话关闭后租约存活读取；
//   取消采集收敛无帧；
// - 独立启停矩阵：逐类停用后其余三类核心命令仍成功；
// - 主命令回退：未激活时经菜单快照命令触发宿主休眠激活路径
//   （假激活器次序断言，沿既有宿主测试替身模式复刻，不新造通道）。
// 全部经公开面驱动、假缝隙注入与虚拟时钟/任务屏障编排；无真实
// 系统权限弹窗、菜单点击、进程拉起与真实等待（全文无真实睡眠）.
//

import CoreTypes
import Foundation
import PlatformServices
import PluginKernel
import PluginSDK
import PluginUI
import ServiceContracts
import XCTest

// MARK: - 通用时钟适配（T57 前缀，避免与既有文件替身耦合）

/// 虚拟期限句柄包装（OperationDeadlineHandle 适配）。
private struct T57DeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// T07 VirtualClock 到 OperationClock 的适配器（advance 驱动）。
private struct T57OperationClock: OperationClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T57DeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

/// VirtualClock 适配为输入引擎时钟缝隙（单调毫秒约定）。
private struct T57InputClockAdapter: InputEnhancerClock {
    let clock: VirtualClock

    func nowMilliseconds() -> Int64 {
        clock.currentMilliseconds
    }
}

// MARK: - 启动器假目录后端（记录调用次序）

/// 记录调用次序的假应用目录后端：内存应用表、激活状态迁移，
/// 每次调用按 list/query/activate/frontmost 记入事件序列。
private final class T57FakeDirectoryBackend:
    LauncherApplicationDirectoryBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var applications: [LauncherApplicationEntry]
    private var frontmost: LauncherApplicationEntry?
    private var eventsStorage: [String] = []
    private var activateCallCountStorage = 0
    private var activatedTargetsStorage: [LauncherLaunchTarget] = []

    static let assignedProcessIdentifier: Int32 = 4321

    init(
        applications: [LauncherApplicationEntry],
        frontmost: LauncherApplicationEntry? = nil
    ) {
        self.applications = applications
        self.frontmost = frontmost
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return eventsStorage
    }

    var activateCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return activateCallCountStorage
    }

    var activatedTargets: [LauncherLaunchTarget] {
        lock.lock()
        defer { lock.unlock() }
        return activatedTargetsStorage
    }

    func resetEvents() {
        lock.lock()
        eventsStorage = []
        lock.unlock()
    }

    private func index(matching target: LauncherLaunchTarget) -> Int? {
        switch target {
        case .bundleID(let bundleID):
            return applications.firstIndex { $0.bundleID == bundleID }
        case .processIdentifier(let pid):
            return applications.firstIndex { $0.processIdentifier == pid }
        }
    }

    func listApplications() async throws -> [LauncherApplicationEntry] {
        lock.lock()
        eventsStorage.append("list")
        let current = applications
        lock.unlock()
        return current
    }

    func application(
        for target: LauncherLaunchTarget
    ) async throws -> LauncherApplicationEntry? {
        lock.lock()
        eventsStorage.append("query:\(target.kindName)=\(target.identifierValue)")
        let found = index(matching: target).map { applications[$0] }
        lock.unlock()
        return found
    }

    func activate(target: LauncherLaunchTarget) async throws {
        lock.lock()
        eventsStorage.append("activate:\(target.kindName)=\(target.identifierValue)")
        activateCallCountStorage += 1
        activatedTargetsStorage.append(target)
        guard let targetIndex = index(matching: target) else {
            lock.unlock()
            throw PluginError.dependencyUnavailable(
                "fake backend 未找到目标：\(target.kindName)=\(target.identifierValue)"
            )
        }
        let current = applications[targetIndex]
        let updated: LauncherApplicationEntry
        do {
            updated = try LauncherApplicationEntry(
                bundleID: current.bundleID,
                displayName: current.displayName,
                processIdentifier: current.processIdentifier
                    ?? Self.assignedProcessIdentifier,
                isRunning: true
            )
        } catch {
            lock.unlock()
            throw error
        }
        applications[targetIndex] = updated
        frontmost = updated
        lock.unlock()
    }

    func frontmostApplication() async throws -> LauncherApplicationEntry? {
        lock.lock()
        eventsStorage.append("frontmost")
        let result = frontmost
        lock.unlock()
        return result
    }
}

// MARK: - 输入增强假缝隙

/// 内存权限缝隙替身：记录查询次数，支持同步推送状态变化。
private final class T57FakePermission: InputEnhancerPermissionSeam, @unchecked Sendable {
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

/// 假事件投递：手动推送事件；退订后保留回调以模拟在途迟到事件。
private final class T57FakeDelivery: InputEnhancerEventDelivering, @unchecked Sendable {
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
        counter?.acquire(.subscription, identifier: "t57-input-subscription")
    }

    func unsubscribe() {
        lock.lock()
        unsubscribes += 1
        lock.unlock()
        counter?.release(.subscription, identifier: "t57-input-subscription")
    }

    /// 手动推送一个事件（订阅中或退订后均可，用于迟到场景）。
    func push(_ event: InputEnhancerEvent) {
        lock.lock()
        let currentHandler = handler
        lock.unlock()
        currentHandler?(event)
    }
}

/// 线程安全输出事件收集器。
private final class T57OutputCollector: @unchecked Sendable {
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

// MARK: - 剪贴板假缝隙

/// 假变化观察缝隙：手动推送快照；退订后保留回调模拟在途迟到投递。
private final class T57FakeObserver: ClipboardPanelObserving, @unchecked Sendable {
    private let lock = NSLock()
    private let counter: ResourceCounter?
    private var handler: (@Sendable (ClipboardPanelSnapshot) -> Void)?
    private var subscribes = 0
    private var cancels = 0

    init(counter: ResourceCounter? = nil) {
        self.counter = counter
    }

    var subscribeCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return subscribes
    }

    var cancelCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cancels
    }

    func subscribeToChanges(
        handler: @escaping @Sendable (ClipboardPanelSnapshot) -> Void
    ) throws -> ClipboardPanelSubscription {
        lock.lock()
        self.handler = handler
        subscribes += 1
        lock.unlock()
        counter?.acquire(.subscription, identifier: "t57-clipboard-subscription")
        return ClipboardPanelSubscription(cancellation: { [weak self] in
            self?.noteCancelled()
        })
    }

    private func noteCancelled() {
        lock.lock()
        cancels += 1
        lock.unlock()
        counter?.release(.subscription, identifier: "t57-clipboard-subscription")
    }

    func push(_ snapshot: ClipboardPanelSnapshot) {
        lock.lock()
        let currentHandler = handler
        lock.unlock()
        currentHandler?(snapshot)
    }
}

/// 假写入缝隙：记录每次整表写入的格式集。
private final class T57FakeWriter: ClipboardPanelWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var writes: [[ClipboardFormatData]] = []
    private var attempts = 0

    var writeCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return writes.count
    }

    var attemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return attempts
    }

    var lastWrittenFormats: [ClipboardFormatData]? {
        lock.lock()
        defer { lock.unlock() }
        return writes.last
    }

    func writeFormats(_ formats: [ClipboardFormatData]) throws {
        lock.lock()
        attempts += 1
        writes.append(formats)
        lock.unlock()
    }
}

/// 假呈现缝隙：计数呈现 / 隐藏调用。
private final class T57FakePresenter: ClipboardPanelPresenting, @unchecked Sendable {
    private let lock = NSLock()
    private var presentCount = 0
    private var dismissCount = 0

    var presentCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return presentCount
    }

    var dismissCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return dismissCount
    }

    func presentPanel() throws {
        lock.lock()
        presentCount += 1
        lock.unlock()
    }

    func dismissPanel() throws {
        lock.lock()
        dismissCount += 1
        lock.unlock()
    }

    func setCloseHandler(_ handler: @escaping @Sendable () -> Void) {
        // 本回归不模拟用户关闭，登记为空操作。
    }
}

// MARK: - 截图会话假缝隙

/// 可变状态的假权限查询：按需切换状态并计数。
private final class T57ShotPermissionQuery:
    ScreenshotPermissionQuerying, @unchecked Sendable {
    private let lock = NSLock()
    private let capabilityID: CapabilityID
    private var status: LifecyclePermissionStatus
    private var queryCountStorage = 0

    init(capabilityID: CapabilityID, status: LifecyclePermissionStatus) {
        self.capabilityID = capabilityID
        self.status = status
    }

    var queryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return queryCountStorage
    }

    func setStatus(_ newStatus: LifecyclePermissionStatus) {
        lock.lock()
        status = newStatus
        lock.unlock()
    }

    func screenCapturePermissionSnapshot() async -> PermissionStatusSnapshot {
        lock.lock()
        queryCountStorage += 1
        let current = status
        lock.unlock()
        return PermissionStatusSnapshot(capabilityID: capabilityID, status: current)
    }
}

/// 记录调用的假枚举缝隙。
private final class T57ShotEnumerator:
    ScreenshotTargetEnumerating, @unchecked Sendable {
    private let lock = NSLock()
    private let displays: [ScreenshotDisplayInfo]
    private let windows: [ScreenshotWindowInfo]

    init(displays: [ScreenshotDisplayInfo], windows: [ScreenshotWindowInfo]) {
        self.displays = displays
        self.windows = windows
    }

    func listDisplays() async throws -> [ScreenshotDisplayInfo] {
        lock.lock()
        defer { lock.unlock() }
        return displays
    }

    func listWindows() async throws -> [ScreenshotWindowInfo] {
        lock.lock()
        defer { lock.unlock() }
        return windows
    }
}

/// 假单帧采集缝隙：立即返回可配置帧，或被任务屏障挂起（取消时
/// 屏障确定性抛错，模拟协作式取消）；时间戳取自虚拟时钟。
private final class T57ShotCapturer:
    ScreenshotFrameCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private let clock: VirtualClock
    private let barrier: TaskBarrier?
    private var callCountStorage = 0

    init(clock: VirtualClock, barrier: TaskBarrier? = nil) {
        self.clock = clock
        self.barrier = barrier
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return callCountStorage
    }

    func captureFrame(target: ScreenshotTarget) async throws -> ScreenshotFrameDescriptor {
        lock.lock()
        callCountStorage += 1
        lock.unlock()
        if let barrier {
            try await barrier.arriveAndWait(at: "capture-in-flight")
        }
        if Task.isCancelled { throw CancellationError() }
        return ScreenshotFrameDescriptor(
            target: target,
            width: 1920,
            height: 1080,
            byteCount: 4096,
            contentDigest: "fake-digest-\(target.identifier)",
            capturedAtMilliseconds: clock.currentMilliseconds
        )
    }
}

/// 记录调用的假覆盖呈现缝隙：签发递增令牌并记录关闭次数。
private final class T57ShotOverlayPresenter:
    ScreenshotOverlayPresenting, @unchecked Sendable {
    private let lock = NSLock()
    private var presentCallCountStorage = 0
    private var closeCallCountStorage = 0
    private var nextTokenNumber = 0

    var presentCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return presentCallCountStorage
    }

    var closeCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return closeCallCountStorage
    }

    func presentOverlay(
        target: ScreenshotTarget, size: ScreenshotSize
    ) async throws -> ScreenshotOverlayToken {
        lock.lock()
        presentCallCountStorage += 1
        nextTokenNumber += 1
        let rawValue = "overlay-\(nextTokenNumber)"
        lock.unlock()
        return ScreenshotOverlayToken(rawValue: rawValue)
    }

    func closeOverlay(token: ScreenshotOverlayToken) async throws {
        lock.lock()
        closeCallCountStorage += 1
        lock.unlock()
    }
}

// MARK: - 截图编辑假缝隙与上下文替身

/// 静默事件替身（满足 OperationContext.events）。
private actor T57EditorEventsDouble: OperationEvents {
    func progress(_ event: ProgressEvent) async {}
    func append(_ text: String, to stream: StreamID) async throws {}
}

/// 静默能力替身（满足 OperationContext.capabilities）。
private actor T57EditorCapabilityDouble: CapabilityClient {
    func request(
        definition: CapabilityDefinition,
        input: JSONValue,
        operation: any OperationContext
    ) async throws -> JSONValue {
        .object([:])
    }
}

/// 静默配置替身（满足 OperationContext.settings）。
private actor T57EditorSettingsDouble: SettingsAccess {
    func snapshot(as route: SettingsRoute) async throws -> SettingsSnapshot {
        try SettingsSnapshot(route: route, revision: 1, values: .object([:]))
    }

    func update(
        expectedRevision: Int64, values: JSONValue, for route: SettingsRoute
    ) async throws -> Int64 {
        throw PluginError.invalidState("测试替身不支持配置写入")
    }
}

/// 静默资源替身（导出走真实资源引擎，不经此替身）。
private actor T57EditorResourceDouble: ResourceAccess {
    func create(
        _ request: ResourceCreateRequest, operation: any OperationContext
    ) async throws -> ResourceLease {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }

    func read(
        _ request: ResourceReadRequest, operation: any OperationContext
    ) async throws -> ResourceReadChunk {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }

    func write(
        _ request: ResourceWriteRequest, operation: any OperationContext
    ) async throws -> ResourceWriteConfirmation {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }

    func seal(
        _ request: ResourceSealRequest, operation: any OperationContext
    ) async throws -> SealedResource {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }

    func retain(
        _ request: ResourceRetainRequest, operation: any OperationContext
    ) async throws -> ResourceRetainedLease {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }

    func release(
        _ request: ResourceReleaseRequest, operation: any OperationContext
    ) async throws -> Bool {
        throw PluginError.invalidState("测试替身不支持资源访问")
    }
}

/// 租约生命周期观察者：签发/释放映射到 ResourceCounter 的 lease 类别。
private final class T57LeaseObserver: ResourceLeaseLifecycleObserver, @unchecked Sendable {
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

/// 假编解码器：记录编码输入，返回配置好的字节与像素尺寸。
private final class T57FakeCodec: ScreenshotEditorCodec, @unchecked Sendable {
    private let lock = NSLock()
    private var outputData = Data("fake-image-bytes".utf8)
    private var outputWidth = 1920
    private var outputHeight = 1080
    private var inputsStorage: [ScreenshotEditorCodecInput] = []

    var inputs: [ScreenshotEditorCodecInput] {
        lock.lock()
        defer { lock.unlock() }
        return inputsStorage
    }

    func respond(data: Data, width: Int, height: Int) {
        lock.lock()
        outputData = data
        outputWidth = width
        outputHeight = height
        lock.unlock()
    }

    func encode(_ input: ScreenshotEditorCodecInput) async throws -> ScreenshotEditorCodecOutput {
        lock.lock()
        inputsStorage.append(input)
        let data = outputData
        let width = outputWidth
        let height = outputHeight
        lock.unlock()
        if Task.isCancelled { throw CancellationError() }
        return ScreenshotEditorCodecOutput(data: data, width: width, height: height)
    }
}

// MARK: - 共享枢纽假 OCR 提供方

/// 假 OCR 处理器：记录请求，确定性返回桩响应。
private actor T57FakeOCRHandler: ScreenshotOCRHandler {
    private var response: OCRRecognizeResponse
    private(set) var requests: [OCRRecognizeRequest] = []

    init(response: OCRRecognizeResponse) {
        self.response = response
    }

    func invoke(
        _ input: OCRRecognizeRequest, context: any OperationContext
    ) async throws -> OCRRecognizeResponse {
        requests.append(input)
        return response
    }

    func callCount() -> Int { requests.count }
    func recordedRequests() -> [OCRRecognizeRequest] { requests }
}

// MARK: - 宿主休眠激活替身（沿 T40 模式复刻）

/// 虚拟时钟的 PluginPlatformClock 适配器（绝不真实等待）。
private struct T57VirtualPlatformClock: PluginPlatformClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func sleep(untilMilliseconds deadline: Int64) async {
        await clock.armSleep(untilMilliseconds: deadline).wait()
    }
}

/// 假激活器：记录 activate/deactivate/execute 次序事件；
/// 激活登记 .task 计数，停用核销（资源归零断言用）。
private final class T57FakeActivator: PluginPlatformActivator, @unchecked Sendable {
    private let counter: ResourceCounter
    private let lock = NSLock()
    private var eventsStorage: [String] = []

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return eventsStorage
    }

    func activate(pluginID: PluginID, manifest: PluginManifest) async throws {
        lock.lock()
        eventsStorage.append("activate:\(pluginID.rawValue)")
        lock.unlock()
        counter.acquire(.task, identifier: pluginID.rawValue)
    }

    func deactivate(pluginID: PluginID, reason: DeactivationReason) async throws {
        lock.lock()
        eventsStorage.append("deactivate:\(pluginID.rawValue)")
        lock.unlock()
        counter.release(.task, identifier: pluginID.rawValue)
    }

    func executeCommand(pluginID: PluginID, commandID: CommandID) async throws {
        lock.lock()
        eventsStorage.append(
            "execute:\(pluginID.rawValue):\(commandID.rawValue)"
        )
        lock.unlock()
    }
}

/// 假完整性验证器：恒已验签通过。
private final class T57FakeVerifier: PluginPackageVerifying, @unchecked Sendable {
    func verifyPackage(
        packageDirectory: URL,
        manifest: PluginManifest,
        integrityManifest: PackageIntegrityManifest,
        mode: PackageVerificationMode
    ) throws -> PackageVerificationReport {
        PackageVerificationReport(
            pluginID: manifest.id,
            packageVersion: manifest.version,
            fileCount: 2,
            totalByteCount: 0,
            mode: mode,
            signatureStatus: .verified(algorithm: "t57-fake"),
            hostArchitecture: "macos-arm64",
            declaredArchitectures: ["macos-arm64"]
        )
    }
}

/// 内存诊断汇（静默记录）。
private final class T57RecordingDiagnostics: PluginPlatformDiagnosticsSink,
    @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEvents: [PluginPlatformDiagnosticEvent] = []

    var events: [PluginPlatformDiagnosticEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEvents
    }

    func record(_ event: PluginPlatformDiagnosticEvent) {
        lock.lock()
        recordedEvents.append(event)
        lock.unlock()
    }
}

// MARK: - 夹具组合类型

/// 输入增强回归夹具。
private struct T57InputFixture {
    let engine: InputEnhancerEngine
    let permission: T57FakePermission
    let delivery: T57FakeDelivery
    let clock: VirtualClock
    let outputs: T57OutputCollector
}

/// 剪贴板回归夹具。
private struct T57ClipFixture {
    let controller: ClipboardPanelController
    let store: ClipboardDomainStore
    let observer: T57FakeObserver
    let writer: T57FakeWriter
    let presenter: T57FakePresenter
    let clock: VirtualClock
}

/// 截图会话回归夹具。
private struct T57ShotFixture {
    let capability: CapabilityID
    let clock: VirtualClock
    let barrier: TaskBarrier
    let permission: T57ShotPermissionQuery
    let enumerator: T57ShotEnumerator
    let capturer: T57ShotCapturer
    let overlay: T57ShotOverlayPresenter
    let coordinator: ScreenshotSessionCoordinator
    let counter: ResourceCounter
}

/// 资源引擎部件（截图导出用）：存储 + 租约追踪 + 双插件上下文。
private struct T57EditorParts {
    let engine: KernelResourceAccess
    let store: ResourceObjectStore
    let counter: ResourceCounter
    // 追踪器对观察者为弱持有，必须由夹具强持有防签发通知无人接收。
    let leaseObserver: T57LeaseObserver
    let pluginA: PluginID
    let pluginB: PluginID

    var accessA: ScopedResourceAccess {
        ScopedResourceAccess(pluginID: pluginA, engine: engine)
    }

    var accessB: ScopedResourceAccess {
        ScopedResourceAccess(pluginID: pluginB, engine: engine)
    }

    func context(_ operationRaw: String) throws -> StaticOperationContext {
        try StaticOperationContext(
            identity: OperationIdentity(operationID: try OperationID(operationRaw)),
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-t57-editor"),
                generation: try GenerationID("gen-t57-editor")),
            remainingBudgetMs: ProtocolDeadlines.commandMs,
            events: T57EditorEventsDouble(),
            capabilities: T57EditorCapabilityDouble(),
            resources: T57EditorResourceDouble(),
            settings: T57EditorSettingsDouble())
    }
}

/// 矩阵测试共享计数盒：剪贴板变更计数与启动器代次须单调递增。
private final class T57CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var clipChange = 0
    private var launcherGen = 0

    func claimClipChange() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        clipChange += 1
        return Int64(clipChange)
    }

    func claimLauncherGen() -> Int {
        lock.lock()
        defer { lock.unlock() }
        launcherGen += 1
        return launcherGen
    }
}

/// 独立启停矩阵夹具：四类子系统各自独立构造。
private struct T57MatrixFixture {
    let launcherBackend: T57FakeDirectoryBackend
    let launcherPlugin: LauncherNativePlugin
    let input: T57InputFixture
    let clip: T57ClipFixture
    let shot: T57ShotFixture
    let box: T57CounterBox
}

/// 业务插件类别（矩阵枚举）。
private enum T57PluginClass: CaseIterable {
    case launcher
    case inputEnhancer
    case clipboard
    case screenshot
}

// MARK: - 测试主体

@MainActor
final class BusinessPluginRegressionTests: XCTestCase {
    // MARK: 通用夹具辅助

    private func t57LauncherEntry(
        _ bundleID: String,
        _ displayName: String,
        pid: Int32? = nil,
        running: Bool = false
    ) throws -> LauncherApplicationEntry {
        try LauncherApplicationEntry(
            bundleID: bundleID,
            displayName: displayName,
            processIdentifier: pid,
            isRunning: running
        )
    }

    private func t57LauncherContext() throws -> StaticOperationContext {
        let route = try SettingsRoute(LauncherPluginManifestFactory.settingsRouteRaw)
        let settings = SettingsDouble(route: route, revision: 1, values: .object([:]))
        return try OperationContextFixture.makeContext(settings: settings)
    }

    private func t57LauncherPluginContext(generation: String) throws -> PluginContextDouble {
        let route = try SettingsRoute(LauncherPluginManifestFactory.settingsRouteRaw)
        return PluginContextDouble(
            identity: PluginIdentity(
                pluginID: try PluginID(LauncherPluginManifestFactory.pluginIDRaw),
                pluginVersion: try SemanticVersion(
                    parsing: LauncherPluginManifestFactory.pluginVersionRaw
                )
            ),
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-t57-launcher"),
                generation: try GenerationID(generation)
            ),
            settings: SettingsDouble(route: route, revision: 1, values: .object([:])),
            services: ServiceClientsDouble(),
            scope: ScopeDouble()
        )
    }

    private func t57PanelContext() throws -> StaticOperationContext {
        let route = try SettingsRoute(ClipboardPanelManifestFactory.settingsRouteRaw)
        let settings = SettingsDouble(route: route, revision: 1, values: .object([:]))
        return try OperationContextFixture.makeContext(settings: settings)
    }

    private func t57KeyEvent(
        _ code: Int64, synthetic: Bool = false
    ) throws -> InputEnhancerEvent {
        try .key(
            keyCode: code, modifiers: [],
            timestampMilliseconds: 0, isSynthetic: synthetic
        )
    }

    private func t57RemapRule() throws -> InputEnhancerRule {
        try InputEnhancerRule(
            matcher: try .key(keyCode: 36, modifiers: []),
            action: try .remapKey(keyCode: 30, modifiers: [])
        )
    }

    private func t57MakeInputFixture(counter: ResourceCounter? = nil) throws -> T57InputFixture {
        let permission = T57FakePermission(status: .granted)
        let delivery = T57FakeDelivery(counter: counter)
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let outputs = T57OutputCollector()
        let engine = InputEnhancerEngine(
            rules: [try t57RemapRule()],
            permission: permission,
            delivery: delivery,
            clock: T57InputClockAdapter(clock: clock),
            outputHandler: { events in outputs.append(events) }
        )
        return T57InputFixture(
            engine: engine, permission: permission, delivery: delivery,
            clock: clock, outputs: outputs
        )
    }

    private func t57MakeClipFixture(counter: ResourceCounter? = nil) -> T57ClipFixture {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let store = ClipboardDomainStore(
            backend: InMemoryClipboardDomainBackend(),
            clock: T57OperationClock(clock: clock)
        )
        let observer = T57FakeObserver(counter: counter)
        let writer = T57FakeWriter()
        let presenter = T57FakePresenter()
        let controller = ClipboardPanelController(
            store: store, observer: observer, writer: writer, presenter: presenter
        )
        return T57ClipFixture(
            controller: controller, store: store, observer: observer,
            writer: writer, presenter: presenter, clock: clock
        )
    }

    private func t57ClipSnapshot(
        _ changeCount: Int64, text: String
    ) throws -> ClipboardPanelSnapshot {
        ClipboardPanelSnapshot(
            changeCount: changeCount,
            formats: [try ClipboardFormatData.plainText(text)]
        )
    }

    private func t57MakeShotFixture(gatedCapture: Bool = false) throws -> T57ShotFixture {
        let capability = try CapabilityID("screen.capture")
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "t57-screenshot-capture")
        let permission = T57ShotPermissionQuery(
            capabilityID: capability, status: .granted
        )
        let enumerator = T57ShotEnumerator(
            displays: [
                ScreenshotDisplayInfo(
                    id: "display-1", label: "主显示器",
                    size: ScreenshotSize(width: 1920, height: 1080), isMain: true
                ),
                ScreenshotDisplayInfo(
                    id: "display-2", label: "副显示器",
                    size: ScreenshotSize(width: 2560, height: 1440)
                )
            ],
            windows: [
                ScreenshotWindowInfo(
                    id: "window-1",
                    owningApplicationLabel: "com.example.editor",
                    titleDigest: "title-digest-w1",
                    bounds: ScreenshotBounds(x: 10, y: 20, width: 800, height: 600)
                )
            ]
        )
        let capturer = T57ShotCapturer(
            clock: clock, barrier: gatedCapture ? barrier : nil
        )
        let overlay = T57ShotOverlayPresenter()
        let coordinator = ScreenshotSessionCoordinator(
            capabilityID: capability,
            clock: T57OperationClock(clock: clock),
            targetEnumerator: enumerator,
            frameCapturer: capturer,
            permissionQuery: permission,
            overlayPresenter: overlay,
            frameByteLimitPolicy: try ScreenshotFrameByteLimitPolicy(maxBytes: 1_048_576)
        )
        return T57ShotFixture(
            capability: capability, clock: clock, barrier: barrier,
            permission: permission, enumerator: enumerator, capturer: capturer,
            overlay: overlay, coordinator: coordinator, counter: ResourceCounter()
        )
    }

    /// 建会并按覆盖令牌在资源计数器登记（测试侧记账）。
    private func t57CreateTracked(
        _ fixture: T57ShotFixture, target: ScreenshotTarget
    ) async throws -> ScreenshotSessionRecord {
        let record = try await fixture.coordinator.createSession(target: target)
        if let token = record.overlayToken {
            fixture.counter.acquire(.window, identifier: token.rawValue)
        }
        return record
    }

    /// 终态到达后核销覆盖令牌记账（重复核销无副作用）。
    private func t57ReleaseTracked(
        _ fixture: T57ShotFixture, record: ScreenshotSessionRecord
    ) {
        if let token = record.overlayToken {
            fixture.counter.release(.window, identifier: token.rawValue)
        }
    }

    private func t57MakeEditorParts() throws -> T57EditorParts {
        let clock = VirtualClock(startingAtMilliseconds: 1_000)
        let counter = ResourceCounter()
        let store = ResourceObjectStore(
            limits: try ResourceObjectLimits(
                maxObjectBytes: 64 * 1024 * 1024,
                maxPluginBytes: 256 * 1024 * 1024,
                maxGlobalBytes: 1024 * 1024 * 1024,
                memoryWorkingSetBytes: 8 * 1024 * 1024))
        let leaseObserver = T57LeaseObserver(counter: counter)
        let tracker = ResourceLeaseTracker(
            clock: T57OperationClock(clock: clock),
            observer: leaseObserver,
            onLastReferenceRelease: { [store] resourceID in
                await store.destroy(resourceID: resourceID)
            })
        let engine = KernelResourceAccess(store: store, tracker: tracker)
        return T57EditorParts(
            engine: engine,
            store: store,
            counter: counter,
            leaseObserver: leaseObserver,
            pluginA: try PluginID("com.example.t57-editor-a"),
            pluginB: try PluginID("com.example.t57-editor-b"))
    }

    /// 断言异步操作抛出指定类别的 PluginError。
    private func t57AssertThrowsKind(
        _ kind: PlatformErrorKind,
        _ operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("必须抛出 \(kind.rawValue) 错误", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, kind, file: file, line: line)
        } catch {
            XCTFail("必须抛出 PluginError，实际为 \(error)", file: file, line: line)
        }
    }

    // MARK: - 启动器回归全链路

    /// 搜索→启动→停用（菜单快照禁用）→再启动全链路：假目录后端
    /// 次序断言；停用后经宿主内建启动 Handler 路径仍可再启动；
    /// 未知目标结构化拒绝且零激活。
    func testLauncherSearchLaunchDeactivateSnapshotDisabledReactivateChain() async throws {
        let backend = T57FakeDirectoryBackend(applications: [
            try t57LauncherEntry("com.example.sweep", "Scalp"),
            try t57LauncherEntry("com.example.alps", "Alps"),
            try t57LauncherEntry("com.example.alpine", "Alpine"),
            try t57LauncherEntry("com.example.alpha", "Alpha", pid: 101, running: true),
            try t57LauncherEntry("com.example.middle", "Middle")
        ])
        let context = try t57LauncherContext()
        let searchHandler = LauncherSearchHandler(backend: backend)
        let launchHandler = LauncherLaunchHandler(backend: backend)

        // 搜索：假后端恰一次列表调用，四层排序（前缀组按名称序、其后包含组）。
        let searched = try await searchHandler.execute(
            LauncherSearchInput(query: "alp"), context: context
        )
        XCTAssertEqual(
            searched.results.map(\.application.bundleID),
            [
                "com.example.alpha", "com.example.alpine",
                "com.example.alps", "com.example.sweep"
            ]
        )
        XCTAssertEqual(backend.events, ["list"], "搜索须经恰一次目录列表调用")

        // 启动未运行应用：预查→激活→复查快照，后端次序确定。
        backend.resetEvents()
        let firstLaunch = try await launchHandler.execute(
            LauncherLaunchInput(bundleID: "com.example.middle"), context: context
        )
        XCTAssertTrue(firstLaunch.application.isRunning, "激活后快照应为运行中")
        XCTAssertEqual(
            firstLaunch.application.processIdentifier,
            T57FakeDirectoryBackend.assignedProcessIdentifier
        )
        XCTAssertEqual(backend.events, [
            "query:bundleID=com.example.middle",
            "activate:bundleID=com.example.middle",
            "query:bundleID=com.example.middle"
        ], "启动链须为预查→激活→复查次序")

        // 未知目标结构化拒绝且后端零激活。
        let activateCallsBeforeGhost = backend.activateCalls
        do {
            _ = try await launchHandler.execute(
                LauncherLaunchInput(bundleID: "com.example.ghost"), context: context
            )
            XCTFail("未知 bundle 目标必须被拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertTrue(error.message.contains("com.example.ghost"))
            XCTAssertEqual(error.details?["targetKind"], JSONValue.string("bundleID"))
        }
        XCTAssertEqual(
            backend.activateCalls, activateCallsBeforeGhost,
            "未知目标不得触发后端激活"
        )

        // 停用：运行身份清空；菜单快照中该插件命令以
        // pluginNotActivated 禁用（已激活构建则启用，对照断言）。
        let module = try LauncherPluginModule(backend: backend)
        let plugin = LauncherNativePlugin(module: module)
        try await plugin.activate(
            context: try t57LauncherPluginContext(generation: "gen-t57-a")
        )
        let runtimeAfterActivate = plugin.currentRuntime
        XCTAssertNotNil(runtimeAfterActivate, "激活后应记录运行身份")
        await plugin.deactivate(reason: .disabled)
        let runtimeAfterDeactivate = plugin.currentRuntime
        XCTAssertNil(runtimeAfterDeactivate, "停用后运行身份应清空")
        let reasonsAfterDeactivate = plugin.deactivationReasons
        XCTAssertEqual(reasonsAfterDeactivate, [.disabled])

        let manifest = try LauncherPluginManifestFactory.manifest()
        let pluginID = manifest.id
        let activatedAfterDeactivate: Set<PluginID> =
            plugin.currentRuntime == nil ? [] : [pluginID]
        let disabledSnapshot = PluginMenuSnapshotBuilder.build(
            manifests: [manifest],
            reservedCommandIDs: [],
            activatedPluginIDs: activatedAfterDeactivate
        )
        let disabledEntry = try XCTUnwrap(disabledSnapshot.entries.first {
            $0.commandID.rawValue == LauncherPluginManifestFactory.searchCommandIDRaw
        })
        XCTAssertFalse(disabledEntry.isEnabled, "停用后菜单命令须禁用")
        XCTAssertEqual(disabledEntry.invalidReason, .pluginNotActivated)
        XCTAssertEqual(disabledSnapshot.diagnostics.pluginNotActivatedCount, 1)

        let enabledSnapshot = PluginMenuSnapshotBuilder.build(
            manifests: [manifest],
            reservedCommandIDs: [],
            activatedPluginIDs: [pluginID]
        )
        let enabledEntry = try XCTUnwrap(enabledSnapshot.entries.first {
            $0.commandID.rawValue == LauncherPluginManifestFactory.searchCommandIDRaw
        })
        XCTAssertTrue(enabledEntry.isEnabled, "对照：已激活构建同命令须启用")

        // 再启动全链路：重新激活（新代次）恢复运行身份，宿主内建
        // 启动 Handler 路径再次启动成功且后端激活次序可测。
        try await plugin.activate(
            context: try t57LauncherPluginContext(generation: "gen-t57-b")
        )
        let runtimeAfterReactivate = plugin.currentRuntime
        XCTAssertEqual(runtimeAfterReactivate?.generation.rawValue, "gen-t57-b")
        backend.resetEvents()
        let secondLaunch = try await launchHandler.execute(
            LauncherLaunchInput(bundleID: "com.example.middle"), context: context
        )
        XCTAssertEqual(secondLaunch, firstLaunch, "再启动输出与首次一致")
        XCTAssertEqual(backend.events, [
            "query:bundleID=com.example.middle",
            "activate:bundleID=com.example.middle",
            "query:bundleID=com.example.middle"
        ])
        XCTAssertEqual(backend.activatedTargets, [
            .bundleID("com.example.middle"),
            .bundleID("com.example.middle")
        ])
        await plugin.deactivate(reason: .disabled)
    }

    // MARK: - 输入增强回归全链路

    /// 规则命中→停用直通（幂等）→迟到丢弃→重新激活恢复→权限
    /// 撤回降级直通→恢复授权不自动续跑→显式再激活恢复；合成
    /// 事件零命中贯穿全程断言。
    func testInputEnhancerHitStopPassthroughRevokeDegradeReactivateChain() async throws {
        let counter = ResourceCounter()
        let fixture = try t57MakeInputFixture(counter: counter)
        let engine = fixture.engine

        try await engine.activate()
        XCTAssertTrue(engine.isActive)
        XCTAssertEqual(fixture.delivery.subscribeCount, 1)

        // 规则命中：输出为合成重映射事件且恰记一次命中。
        let hitOutputs = engine.process(try t57KeyEvent(36))
        XCTAssertEqual(hitOutputs.count, 1)
        XCTAssertEqual(hitOutputs[0].payload, .key(keyCode: 30, modifiers: []))
        XCTAssertTrue(hitOutputs[0].isSynthetic)
        XCTAssertEqual(engine.healthSnapshot().hitCount, 1)

        // 经投递通路推送真实事件：出口恰交付一次动作。
        fixture.delivery.push(try t57KeyEvent(36))
        XCTAssertEqual(fixture.outputs.events.count, 1)
        XCTAssertEqual(engine.healthSnapshot().hitCount, 2)

        // 合成事件零规则命中：原样直通且仅过滤计数递增。
        let syntheticTrigger = try t57KeyEvent(36, synthetic: true)
        XCTAssertEqual(engine.process(syntheticTrigger), [syntheticTrigger])
        let syntheticHealth = engine.healthSnapshot()
        XCTAssertEqual(syntheticHealth.hitCount, 2, "合成事件不得命中规则")
        XCTAssertEqual(syntheticHealth.filteredSyntheticCount, 1)

        // 停用幂等：重复停用只退订一次；处理面直通、命中冻结；
        // 投递面迟到事件只丢弃计数、不经出口产出。
        engine.stop()
        engine.stop()
        XCTAssertEqual(fixture.delivery.unsubscribeCount, 1, "停用幂等：只退订一次")
        XCTAssertFalse(engine.isActive)
        let passthroughEvent = try t57KeyEvent(36)
        XCTAssertEqual(engine.process(passthroughEvent), [passthroughEvent])
        XCTAssertEqual(engine.healthSnapshot().hitCount, 2)
        fixture.delivery.push(try t57KeyEvent(36))
        XCTAssertEqual(fixture.outputs.events.count, 1, "迟到事件不得经出口产出")
        XCTAssertEqual(engine.healthSnapshot().droppedLateEventCount, 1)

        // 重新激活恢复：再次订阅且规则重新生效。
        try await engine.activate()
        XCTAssertTrue(engine.isActive)
        XCTAssertEqual(fixture.delivery.subscribeCount, 2)
        _ = engine.process(try t57KeyEvent(36))
        XCTAssertEqual(engine.healthSnapshot().hitCount, 3)

        // 权限撤回（假权限供给切换驱动）：自动降级直通、退订归零。
        fixture.permission.update(.denied, notify: true)
        XCTAssertFalse(engine.isActive)
        XCTAssertEqual(engine.activeSubscriptionCount, 0)
        XCTAssertEqual(fixture.delivery.unsubscribeCount, 2)
        var health = engine.healthSnapshot()
        XCTAssertEqual(health.status, .degraded)
        XCTAssertEqual(health.diagnosticCategory, "permissionRevoked")
        let degradedEvent = try t57KeyEvent(36)
        XCTAssertEqual(engine.process(degradedEvent), [degradedEvent])
        XCTAssertEqual(engine.healthSnapshot().hitCount, 3, "降级后不再命中")

        // 恢复授权不自动续跑：仍降级直通，须显式重新激活。
        fixture.permission.update(.granted, notify: true)
        XCTAssertFalse(engine.isActive, "恢复授权不得自动续跑订阅")
        XCTAssertEqual(engine.healthSnapshot().status, .degraded)

        // 显式重新激活：复查权限通过后恢复订阅与规则生效；
        // 合成回流在恢复后仍零命中。
        try await engine.activate()
        XCTAssertTrue(engine.isActive)
        XCTAssertEqual(fixture.delivery.subscribeCount, 3)
        health = engine.healthSnapshot()
        XCTAssertEqual(health.status, .active)
        XCTAssertNil(health.diagnosticCategory)
        let restoredOutputs = engine.process(try t57KeyEvent(36))
        XCTAssertEqual(restoredOutputs[0].payload, .key(keyCode: 30, modifiers: []))
        XCTAssertEqual(engine.healthSnapshot().hitCount, 4)
        XCTAssertEqual(engine.process(restoredOutputs[0]), restoredOutputs)
        XCTAssertEqual(engine.healthSnapshot().hitCount, 4, "合成回流不得二次命中")
        XCTAssertEqual(engine.healthSnapshot().filteredSyntheticCount, 2)

        // 收尾停用幂等（双停只退订一次）后计数归零。
        engine.stop()
        engine.stop()
        XCTAssertEqual(fixture.delivery.unsubscribeCount, 3)
        assertNoLeaks(counter)
    }

    // MARK: - 剪贴板回归全链路

    /// 采集开启入存储→停用停订阅且数据保留、迟到零记录→重新
    /// 激活续采→粘贴经假写缝隙整表一致→归档进出口往返（目标
    /// 存储与源 T46 存储面逐项一致，含短语集）。
    func testClipboardCollectDeactivateRetainReactivatePasteArchiveRoundTrip() async throws {
        let counter = ResourceCounter()
        let source = t57MakeClipFixture(counter: counter)

        // 采集开启：新快照入存储。
        try source.controller.activate(collectionEnabled: true)
        XCTAssertEqual(source.observer.subscribeCallCount, 1)
        XCTAssertTrue(source.controller.diagnostics().isCollecting)
        source.observer.push(try t57ClipSnapshot(1, text: "Alpha"))
        await source.controller.flushPendingRecordings()
        var entries = try await source.store.allEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.textContents, ["Alpha"])

        // 停用：停订阅恰一次、迟到推送零记录、既有数据保留。
        await source.controller.deactivate()
        var diagnostics = source.controller.diagnostics()
        XCTAssertFalse(diagnostics.isActive)
        XCTAssertFalse(diagnostics.isCollecting)
        XCTAssertEqual(diagnostics.activeSubscriptionCount, 0)
        XCTAssertEqual(source.observer.cancelCallCount, 1, "停用必须取消订阅一次")
        source.observer.push(try t57ClipSnapshot(2, text: "Beta"))
        await source.controller.flushPendingRecordings()
        entries = try await source.store.allEntries()
        XCTAssertEqual(entries.count, 1, "停用后推送不得新增记录")
        XCTAssertEqual(entries.first?.textContents, ["Alpha"], "停用须保留存储数据")
        XCTAssertEqual(source.controller.diagnostics().droppedLateResultCount, 1)
        await source.controller.deactivate()
        XCTAssertEqual(source.observer.cancelCallCount, 1, "停用幂等：不重复取消")

        // 重新激活续采：新变更计数快照再次入存储。
        try source.controller.activate(collectionEnabled: true)
        XCTAssertEqual(source.observer.subscribeCallCount, 2)
        source.observer.push(try t57ClipSnapshot(3, text: "Beta"))
        await source.controller.flushPendingRecordings()
        entries = try await source.store.allEntries()
        XCTAssertEqual(entries.count, 2, "重新激活后续采须正常入存储")
        XCTAssertTrue(
            entries.contains { $0.textContents == ["Alpha"] }
                && entries.contains { $0.textContents == ["Beta"] }
        )

        // 粘贴：假写缝隙须收到条目完整格式集（整表一致、次序保真）。
        let pasteID = try ClipboardEntryID("entry-t57-paste")
        let recorded = try await source.store.record(
            formats: [
                try ClipboardFormatData.plainText("PasteMe"),
                try ClipboardFormatData(
                    uniformTypeIdentifier: "public.html",
                    data: Data("<b>PasteMe</b>".utf8)
                )
            ],
            entryID: pasteID
        )
        let pasteHandler = ClipboardPanelPasteHandler(controller: source.controller)
        let context = try t57PanelContext()
        let pasteOutput = try await pasteHandler.execute(
            ClipboardPanelPasteInput(entryID: "entry-t57-paste"), context: context
        )
        XCTAssertEqual(source.writer.writeCallCount, 1)
        XCTAssertEqual(
            source.writer.lastWrittenFormats, recorded.entry.formats,
            "写入缝隙须收到与存储条目逐项一致的完整格式集"
        )
        XCTAssertEqual(
            pasteOutput.formatIdentifiers,
            recorded.entry.formats.map(\.uniformTypeIdentifier)
        )
        XCTAssertEqual(pasteOutput.useCount, 2, "粘贴后记一次使用")

        // 归档往返（含短语集）：导出命令字节与 T46 存储面导出一致，
        // 整替导入目标后条目与短语集与源逐项一致。
        let phraseSet = try ClipboardPhraseSet(
            id: try ClipboardPhraseSetID("set-t57"),
            name: "回归集",
            phrases: [try ClipboardPhrase(trigger: "hi", values: ["嗨"])]
        )
        _ = try await source.store.savePhraseSet(phraseSet)
        let expectedEntries = try await source.store.allEntries()

        let exportHandler = ClipboardPanelExportHandler(controller: source.controller)
        let exported = try await exportHandler.execute(
            ClipboardPanelExportInput(), context: context
        )
        let exportedData = try XCTUnwrap(Data(base64Encoded: exported.archiveBase64))
        let exportedDirect = try await source.store.exportArchive()
        XCTAssertEqual(exportedData, exportedDirect, "导出命令字节须与 T46 导出一致")
        XCTAssertEqual(exported.byteCount, Int64(exportedData.count))

        let target = t57MakeClipFixture()
        try target.controller.activate(collectionEnabled: false)
        let importHandler = ClipboardPanelImportHandler(controller: target.controller)
        let imported = try await importHandler.execute(
            ClipboardPanelImportInput(
                archiveBase64: exported.archiveBase64, mode: .replace
            ),
            context: context
        )
        XCTAssertEqual(imported.mode, .replace)
        XCTAssertEqual(imported.addedEntryCount, expectedEntries.count)
        XCTAssertEqual(imported.skippedDuplicateEntryCount, 0)
        XCTAssertEqual(imported.entryCount, expectedEntries.count)
        XCTAssertEqual(imported.phraseSetCount, 1)
        let roundTripEntries = try await target.store.allEntries()
        XCTAssertEqual(
            roundTripEntries, expectedEntries,
            "往返后目标条目须与源存储逐项一致"
        )
        let roundTripPhraseSets = try await target.store.allPhraseSets()
        XCTAssertEqual(roundTripPhraseSets, [phraseSet])

        await source.controller.deactivate()
        await target.controller.deactivate()
        assertNoLeaks(counter)
    }

    // MARK: - 截图回归全链路

    /// 建会→假后端采集→编辑标注→导出租约→经共享枢纽 OCR 假
    /// 提供方识别（归一化坐标×像素尺寸换算断言）→采集会话与
    /// 编辑会话均关闭后消费者租约存活读取、释放后资源销毁。
    func testScreenshotCaptureEditExportOCRLeaseSurvivesSessionClose() async throws {
        let shot = try t57MakeShotFixture()
        let parts = try t57MakeEditorParts()
        let codec = T57FakeCodec()
        let editor = ScreenshotEditorCoordinator(
            clock: T57OperationClock(clock: shot.clock),
            codec: codec,
            resourceEngine: parts.engine,
            ownerPluginID: parts.pluginA
        )

        // 会话创建与采集（假后端帧：1920×1080、注入时钟时间戳）。
        let session = try await t57CreateTracked(shot, target: .display(id: "display-1"))
        XCTAssertEqual(session.status, .created)
        let frame = try await shot.coordinator.capture(sessionID: session.sessionID)
        XCTAssertEqual(frame.width, 1920)
        XCTAssertEqual(frame.height, 1080)
        XCTAssertEqual(frame.contentDigest, "fake-digest-display-1")
        XCTAssertEqual(shot.capturer.callCount, 1)

        // 编辑标注：同一帧装配为编辑会话，矩形与文本标注入册。
        var record = try await editor.startSession(frame: frame)
        XCTAssertEqual(record.status, .editing)
        XCTAssertEqual(record.sourceFrame, frame)
        record = try await editor.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try ScreenshotEditorElement(
                id: try ScreenshotEditorElementID("rect-t57"),
                kind: .rectangle(rect: try ScreenshotEditorNormalizedRect(
                    x: 0.25, y: 0.25, width: 0.5, height: 0.5))
            )
        )
        record = try await editor.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try ScreenshotEditorElement(
                id: try ScreenshotEditorElementID("txt-t57"),
                kind: .text(
                    anchor: try ScreenshotEditorNormalizedPoint(x: 0.5, y: 0.5),
                    text: "导出回归")
            )
        )
        XCTAssertEqual(record.elements.map(\.id.rawValue), ["rect-t57", "txt-t57"])

        // 导出（PNG，编解码像素与源帧同尺寸）：密封字节与摘要、
        // 视口与元素数一致；导出后编辑会话收敛关闭。
        let fakePNG = Data("fake-png-bytes-t57".utf8)
        codec.respond(data: fakePNG, width: frame.width, height: frame.height)
        let operationA = try parts.context("op-t57-producer")
        let consumer = try ScreenshotEditorExportConsumer(
            pluginID: parts.pluginB,
            operationID: try OperationID("op-t57-consumer"),
            purpose: "截图导出消费回归")
        let exported = try await editor.export(
            sessionID: record.sessionID, expectedVersion: record.version,
            format: .png, operation: operationA, consumer: consumer)
        XCTAssertEqual(exported.format, .png)
        XCTAssertEqual(exported.pixelWidth, 1920)
        XCTAssertEqual(exported.pixelHeight, 1080)
        XCTAssertEqual(exported.elementCount, 2)
        XCTAssertEqual(exported.sealed.byteLength, Int64(fakePNG.count))
        XCTAssertEqual(exported.sealed.sha256, ResourceObjectStore.sha256Hex(fakePNG))
        XCTAssertEqual(exported.producerLease.access, .readOnly)
        XCTAssertNotNil(exported.consumerLease)
        XCTAssertEqual(codec.inputs.first?.sourceFrame, frame)
        XCTAssertEqual(codec.inputs.first?.viewport, exported.viewport)
        let editorClosed = try await editor.sessionRecord(record.sessionID)
        XCTAssertEqual(editorClosed.status, .closed, "导出成功应收敛关闭编辑会话")
        XCTAssertEqual(parts.counter.activeCount(.lease), 2, "生产者+消费者租约在册")

        // 经共享枢纽 OCR 假提供方识别：请求绑定导出密封资源与
        // 像素尺寸；响应归一化左上原点坐标，换算断言至像素矩形。
        let ocrProviderID = try ProviderID("mactool.provider.ocr.apple-vision")
        let markerText = "回归识别标记"
        let box = try OCRBoundingBox(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let line = try OCRTextLine(text: markerText, boundingBox: box, confidence: 0.9)
        let block = try OCRTextBlock(
            text: markerText, lines: [line], boundingBox: box, confidence: 0.9,
            detectedLanguage: nil)
        let ocrStub = try OCRRecognizeResponse(
            blocks: [block], coordinateSpace: .normalizedTopLeft,
            detectedLanguages: ["zh-Hans"])
        let ocrHandler = T57FakeOCRHandler(response: ocrStub)
        let hubClock = shot.clock
        let hub = ScreenshotServiceHub(
            configurations: StaticScreenshotServiceProviderConfigurations(
                configuring: [ocrProviderID],
                with: ScreenshotProviderConfiguration(accountReference: "cfg-t57-main")),
            clock: { Date(timeIntervalSince1970: Double(hubClock.currentMilliseconds) / 1_000) }
        )
        try await hub.registerOCR(providerID: ocrProviderID, handler: ocrHandler)
        let activeOCR = await hub.activeProviderID(for: .ocr)
        XCTAssertEqual(activeOCR, ocrProviderID)

        let ocrRequest = try OCRRecognizeRequest(
            resourceID: exported.sealed.resourceID,
            pixelWidth: exported.pixelWidth, pixelHeight: exported.pixelHeight,
            orientation: .up, coordinateSpace: .normalizedTopLeft,
            preferredLanguages: ["zh-Hans"], recognitionMode: .accurate)
        let context = try OperationContextFixture.makeContext()
        let recognized = try await hub.recognize(
            ocrRequest, context: context, entrance: .editor)
        XCTAssertEqual(recognized, ocrStub)
        XCTAssertEqual(recognized.plainText, markerText)
        XCTAssertEqual(recognized.coordinateSpace, .normalizedTopLeft)
        let t57Awaited5 = await ocrHandler.callCount()
        XCTAssertEqual(t57Awaited5, 1)
        let t57Awaited4 = await ocrHandler.recordedRequests()
        XCTAssertEqual(t57Awaited4, [ocrRequest])
        // 坐标换算断言：归一化 (0.25, 0.25, 0.5, 0.5) × (1920×1080)
        // 应得像素矩形 (480, 270, 960, 540)。
        let recognizedBox = try XCTUnwrap(recognized.blocks.first?.boundingBox)
        XCTAssertEqual(recognizedBox.x * Double(exported.pixelWidth), 480)
        XCTAssertEqual(recognizedBox.y * Double(exported.pixelHeight), 270)
        XCTAssertEqual(recognizedBox.width * Double(exported.pixelWidth), 960)
        XCTAssertEqual(recognizedBox.height * Double(exported.pixelHeight), 540)
        let t57Awaited3 = await hub.currentInFlightCount
        XCTAssertEqual(t57Awaited3, 0)

        // 关闭采集会话后租约存活读取：先释放生产者租约，采集
        // 会话结束（覆盖令牌恰关一次），消费者仍可读出密封字节。
        let releasedProducer = try await parts.accessA.release(
            ResourceReleaseRequest(
                resourceID: exported.producerLease.resourceID,
                leaseID: exported.producerLease.leaseID),
            operation: operationA)
        XCTAssertTrue(releasedProducer)
        let endedShot = try await shot.coordinator.endSession(session.sessionID)
        XCTAssertEqual(endedShot.status, .ended)
        XCTAssertEqual(shot.overlay.closeCallCount, 1, "覆盖令牌恰关闭一次")
        t57ReleaseTracked(shot, record: endedShot)

        let consumerLease = try XCTUnwrap(exported.consumerLease)
        let operationB = try parts.context("op-t57-consumer")
        let chunk = try await parts.accessB.read(
            ResourceReadRequest(
                resourceID: consumerLease.resourceID,
                leaseID: consumerLease.leaseID,
                offset: 0, length: Int64(fakePNG.count)),
            operation: operationB)
        XCTAssertEqual(chunk.data, fakePNG)
        XCTAssertEqual(chunk.sha256, ResourceObjectStore.sha256Hex(fakePNG))
        XCTAssertTrue(chunk.isFinal)

        // 消费者释放后底层资源销毁、全局占用与租约计数归零。
        let releasedConsumer = try await parts.accessB.release(
            ResourceReleaseRequest(
                resourceID: consumerLease.resourceID,
                leaseID: consumerLease.leaseID),
            operation: operationB)
        XCTAssertTrue(releasedConsumer)
        let snapshot = await parts.store.snapshot(resourceID: exported.sealed.resourceID)
        XCTAssertNil(snapshot, "最后租约释放后资源销毁")
        let t57Awaited2 = await parts.store.globalUsageBytes()
        XCTAssertEqual(t57Awaited2, 0)
        assertNoLeaks(parts.counter)
        assertNoLeaks(shot.counter)
    }

    /// 取消采集收敛：任务取消后会话收敛已取消、无帧滞留、覆盖
    /// 令牌恰关一次；随后结束幂等且同目标可再建会话。
    func testScreenshotCancelCaptureConvergesWithoutFrame() async throws {
        let shot = try t57MakeShotFixture(gatedCapture: true)
        let session = try await t57CreateTracked(shot, target: .display(id: "display-1"))

        let captureTask = Task {
            try await shot.coordinator.capture(sessionID: session.sessionID)
        }
        try await shot.barrier.waitForArrivals(1, at: "capture-in-flight")
        captureTask.cancel()

        switch await captureTask.result {
        case .success:
            XCTFail("采集中取消必须抛出")
        case .failure(let error):
            XCTAssertEqual((error as? PluginError)?.kind, .cancelled)
        }

        let record = try await shot.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(record.status, .cancelled, "取消后确定性收敛为已取消")
        XCTAssertNil(record.frame, "取消后无帧滞留")
        XCTAssertEqual(shot.overlay.closeCallCount, 1, "覆盖令牌恰关闭一次")
        t57ReleaseTracked(shot, record: record)

        let ended = try await shot.coordinator.endSession(session.sessionID)
        XCTAssertEqual(ended.status, .cancelled, "终态不被结束改判")
        XCTAssertEqual(shot.overlay.closeCallCount, 1, "幂等结束不得二次关闭")

        // 取消已释放同目标独占：可再建会话并正常结束。
        let next = try await t57CreateTracked(shot, target: .display(id: "display-1"))
        let nextEnded = try await shot.coordinator.endSession(next.sessionID)
        t57ReleaseTracked(shot, record: nextEnded)
        assertNoLeaks(shot.counter)
    }

    // MARK: - 独立启停矩阵

    private func t57RunLauncherCore(_ fixture: T57MatrixFixture) async throws {
        let context = try t57LauncherContext()
        let searchHandler = LauncherSearchHandler(backend: fixture.launcherBackend)
        let launchHandler = LauncherLaunchHandler(backend: fixture.launcherBackend)
        let searched = try await searchHandler.execute(
            LauncherSearchInput(query: "alp"), context: context)
        XCTAssertEqual(searched.results.first?.application.bundleID, "com.example.alpha")
        let launched = try await launchHandler.execute(
            LauncherLaunchInput(bundleID: "com.example.alpha"), context: context)
        XCTAssertTrue(launched.application.isRunning)
    }

    private func t57RunInputCore(_ fixture: T57MatrixFixture) throws {
        let outputs = fixture.input.engine.process(try t57KeyEvent(36))
        XCTAssertEqual(outputs.count, 1)
        XCTAssertEqual(outputs[0].payload, .key(keyCode: 30, modifiers: []))
        XCTAssertTrue(outputs[0].isSynthetic)
    }

    private func t57RunClipboardCore(_ fixture: T57MatrixFixture) async throws {
        let change = fixture.box.claimClipChange()
        let text = "矩阵采集-\(change)"
        fixture.clip.observer.push(try t57ClipSnapshot(change, text: text))
        await fixture.clip.controller.flushPendingRecordings()
        let entries = try await fixture.clip.store.allEntries()
        XCTAssertTrue(
            entries.contains { $0.textContents == [text] },
            "核心采集命令须入存储（变更计数 \(change)）"
        )
    }

    private func t57RunScreenshotCore(_ fixture: T57MatrixFixture) async throws {
        let session = try await t57CreateTracked(
            fixture.shot, target: .display(id: "display-1"))
        let frame = try await fixture.shot.coordinator.capture(
            sessionID: session.sessionID)
        XCTAssertEqual(frame.contentDigest, "fake-digest-display-1")
        let ended = try await fixture.shot.coordinator.endSession(session.sessionID)
        XCTAssertEqual(ended.status, .ended)
        t57ReleaseTracked(fixture.shot, record: ended)
    }

    private func t57RunCore(
        _ pluginClass: T57PluginClass, _ fixture: T57MatrixFixture
    ) async throws {
        switch pluginClass {
        case .launcher:
            try await t57RunLauncherCore(fixture)
        case .inputEnhancer:
            try t57RunInputCore(fixture)
        case .clipboard:
            try await t57RunClipboardCore(fixture)
        case .screenshot:
            try await t57RunScreenshotCore(fixture)
        }
    }

    private func t57Disable(
        _ pluginClass: T57PluginClass, _ fixture: T57MatrixFixture
    ) async throws {
        switch pluginClass {
        case .launcher:
            await fixture.launcherPlugin.deactivate(reason: .disabled)
            XCTAssertNil(fixture.launcherPlugin.currentRuntime)
        case .inputEnhancer:
            fixture.input.engine.stop()
            XCTAssertFalse(fixture.input.engine.isActive)
            let event = try t57KeyEvent(36)
            XCTAssertEqual(
                fixture.input.engine.process(event), [event],
                "停用类自身须直通（矩阵隔离对照）"
            )
        case .clipboard:
            await fixture.clip.controller.deactivate()
            XCTAssertFalse(fixture.clip.controller.diagnostics().isCollecting)
        case .screenshot:
            // 截图类无常驻插件开关：权限供给即其启用面，
            // 撤回授权等价于类级停用（建会须被拒绝）。
            fixture.shot.permission.setStatus(.denied)
            await t57AssertThrowsKind(.permissionDenied) {
                _ = try await self.t57RunScreenshotCore(fixture)
            }
        }
    }

    private func t57Enable(
        _ pluginClass: T57PluginClass, _ fixture: T57MatrixFixture
    ) async throws {
        switch pluginClass {
        case .launcher:
            let gen = fixture.box.claimLauncherGen()
            try await fixture.launcherPlugin.activate(
                context: try t57LauncherPluginContext(generation: "gen-t57-matrix-\(gen)"))
            XCTAssertNotNil(fixture.launcherPlugin.currentRuntime)
        case .inputEnhancer:
            try await fixture.input.engine.activate()
            XCTAssertTrue(fixture.input.engine.isActive)
        case .clipboard:
            try fixture.clip.controller.activate(collectionEnabled: true)
            XCTAssertTrue(fixture.clip.controller.diagnostics().isCollecting)
        case .screenshot:
            fixture.shot.permission.setStatus(.granted)
        }
    }

    /// 独立启停矩阵：四类子系统各自构造并激活；逐类停用后其余
    /// 三类核心命令仍成功，重新激活后被停类核心命令恢复。
    func testIndependentEnableDisableMatrixOthersUnaffected() async throws {
        let inputCounter = ResourceCounter()
        let clipCounter = ResourceCounter()
        let backend = T57FakeDirectoryBackend(applications: [
            try t57LauncherEntry("com.example.alpha", "Alpha", pid: 101, running: true),
            try t57LauncherEntry("com.example.alpine", "Alpine")
        ])
        let launcherPlugin = LauncherNativePlugin(
            module: try LauncherPluginModule(backend: backend))
        let matrix = T57MatrixFixture(
            launcherBackend: backend,
            launcherPlugin: launcherPlugin,
            input: try t57MakeInputFixture(counter: inputCounter),
            clip: t57MakeClipFixture(counter: clipCounter),
            shot: try t57MakeShotFixture(),
            box: T57CounterBox()
        )

        // 全量激活基线：四类核心命令均成功。
        try await matrix.launcherPlugin.activate(
            context: try t57LauncherPluginContext(generation: "gen-t57-matrix-0"))
        try await matrix.input.engine.activate()
        try matrix.clip.controller.activate(collectionEnabled: true)
        for pluginClass in T57PluginClass.allCases {
            try await t57RunCore(pluginClass, matrix)
        }

        // 逐类停用：其余三类核心命令仍成功；再启用后被停类恢复。
        for target in T57PluginClass.allCases {
            try await t57Disable(target, matrix)
            for other in T57PluginClass.allCases where other != target {
                try await t57RunCore(other, matrix)
            }
            try await t57Enable(target, matrix)
            try await t57RunCore(target, matrix)
        }

        // 收尾停用并断言订阅/窗口记账归零。
        await matrix.launcherPlugin.deactivate(reason: .disabled)
        matrix.input.engine.stop()
        await matrix.clip.controller.deactivate()
        assertNoLeaks(inputCounter)
        assertNoLeaks(clipCounter)
        assertNoLeaks(matrix.shot.counter)
    }

    // MARK: - 主命令回退（宿主休眠激活路径）

    private func t57MakeMenuManifest(
        pluginID: String,
        commands: [(id: String, title: String)],
        menus: [(location: String, command: String)]
    ) throws -> PluginManifest {
        let objectSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false)
        ])
        let json: JSONValue = .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(pluginID),
            "name": .string(pluginID),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("inProcess"),
                "module": .string("MenuTestModule"),
                "entrySymbol": .string("menu_test_entry")
            ]),
            "activation": .array([.string("onStartup")]),
            "capabilities": .array([]),
            "requires": .array([]),
            "provides": .array([]),
            "contributions": .object([
                "commands": .array(commands.map { command in
                    .object([
                        "id": .string(command.id),
                        "title": .string(command.title),
                        "inputSchema": objectSchema,
                        "outputSchema": objectSchema
                    ])
                }),
                "menus": .array(menus.map { menu in
                    .object([
                        "location": .string(menu.location),
                        "command": .string(menu.command)
                    ])
                })
            ])
        ])
        return try PluginManifest(json: json, path: .root)
    }

    /// 未激活回退：菜单快照命令呈禁用态（pluginNotActivated）；
    /// 经快照命令 ID 调用宿主命令入口触发先激活后执行
    /// （假激活器次序断言）；二次调用只执行不重复激活。
    func testMainCommandFallbackDormantActivationViaMenuSnapshotCommand() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        let clock = VirtualClock()
        let catalog = PluginCatalog()
        let manifest = try t57MakeMenuManifest(
            pluginID: "com.example.alpha",
            commands: [("com.example.alpha.run", "运行")],
            menus: [("tools", "com.example.alpha.run")]
        )
        try catalog.register(manifest)
        let activator = T57FakeActivator(counter: counter)
        let store = PluginManagementStore(
            backend: InMemoryPluginManagementBackend(),
            clock: T57OperationClock(clock: clock)
        )
        _ = try store.save(records: [])
        let host = PluginPlatformHost(
            platformDirectory: storage.rootDirectoryURL
                .appendingPathComponent("platform", isDirectory: true),
            catalog: catalog,
            managementStore: store,
            dependencyResolver: DependencyResolver(catalog: catalog),
            packageVerifier: T57FakeVerifier(),
            verificationMode: .development,
            activator: activator,
            diagnostics: T57RecordingDiagnostics(),
            clock: T57VirtualPlatformClock(clock: clock)
        )

        // 快照侧：未激活命令禁用展示；调用须经宿主入口回退激活。
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: [manifest],
            reservedCommandIDs: [],
            activatedPluginIDs: []
        )
        let entry = try XCTUnwrap(snapshot.entries.first {
            $0.commandID.rawValue == "com.example.alpha.run"
        })
        XCTAssertFalse(entry.isEnabled)
        XCTAssertEqual(entry.invalidReason, .pluginNotActivated)
        let t57Awaited1 = await host.activatedPluginIDs()
        XCTAssertEqual(t57Awaited1, [])

        // 休眠调用：先激活后执行（次序断言），插件进入已激活集合。
        try await host.invokeCommand(commandID: entry.commandID)
        XCTAssertEqual(activator.events, [
            "activate:com.example.alpha",
            "execute:com.example.alpha:com.example.alpha.run"
        ], "主命令回退须先激活后执行")
        let activatedIDsAfterInvoke = await host.activatedPluginIDs()
        XCTAssertEqual(
            activatedIDsAfterInvoke.map(\.rawValue),
            ["com.example.alpha"]
        )

        // 二次调用：已激活只执行、不重复激活。
        try await host.invokeCommand(commandID: entry.commandID)
        XCTAssertEqual(activator.events, [
            "activate:com.example.alpha",
            "execute:com.example.alpha:com.example.alpha.run",
            "execute:com.example.alpha:com.example.alpha.run"
        ])

        _ = await host.shutdown(deadlineMilliseconds: 1_000)
        XCTAssertEqual(activator.events.last, "deactivate:com.example.alpha")
        storage.cleanup()
        assertNoLeaks(counter)
    }
}
