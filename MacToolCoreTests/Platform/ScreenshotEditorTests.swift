//
// ScreenshotEditorTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T49 截图编辑与图像导入接口单元测试（T49-01~04）：
// - 状态机非法转移、标注增删改与版本乐观锁、缩放校验；
// - 裁剪换算与隐藏保留、撤销重做边界与清栈、栈深上限；
// - 快照编解码往返与版本拒绝恢复；
// - 后台导入进度节流 / 取消回收 / 失败保会话、预计字节预检与口径不符；
// - 预览额度拒绝与既有预览保留、标注额度拒绝不驱逐当前会话；
// - 导出双格式密封、资源租约交接后消费者读取、会话关闭后租约存活；
// - 导出编解码失败 / 取消 / 资源额度不足时会话保持可编辑。
// 全部经假导入源 / 假缩略图 / 假编解码器与虚拟时钟、任务屏障驱动，
// 严禁真实 Task.sleep、真实图像编解码与真实文件导入；
// 每个测试结束断言资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试时钟与上下文替身

/// 虚拟期限句柄包装（OperationDeadlineHandle 适配）。
private struct EditorTestDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// T07 VirtualClock 到 OperationClock 的适配器（advance 驱动）。
private struct EditorTestClockAdapter: OperationClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        EditorTestDeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire))
    }
}

/// 静默事件替身。
private actor EditorTestEventsDouble: OperationEvents {
    func progress(_ event: ProgressEvent) async {}
    func append(_ text: String, to stream: StreamID) async throws {}
}

/// 静默能力替身。
private actor EditorTestCapabilityDouble: CapabilityClient {
    func request(
        definition: CapabilityDefinition,
        input: JSONValue,
        operation: any OperationContext
    ) async throws -> JSONValue {
        .object([:])
    }
}

/// 静默配置替身。
private actor EditorTestSettingsDouble: SettingsAccess {
    func snapshot(as route: SettingsRoute) async throws -> SettingsSnapshot {
        try SettingsSnapshot(route: route, revision: 1, values: .object([:]))
    }

    func update(
        expectedRevision: Int64, values: JSONValue, for route: SettingsRoute
    ) async throws -> Int64 {
        throw PluginError.invalidState("测试替身不支持配置写入")
    }
}

/// 静默资源替身（满足 OperationContext.resources 字段；导出走真实引擎）。
private actor EditorTestResourceDouble: ResourceAccess {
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
private final class EditorLeaseObserver: ResourceLeaseLifecycleObserver, @unchecked Sendable {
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

// MARK: - 假缝隙

/// 假导入源：按累计步进报告进度，可被任务屏障挂起（取消时确定性抛错），
/// 或注入结构化失败；返回配置好的帧描述与字节正文。
private final class EditorFakeImporter:
    ScreenshotEditorImportSource, @unchecked Sendable {
    private let lock = NSLock()
    private let barrier: TaskBarrier?
    private let barrierPhase: String
    private var responseData: Data = Data(repeating: 0xAB, count: 1000)
    private var responseDescriptor: ScreenshotFrameDescriptor?
    private var progressSteps: [Int64] = []
    private var failure: PluginError?
    private var callCountStorage = 0

    init(barrier: TaskBarrier? = nil, barrierPhase: String = "import-in-flight") {
        self.barrier = barrier
        self.barrierPhase = barrierPhase
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return callCountStorage
    }

    /// 配置返回帧（字节正文与描述可故意不一致以测口径校验）。
    func respond(
        data: Data,
        descriptor: ScreenshotFrameDescriptor,
        steps: [Int64] = []
    ) {
        lock.lock()
        responseData = data
        responseDescriptor = descriptor
        progressSteps = steps
        lock.unlock()
    }

    /// 注入（或清除）结构化失败。
    func fail(with error: PluginError?) {
        lock.lock()
        failure = error
        lock.unlock()
    }

    func importFrame(
        _ request: ScreenshotEditorImportRequest,
        progress: @escaping ScreenshotEditorImportProgressHandler
    ) async throws -> ScreenshotEditorImportedFrame {
        lock.lock()
        callCountStorage += 1
        let injected = failure
        let data = responseData
        let descriptor = responseDescriptor
        let steps = progressSteps
        lock.unlock()
        if let injected { throw injected }
        let total = Int64(data.count)
        for step in steps {
            if Task.isCancelled { throw CancellationError() }
            progress(try ScreenshotEditorImportProgress(
                bytesReceived: step, totalBytes: total))
        }
        if let barrier {
            try await barrier.arriveAndWait(at: barrierPhase)
        }
        if Task.isCancelled { throw CancellationError() }
        let frame = descriptor ?? ScreenshotFrameDescriptor(
            target: .display(id: "imported-1"),
            width: 800,
            height: 600,
            byteCount: total,
            contentDigest: "fake-imported-digest",
            capturedAtMilliseconds: 42)
        return ScreenshotEditorImportedFrame(descriptor: frame, data: data)
    }
}

/// 假缩略图生成器：返回配置好的预览信息，或注入结构化失败。
private final class EditorFakeThumbnail:
    ScreenshotEditorThumbnailGenerating, @unchecked Sendable {
    private let lock = NSLock()
    private var configured: ScreenshotEditorPreviewInfo?
    private var failure: PluginError?
    private var callCountStorage = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return callCountStorage
    }

    func respond(with preview: ScreenshotEditorPreviewInfo?) {
        lock.lock()
        configured = preview
        lock.unlock()
    }

    func fail(with error: PluginError?) {
        lock.lock()
        failure = error
        lock.unlock()
    }

    func makePreview(
        source: ScreenshotFrameDescriptor,
        maxPixelDimension: Int
    ) async throws -> ScreenshotEditorPreviewInfo {
        lock.lock()
        callCountStorage += 1
        let injected = failure
        let preview = configured
        lock.unlock()
        if let injected { throw injected }
        if Task.isCancelled { throw CancellationError() }
        if let preview { return preview }
        return try ScreenshotEditorPreviewInfo(
            width: 320, height: 180, byteCount: 4096,
            contentDigest: "fake-preview-digest")
    }
}

/// 假编解码器：记录全部编码输入，可被任务屏障挂起（取消确定性抛错），
/// 或注入结构化失败；返回配置好的字节与像素尺寸。
private final class EditorFakeCodec: ScreenshotEditorCodec, @unchecked Sendable {
    private let lock = NSLock()
    private let barrier: TaskBarrier?
    private let barrierPhase: String
    private var outputData = Data("fake-image-bytes".utf8)
    private var outputWidth = 400
    private var outputHeight = 300
    private var failure: PluginError?
    private var inputsStorage: [ScreenshotEditorCodecInput] = []

    init(barrier: TaskBarrier? = nil, barrierPhase: String = "export-in-flight") {
        self.barrier = barrier
        self.barrierPhase = barrierPhase
    }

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

    func fail(with error: PluginError?) {
        lock.lock()
        failure = error
        lock.unlock()
    }

    func encode(_ input: ScreenshotEditorCodecInput) async throws -> ScreenshotEditorCodecOutput {
        lock.lock()
        inputsStorage.append(input)
        let injected = failure
        let data = outputData
        let width = outputWidth
        let height = outputHeight
        lock.unlock()
        if let barrier {
            try await barrier.arriveAndWait(at: barrierPhase)
        }
        if Task.isCancelled { throw CancellationError() }
        if let injected { throw injected }
        return ScreenshotEditorCodecOutput(data: data, width: width, height: height)
    }
}

/// 进度收集器：记录转发给测试侧的累计字节序列（线程安全）。
private final class EditorProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var valuesStorage: [Int64] = []

    var values: [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return valuesStorage
    }

    func report(_ progress: ScreenshotEditorImportProgress) {
        lock.lock()
        valuesStorage.append(progress.bytesReceived)
        lock.unlock()
    }
}

// MARK: - 夹具

/// 资源引擎部件（导出测试用）：存储 + 租约追踪 + 双插件上下文。
private struct EditorEngineParts {
    let engine: KernelResourceAccess
    let store: ResourceObjectStore
    let counter: ResourceCounter
    // 追踪器对观察者为弱持有，必须由夹具强持有防签发通知无人接收。
    let leaseObserver: EditorLeaseObserver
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
                sessionID: try SessionID("session-editor"),
                generation: try GenerationID("gen-editor")),
            remainingBudgetMs: ProtocolDeadlines.commandMs,
            events: EditorTestEventsDouble(),
            capabilities: EditorTestCapabilityDouble(),
            resources: EditorTestResourceDouble(),
            settings: EditorTestSettingsDouble())
    }
}

/// 编辑夹具：虚拟时钟、假缝隙、协调器与计数器（+ 可选资源引擎）。
private struct EditorTestFixture {
    let clock: VirtualClock
    let importer: EditorFakeImporter
    let thumbnail: EditorFakeThumbnail
    let codec: EditorFakeCodec
    let coordinator: ScreenshotEditorCoordinator
    let counter: ResourceCounter
    let engineParts: EditorEngineParts?
}

// MARK: - 测试主体

final class ScreenshotEditorTests: XCTestCase {
    // MARK: 夹具与辅助

    private func makeLimits(
        maxSessionBytes: Int64 = 1_048_576,
        maxPreviewBytes: Int64 = 100_000,
        maxHistoryDepth: Int = 100,
        throttle: Int64 = 262_144
    ) throws -> ScreenshotEditorLimits {
        try ScreenshotEditorLimits(
            maxSessionBytes: maxSessionBytes,
            maxPreviewBytes: maxPreviewBytes,
            maxHistoryDepth: maxHistoryDepth,
            importProgressThrottleBytes: throttle)
    }

    private func makeEngineParts(maxObjectBytes: Int64 = 64 * 1024 * 1024) throws -> EditorEngineParts {
        let clock = VirtualClock(startingAtMilliseconds: 1_000)
        let counter = ResourceCounter()
        let store = ResourceObjectStore(
            limits: try ResourceObjectLimits(
                maxObjectBytes: maxObjectBytes,
                maxPluginBytes: 256 * 1024 * 1024,
                maxGlobalBytes: 1024 * 1024 * 1024,
                memoryWorkingSetBytes: 8 * 1024 * 1024))
        let leaseObserver = EditorLeaseObserver(counter: counter)
        let tracker = ResourceLeaseTracker(
            clock: EditorTestClockAdapter(clock: clock),
            observer: leaseObserver,
            onLastReferenceRelease: { [store] resourceID in
                await store.destroy(resourceID: resourceID)
            })
        let engine = KernelResourceAccess(store: store, tracker: tracker)
        return EditorEngineParts(
            engine: engine,
            store: store,
            counter: counter,
            leaseObserver: leaseObserver,
            pluginA: try PluginID("com.example.editor-a"),
            pluginB: try PluginID("com.example.editor-b"))
    }

    private func makeFixture(
        limits: ScreenshotEditorLimits? = nil,
        engineParts: EditorEngineParts? = nil
    ) throws -> EditorTestFixture {
        let clock = VirtualClock()
        let importer = EditorFakeImporter()
        let thumbnail = EditorFakeThumbnail()
        let codec = EditorFakeCodec()
        let coordinator = ScreenshotEditorCoordinator(
            clock: EditorTestClockAdapter(clock: clock),
            importSource: importer,
            thumbnailGenerator: thumbnail,
            codec: codec,
            resourceEngine: engineParts?.engine,
            ownerPluginID: engineParts?.pluginA,
            limits: try limits ?? makeLimits())
        return EditorTestFixture(
            clock: clock,
            importer: importer,
            thumbnail: thumbnail,
            codec: codec,
            coordinator: coordinator,
            counter: engineParts?.counter ?? ResourceCounter(),
            engineParts: engineParts)
    }

    private func makeFrame(
        byteCount: Int64 = 4096,
        width: Int = 800,
        height: Int = 600,
        digest: String = "fake-frame-digest"
    ) -> ScreenshotFrameDescriptor {
        ScreenshotFrameDescriptor(
            target: .display(id: "display-1"),
            width: width,
            height: height,
            byteCount: byteCount,
            contentDigest: digest,
            capturedAtMilliseconds: 100)
    }

    private func textElement(
        _ id: String, _ x: Double, _ y: Double, _ text: String = "标注"
    ) throws -> ScreenshotEditorElement {
        try ScreenshotEditorElement(
            id: try ScreenshotEditorElementID(id),
            kind: .text(
                anchor: try ScreenshotEditorNormalizedPoint(x: x, y: y), text: text))
    }

    private func rectElement(
        _ id: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double
    ) throws -> ScreenshotEditorElement {
        try ScreenshotEditorElement(
            id: try ScreenshotEditorElementID(id),
            kind: .rectangle(rect: try ScreenshotEditorNormalizedRect(
                x: x, y: y, width: w, height: h)))
    }

    private func arrowElement(
        _ id: String, _ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double
    ) throws -> ScreenshotEditorElement {
        try ScreenshotEditorElement(
            id: try ScreenshotEditorElementID(id),
            kind: .arrow(
                from: try ScreenshotEditorNormalizedPoint(x: x1, y: y1),
                to: try ScreenshotEditorNormalizedPoint(x: x2, y: y2)))
    }

    /// 断言异步操作抛出指定类别（与可选重试口径）的 PluginError。
    private func assertPluginError<T>(
        kind: PlatformErrorKind,
        retry expectedRetry: RetryAdvice? = nil,
        _ operation: () async throws -> T
    ) async {
        do {
            _ = try await operation()
            XCTFail("预期抛出 \(kind.rawValue)，操作却成功")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, kind)
            if let expectedRetry {
                XCTAssertEqual(error.retry, expectedRetry)
            }
        } catch {
            XCTFail("预期 PluginError(\(kind.rawValue))，实际 \(error)")
        }
    }

    /// 断言同步操作抛出 invalidState 的 PluginError。
    private func assertThrowsInvalidState(
        _ operation: () throws -> Void,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            try operation()
            XCTFail("预期抛出 invalidState，操作却成功", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState, "\(error)", file: file, line: line)
        } catch {
            XCTFail("预期 PluginError(invalidState)，实际 \(error)", file: file, line: line)
        }
    }

    // MARK: T49-01 状态机与命令面

    func testStateMachineIllegalTransitionsRejected() async throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator

        // 建会为 idle v0；idle 上一切编辑类命令结构化拒绝。
        var record = await coordinator.createSession()
        XCTAssertEqual(record.status, .idle)
        XCTAssertEqual(record.version, 0)
        XCTAssertNil(record.sourceFrame)

        let element = try textElement("el-1", 0.5, 0.5)
        await assertPluginError(kind: .invalidState) {
            try await coordinator.addElement(
                sessionID: record.sessionID, expectedVersion: 0, element: element)
        }
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.snapshot(sessionID: record.sessionID)
        }
        await assertPluginError(kind: .invalidState) {
            try await coordinator.generatePreview(sessionID: record.sessionID)
        }
        let idleRequest = try ScreenshotEditorImportRequest(sourceIdentifier: "src-1")
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.importFrame(
                sessionID: record.sessionID, expectedVersion: 0, request: idleRequest)
        }

        // 错误的期望版本开始编辑：乐观锁拒绝（revisionConflict）。
        await assertPluginError(kind: .revisionConflict) {
            try await coordinator.beginEditing(
                sessionID: record.sessionID, expectedVersion: 5, frame: makeFrame())
        }
        XCTAssertEqual(fixture.importer.callCount, 0, "拒绝路径不得触达导入源")

        // 正常开始编辑后再次开始非法。
        record = try await coordinator.beginEditing(
            sessionID: record.sessionID, expectedVersion: 0, frame: makeFrame())
        XCTAssertEqual(record.status, .editing)
        XCTAssertEqual(record.version, 1)
        await assertPluginError(kind: .invalidState) {
            try await coordinator.beginEditing(
                sessionID: record.sessionID, expectedVersion: 1, frame: makeFrame())
        }

        // 关闭后编辑类命令一律拒绝；重复关闭幂等返回同一记录。
        record = try await coordinator.closeSession(
            sessionID: record.sessionID, expectedVersion: 1)
        XCTAssertEqual(record.status, .closed)
        XCTAssertEqual(record.version, 1, "关闭不递增版本（无内容变更）")
        let closedAgain = try await coordinator.closeSession(
            sessionID: record.sessionID, expectedVersion: 999)
        XCTAssertEqual(closedAgain, record, "重复关闭幂等（不校验版本、不递增）")
        await assertPluginError(kind: .invalidState) {
            try await coordinator.addElement(
                sessionID: record.sessionID, expectedVersion: 1, element: element)
        }
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.undo(sessionID: record.sessionID, expectedVersion: 1)
        }

        // 未知会话一切操作结构化拒绝。
        let unknownID = try SessionID("editor-never-issued")
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.sessionRecord(unknownID)
        }
        await assertPluginError(kind: .invalidState) {
            try await coordinator.addElement(
                sessionID: unknownID, expectedVersion: 0, element: element)
        }
        await assertPluginError(kind: .invalidState) {
            try await coordinator.closeSession(sessionID: unknownID, expectedVersion: 0)
        }
        assertNoLeaks(fixture.counter)
    }

    func testStartAddMoveDeleteAndOptimisticLock() async throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        var record = try await coordinator.startSession(frame: makeFrame())
        XCTAssertEqual(record.status, .editing)
        XCTAssertEqual(record.version, 1)
        XCTAssertEqual(record.sourceFrame?.byteCount, 4096)
        XCTAssertEqual(record.zoomScale, 1)

        // 三类标注依次加入，版本逐次递增。
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try textElement("txt-1", 0.25, 0.25, "说明"))
        XCTAssertEqual(record.version, 2)
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try rectElement("rect-1", 0.25, 0.25, 0.25, 0.25))
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try arrowElement("arr-1", 0.125, 0.125, 0.5, 0.5))
        XCTAssertEqual(record.version, 4)
        XCTAssertEqual(record.elements.map(\.id.rawValue), ["txt-1", "rect-1", "arr-1"])

        // 重复标识拒绝且版本不变。
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.addElement(
                sessionID: record.sessionID, expectedVersion: record.version,
                element: try textElement("txt-1", 0.5, 0.5))
        }
        let recordV4 = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(recordV4.version, 4)

        // 陈旧版本更新结构化拒绝（乐观锁），状态不变。
        await assertPluginError(kind: .revisionConflict) {
            _ = try await coordinator.addElement(
                sessionID: record.sessionID, expectedVersion: 1,
                element: try textElement("txt-2", 0.5, 0.5))
        }
        await assertPluginError(kind: .revisionConflict) {
            _ = try await coordinator.removeElement(
                sessionID: record.sessionID, expectedVersion: 99,
                elementID: try ScreenshotEditorElementID("txt-1"))
        }
        XCTAssertEqual(record.elements.count, 3)

        // 移动：矩形右移 0.125 到位；越界移动拒绝且坐标不变。
        record = try await coordinator.moveElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            elementID: try ScreenshotEditorElementID("rect-1"),
            translation: try ScreenshotEditorNormalizedDelta(dx: 0.125, dy: 0))
        XCTAssertEqual(record.version, 5)
        guard let movedElement = record.element(try ScreenshotEditorElementID("rect-1")),
            case .rectangle(let movedRect) = movedElement.kind else {
            XCTFail("rect-1 应为矩形元素")
            return
        }
        XCTAssertEqual(movedRect.x, 0.375)
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.moveElement(
                sessionID: record.sessionID, expectedVersion: record.version,
                elementID: try ScreenshotEditorElementID("rect-1"),
                translation: try ScreenshotEditorNormalizedDelta(dx: 0.75, dy: 0))
        }
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.moveElement(
                sessionID: record.sessionID, expectedVersion: record.version,
                elementID: try ScreenshotEditorElementID("missing"),
                translation: try ScreenshotEditorNormalizedDelta(dx: 0, dy: 0))
        }
        let recordV5 = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(recordV5.version, 5)

        // 删除与删除未知元素。
        record = try await coordinator.removeElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            elementID: try ScreenshotEditorElementID("arr-1"))
        XCTAssertEqual(record.elements.map(\.id.rawValue), ["txt-1", "rect-1"])
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.removeElement(
                sessionID: record.sessionID, expectedVersion: record.version,
                elementID: try ScreenshotEditorElementID("arr-1"))
        }
        _ = try await coordinator.closeSession(
            sessionID: record.sessionID, expectedVersion: record.version)
        assertNoLeaks(fixture.counter)
    }

    func testZoomScaleValidationAndVersioning() async throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        var record = try await coordinator.startSession(frame: makeFrame())

        record = try await coordinator.setZoomScale(
            sessionID: record.sessionID, expectedVersion: record.version, scale: 2)
        XCTAssertEqual(record.zoomScale, 2)
        XCTAssertEqual(record.version, 2)

        for badScale in [0.0, -1.0, 0.05, 8.5, Double.nan, Double.infinity] {
            await assertPluginError(kind: .invalidState) {
                _ = try await coordinator.setZoomScale(
                    sessionID: record.sessionID, expectedVersion: record.version,
                    scale: badScale)
            }
        }
        await assertPluginError(kind: .revisionConflict) {
            _ = try await coordinator.setZoomScale(
                sessionID: record.sessionID, expectedVersion: 0, scale: 1.5)
        }
        let recordZoom = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(recordZoom.zoomScale, 2)
        _ = try await coordinator.closeSession(
            sessionID: record.sessionID, expectedVersion: record.version)
        assertNoLeaks(fixture.counter)
    }

    // MARK: T49-02 裁剪投影、撤销重做与快照

    func testCropProjectionHiddenRetentionAndInvalidRects() async throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        var record = try await coordinator.startSession(frame: makeFrame())
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try rectElement("in", 0.5, 0.5, 0.25, 0.25))
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try rectElement("partial", 0.125, 0.375, 0.25, 0.25))
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try textElement("out", 0.125, 0.125))

        // 无裁剪时视口全幅、投影即原值。
        XCTAssertEqual(record.viewportRect, .full)
        XCTAssertTrue(record.isElementVisible(try ScreenshotEditorElementID("out")))

        let crop = try ScreenshotEditorNormalizedRect(
            x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        record = try await coordinator.setCrop(
            sessionID: record.sessionID, expectedVersion: record.version, crop: crop)
        XCTAssertEqual(record.viewportRect, crop)
        XCTAssertEqual(record.crop, crop)

        // 内部元素：(0.5,0.5,0.25,0.25) → 视口相对 (0.5,0.5,0.5,0.5)。
        let projectedIn = record.projectedElement(try ScreenshotEditorElementID("in"))
        guard let projectedIn, case .rectangle(let rectIn) = projectedIn.kind else {
            XCTFail("in 应投影为矩形，实际 \(String(describing: projectedIn))")
            return
        }
        XCTAssertEqual(rectIn, try ScreenshotEditorViewportRect(
            x: 0.5, y: 0.5, width: 0.5, height: 0.5))

        // 部分重叠元素：交集 (0.25,0.375,0.125,0.25) → (0, 0.25, 0.25, 0.5)。
        let projectedPartial = record.projectedElement(
            try ScreenshotEditorElementID("partial"))
        guard let projectedPartial, case .rectangle(let rectPartial) = projectedPartial.kind else {
            XCTFail("partial 应投影为矩形，实际 \(String(describing: projectedPartial))")
            return
        }
        XCTAssertEqual(rectPartial, try ScreenshotEditorViewportRect(
            x: 0, y: 0.25, width: 0.25, height: 0.5))

        // 完全在外元素：投影为空、不可见，但元素本体与快照序列化保留。
        XCTAssertNil(record.projectedElement(try ScreenshotEditorElementID("out")))
        XCTAssertFalse(record.isElementVisible(try ScreenshotEditorElementID("out")))
        XCTAssertTrue(record.isElementVisible(try ScreenshotEditorElementID("in")))
        XCTAssertEqual(record.elements.count, 3, "隐藏元素保留于记录列表")
        let snapshot = try await coordinator.snapshot(sessionID: record.sessionID)
        XCTAssertEqual(snapshot.elements.count, 3, "隐藏元素保留于快照序列化")
        XCTAssertEqual(snapshot.crop, crop)

        // 清除裁剪恢复全幅投影。
        record = try await coordinator.clearCrop(
            sessionID: record.sessionID, expectedVersion: record.version)
        XCTAssertNil(record.crop)
        XCTAssertTrue(record.isElementVisible(try ScreenshotEditorElementID("out")))

        // 非法裁剪值在构造层拒绝（空/非有限/越界/面积非正）。
        assertThrowsInvalidState {
            _ = try ScreenshotEditorNormalizedRect(x: 0.5, y: 0, width: 0.6, height: 0.5)
        }
        assertThrowsInvalidState {
            _ = try ScreenshotEditorNormalizedRect(x: 0.25, y: 0.25, width: 0, height: 0.5)
        }
        assertThrowsInvalidState {
            _ = try ScreenshotEditorNormalizedRect(x: -0.25, y: 0.25, width: 0.5, height: 0.5)
        }
        assertThrowsInvalidState {
            _ = try ScreenshotEditorNormalizedPoint(x: Double.nan, y: 0.5)
        }
        assertThrowsInvalidState {
            _ = try ScreenshotEditorNormalizedPoint(x: 1.5, y: 0.5)
        }
        assertThrowsInvalidState {
            _ = try ScreenshotEditorNormalizedDelta(dx: 2, dy: 0)
        }
        _ = try await coordinator.closeSession(
            sessionID: record.sessionID, expectedVersion: record.version)
        assertNoLeaks(fixture.counter)
    }

    func testUndoRedoBoundariesRedoClearAndMonotonicVersions() async throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        var record = try await coordinator.startSession(frame: makeFrame())
        var observedVersions: [Int64] = [record.version]

        // 空栈撤销/重做结构化拒绝且版本不变。
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.undo(
                sessionID: record.sessionID, expectedVersion: record.version)
        }
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.redo(
                sessionID: record.sessionID, expectedVersion: record.version)
        }
        let recordV1 = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(recordV1.version, 1)

        // 一串变更：加 A、加 B、缩放、裁剪。
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try textElement("a", 0.25, 0.25))
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try textElement("b", 0.5, 0.5))
        record = try await coordinator.setZoomScale(
            sessionID: record.sessionID, expectedVersion: record.version, scale: 2)
        record = try await coordinator.setCrop(
            sessionID: record.sessionID, expectedVersion: record.version,
            crop: try ScreenshotEditorNormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        observedVersions.append(record.version)

        // 陈旧版本撤销拒绝（revisionConflict 先于栈检查）。
        await assertPluginError(kind: .revisionConflict) {
            _ = try await coordinator.undo(sessionID: record.sessionID, expectedVersion: 1)
        }

        // 四步撤销逐项还原内容快照口径。
        record = try await coordinator.undo(
            sessionID: record.sessionID, expectedVersion: record.version)
        XCTAssertNil(record.crop)
        XCTAssertEqual(record.zoomScale, 2)
        record = try await coordinator.undo(
            sessionID: record.sessionID, expectedVersion: record.version)
        XCTAssertEqual(record.zoomScale, 1)
        XCTAssertEqual(record.elements.map(\.id.rawValue), ["a", "b"])
        record = try await coordinator.undo(
            sessionID: record.sessionID, expectedVersion: record.version)
        XCTAssertEqual(record.elements.map(\.id.rawValue), ["a"])
        observedVersions.append(record.version)

        // 两步重做恢复。
        record = try await coordinator.redo(
            sessionID: record.sessionID, expectedVersion: record.version)
        XCTAssertEqual(record.elements.map(\.id.rawValue), ["a", "b"])
        record = try await coordinator.redo(
            sessionID: record.sessionID, expectedVersion: record.version)
        XCTAssertEqual(record.zoomScale, 2)

        // 新变更清空重做栈（原裁剪一步不可再重做）。
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try textElement("c", 0.75, 0.75))
        observedVersions.append(record.version)
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.redo(
                sessionID: record.sessionID, expectedVersion: record.version)
        }

        // 版本全程严格单调递增。
        for (previous, next) in zip(observedVersions, observedVersions.dropFirst()) {
            XCTAssertLessThan(previous, next)
        }
        let finalRecord = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(finalRecord.version, record.version)
        _ = try await coordinator.closeSession(
            sessionID: record.sessionID, expectedVersion: record.version)
        assertNoLeaks(fixture.counter)
    }

    func testUndoStackDepthCapDropsOldest() async throws {
        let limits = try makeLimits(maxHistoryDepth: 3)
        let fixture = try makeFixture(limits: limits)
        let coordinator = fixture.coordinator
        var record = try await coordinator.startSession(frame: makeFrame())
        for index in 1...5 {
            record = try await coordinator.addElement(
                sessionID: record.sessionID, expectedVersion: record.version,
                element: try textElement("e\(index)", 0.25, 0.25))
        }
        XCTAssertEqual(record.elements.count, 5)
        // 栈深上限 3：仅最近三次变更可撤销（回到 [e1,e2]）。
        for _ in 0..<3 {
            record = try await coordinator.undo(
                sessionID: record.sessionID, expectedVersion: record.version)
        }
        XCTAssertEqual(record.elements.map(\.id.rawValue), ["e1", "e2"])
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.undo(
                sessionID: record.sessionID, expectedVersion: record.version)
        }
        _ = try await coordinator.closeSession(
            sessionID: record.sessionID, expectedVersion: record.version)
        assertNoLeaks(fixture.counter)
    }

    func testSnapshotRoundTripRestoreAndVersionGuards() async throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        var record = try await coordinator.startSession(frame: makeFrame())
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try rectElement("r1", 0.25, 0.25, 0.5, 0.25))
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try textElement("t1", 0.5, 0.75, "快照文本"))
        let crop = try ScreenshotEditorNormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        record = try await coordinator.setCrop(
            sessionID: record.sessionID, expectedVersion: record.version, crop: crop)
        record = try await coordinator.setZoomScale(
            sessionID: record.sessionID, expectedVersion: record.version, scale: 1.5)

        // 编解码往返全等。
        let snapshot = try await coordinator.snapshot(sessionID: record.sessionID)
        let data = try snapshot.encodedData()
        let decoded = try ScreenshotEditorSessionSnapshot.decoded(from: data)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.formatVersion, ScreenshotEditorSessionSnapshot.currentFormatVersion)
        XCTAssertEqual(decoded.sessionVersion, record.version)

        // 正确期望版本恢复成功：内容全等（标识新签发、预览为空、历史为空）。
        let restored = try await coordinator.restoreSnapshot(
            decoded, expectedVersion: decoded.sessionVersion)
        XCTAssertEqual(restored.status, .editing)
        XCTAssertNotEqual(restored.sessionID, record.sessionID)
        XCTAssertEqual(restored.version, snapshot.sessionVersion)
        XCTAssertEqual(restored.elements, snapshot.elements)
        XCTAssertEqual(restored.crop, crop)
        XCTAssertEqual(restored.zoomScale, 1.5)
        XCTAssertEqual(restored.sourceFrame, record.sourceFrame)
        XCTAssertNil(restored.preview)
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.undo(
                sessionID: restored.sessionID, expectedVersion: restored.version)
        }

        // 期望版本与快照版本不一致：拒绝恢复。
        await assertPluginError(kind: .revisionConflict) {
            _ = try await coordinator.restoreSnapshot(
                decoded, expectedVersion: decoded.sessionVersion + 1)
        }

        // 篡改格式版本：解码可得、恢复拒绝。
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["formatVersion"] = 2
        let tamperedData = try JSONSerialization.data(withJSONObject: object)
        let tampered = try ScreenshotEditorSessionSnapshot.decoded(from: tamperedData)
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.restoreSnapshot(
                tampered, expectedVersion: tampered.sessionVersion)
        }

        // 非法字节解码结构化拒绝。
        assertThrowsInvalidState {
            _ = try ScreenshotEditorSessionSnapshot.decoded(from: Data("not-json".utf8))
        }

        _ = try await coordinator.closeSession(
            sessionID: record.sessionID, expectedVersion: record.version)
        _ = try await coordinator.closeSession(
            sessionID: restored.sessionID, expectedVersion: restored.version)
        assertNoLeaks(fixture.counter)
    }

    // MARK: T49-03 后台导入、预览与内存额度

    func testImportSuccessThrottleSourceSwapAndUndo() async throws {
        let limits = try makeLimits(throttle: 300)
        let fixture = try makeFixture(limits: limits)
        let coordinator = fixture.coordinator
        var record = try await coordinator.startSession(frame: makeFrame())
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try textElement("keep", 0.5, 0.5))
        // 先生成预览（导入成功后须随源帧失效）。
        record = try await coordinator.generatePreview(sessionID: record.sessionID)
        XCTAssertNotNil(record.preview)

        let importedData = Data(repeating: 0xCD, count: 1000)
        let importedDescriptor = ScreenshotFrameDescriptor(
            target: .display(id: "imported-1"),
            width: 800, height: 600, byteCount: 1000,
            contentDigest: "imported-digest", capturedAtMilliseconds: 42)
        fixture.importer.respond(
            data: importedData,
            descriptor: importedDescriptor,
            steps: [100, 200, 300, 400, 500, 600, 700, 800, 900, 1000])
        let collector = EditorProgressCollector()
        let request = try ScreenshotEditorImportRequest(
            sourceIdentifier: "imported-1", expectedByteCount: 1000)
        let versionBefore = record.version
        let outcome = try await coordinator.importFrame(
            sessionID: record.sessionID, expectedVersion: record.version,
            request: request,
            progress: { collector.report($0) })

        XCTAssertEqual(outcome.receivedProgressCount, 10)
        XCTAssertEqual(outcome.forwardedProgressCount, 4, "节流环 300 → 转发 100/400/700/1000")
        XCTAssertEqual(collector.values, [100, 400, 700, 1000])
        XCTAssertEqual(outcome.importedByteCount, 1000)
        XCTAssertEqual(outcome.session.sourceFrame, importedDescriptor)
        XCTAssertEqual(outcome.session.version, versionBefore + 1)
        XCTAssertEqual(outcome.session.elements.map(\.id.rawValue), ["keep"],
                       "归一化元素保留（不随源帧更换丢失）")
        XCTAssertNil(outcome.session.preview, "旧预览随源帧失效")
        XCTAssertEqual(fixture.importer.callCount, 1)

        // 导入入撤销栈：撤销恢复原源帧。
        var restored = try await coordinator.undo(
            sessionID: outcome.session.sessionID,
            expectedVersion: outcome.session.version)
        XCTAssertEqual(restored.sourceFrame, record.sourceFrame)
        restored = try await coordinator.redo(
            sessionID: restored.sessionID, expectedVersion: restored.version)
        XCTAssertEqual(restored.sourceFrame, importedDescriptor)

        _ = try await coordinator.closeSession(
            sessionID: restored.sessionID, expectedVersion: restored.version)
        assertNoLeaks(fixture.counter)
    }

    func testImportCancelRecyclesQuotaAndPreservesSession() async throws {
        // 门控夹具：导入源在报告 400 字节后挂起于屏障，等待测试编排。
        let barrier = TaskBarrier(name: "editor-import")
        let clock = VirtualClock()
        let importer = EditorFakeImporter(barrier: barrier)
        let coordinator = ScreenshotEditorCoordinator(
            clock: EditorTestClockAdapter(clock: clock),
            importSource: importer,
            thumbnailGenerator: EditorFakeThumbnail(),
            codec: EditorFakeCodec(),
            limits: try makeLimits())
        let counter = ResourceCounter()

        var record = try await coordinator.startSession(frame: makeFrame())
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try textElement("base", 0.25, 0.25))
        let baselineUsage = record.memoryUsageBytes

        let importedData = Data(repeating: 0xEF, count: 1000)
        importer.respond(
            data: importedData,
            descriptor: ScreenshotFrameDescriptor(
                target: .display(id: "gated-1"),
                width: 800, height: 600, byteCount: 1000,
                contentDigest: "gated-digest", capturedAtMilliseconds: 7),
            steps: [400])
        let request = try ScreenshotEditorImportRequest(
            sourceIdentifier: "gated-1", expectedByteCount: 1000)
        let sessionID = record.sessionID
        let importTask = Task {
            try await coordinator.importFrame(
                sessionID: sessionID, expectedVersion: record.version,
                request: request, progress: { _ in })
        }
        try await barrier.waitForArrivals(1, at: "import-in-flight")

        // 在途字节计入额度；旧会话在导入中保持可用（乐观版本仍以旧值生效，
        // 因导入提交尚未发生）。
        let usageDuring = try await coordinator.memoryUsageBytes(sessionID: sessionID)
        XCTAssertEqual(usageDuring, baselineUsage + 400)
        let interim = try await coordinator.addElement(
            sessionID: sessionID, expectedVersion: record.version,
            element: try textElement("interim", 0.5, 0.5))

        // 并发第二次导入被拒绝（已有导入进行中）。
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.importFrame(
                sessionID: sessionID, expectedVersion: interim.version,
                request: request, progress: { _ in })
        }

        importTask.cancel()
        switch await importTask.result {
        case .success:
            XCTFail("导入取消必须抛出")
        case .failure(let error):
            XCTAssertEqual((error as? PluginError)?.kind, .cancelled)
        }

        // 取消后额度即时回收至已提交口径；源帧未被污染； interim 变更保留。
        let usageAfter = try await coordinator.memoryUsageBytes(sessionID: sessionID)
        XCTAssertEqual(usageAfter, interim.memoryUsageBytes)
        let recordNow = try await coordinator.sessionRecord(sessionID)
        XCTAssertEqual(recordNow.sourceFrame, record.sourceFrame)
        XCTAssertEqual(recordNow.elements.map(\.id.rawValue), ["base", "interim"])
        XCTAssertEqual(recordNow.status, .editing)

        // 屏障放行后可再导入（在途盒已回收）。
        barrier.release(phase: "import-in-flight")
        importer.respond(
            data: importedData,
            descriptor: ScreenshotFrameDescriptor(
                target: .display(id: "gated-1"),
                width: 800, height: 600, byteCount: 1000,
                contentDigest: "gated-digest", capturedAtMilliseconds: 7),
            steps: [1000])
        let retryRequest = try ScreenshotEditorImportRequest(
            sourceIdentifier: "gated-1", expectedByteCount: 1000)
        let outcome = try await coordinator.importFrame(
            sessionID: sessionID, expectedVersion: interim.version,
            request: retryRequest, progress: { _ in })
        XCTAssertEqual(outcome.importedByteCount, 1000)

        _ = try await coordinator.closeSession(
            sessionID: sessionID, expectedVersion: outcome.session.version)
        XCTAssertEqual(importer.callCount, 2, "并发拒绝不计入源调用")
        assertNoLeaks(counter)
    }

    func testImportFailurePreservesSession() async throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        var record = try await coordinator.startSession(frame: makeFrame())
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try textElement("stable", 0.5, 0.5))
        let usageBefore = record.memoryUsageBytes

        fixture.importer.fail(with: PluginError.dependencyUnavailable("fake import down"))
        let request = try ScreenshotEditorImportRequest(
            sourceIdentifier: "broken-1", expectedByteCount: 1000)
        await assertPluginError(kind: .dependencyUnavailable) {
            _ = try await coordinator.importFrame(
                sessionID: record.sessionID, expectedVersion: record.version,
                request: request)
        }
        let after = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(after, record, "导入失败后会话逐项不变")
        let usageAfter = try await coordinator.memoryUsageBytes(sessionID: record.sessionID)
        XCTAssertEqual(usageAfter, usageBefore)
        assertNoLeaks(fixture.counter)
    }

    func testImportQuotaPrecheckMismatchAndOverflowRejected() async throws {
        let limits = try makeLimits(maxSessionBytes: 2048)
        let fixture = try makeFixture(limits: limits)
        let coordinator = fixture.coordinator
        let record = try await coordinator.startSession(
            frame: makeFrame(byteCount: 1000))

        // 预计字节预检：源未被触达即拒绝。
        let oversizedRequest = try ScreenshotEditorImportRequest(
            sourceIdentifier: "big-1", expectedByteCount: 2000)
        await assertPluginError(kind: .quotaExceeded) {
            _ = try await coordinator.importFrame(
                sessionID: record.sessionID, expectedVersion: record.version,
                request: oversizedRequest)
        }
        XCTAssertEqual(fixture.importer.callCount, 0, "预检拒绝不得触达导入源")

        // 无预计口径的实际溢出：取入后额度复核拒绝，会话源帧不变。
        fixture.importer.respond(
            data: Data(repeating: 0x11, count: 3000),
            descriptor: ScreenshotFrameDescriptor(
                target: .display(id: "big-2"),
                width: 800, height: 600, byteCount: 3000,
                contentDigest: "big-digest", capturedAtMilliseconds: 1),
            steps: [3000])
        let plainRequest = try ScreenshotEditorImportRequest(sourceIdentifier: "big-2")
        await assertPluginError(kind: .quotaExceeded) {
            _ = try await coordinator.importFrame(
                sessionID: record.sessionID, expectedVersion: record.version,
                request: plainRequest)
        }
        let recordSource = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(recordSource.sourceFrame, record.sourceFrame)

        // 字节正文与描述口径不一致：结构化拒绝，会话不变。
        fixture.importer.respond(
            data: Data(repeating: 0x22, count: 500),
            descriptor: ScreenshotFrameDescriptor(
                target: .display(id: "mismatch-1"),
                width: 800, height: 600, byteCount: 1000,
                contentDigest: "mismatch-digest", capturedAtMilliseconds: 2),
            steps: [])
        let mismatchRequest = try ScreenshotEditorImportRequest(
            sourceIdentifier: "mismatch-1")
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.importFrame(
                sessionID: record.sessionID, expectedVersion: record.version,
                request: mismatchRequest)
        }
        let recordFull = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(recordFull, record)
        assertNoLeaks(fixture.counter)
    }

    func testPreviewQuotaRetentionAndFailureRetention() async throws {
        let limits = try makeLimits(
            maxSessionBytes: 1_048_576, maxPreviewBytes: 5000)
        let fixture = try makeFixture(limits: limits)
        let coordinator = fixture.coordinator
        let record = try await coordinator.startSession(frame: makeFrame())

        // 首次生成成功（默认假预览 4096 字节 ≤ 上限 5000）。
        var current = try await coordinator.generatePreview(sessionID: record.sessionID)
        XCTAssertEqual(current.preview?.byteCount, 4096)
        XCTAssertEqual(current.version, record.version, "预览生成不递增版本")
        XCTAssertEqual(fixture.thumbnail.callCount, 1)

        // 超预览字节上限：拒绝且保留既有预览。
        fixture.thumbnail.respond(with: try ScreenshotEditorPreviewInfo(
            width: 320, height: 180, byteCount: 6000,
            contentDigest: "oversized-preview"))
        await assertPluginError(kind: .quotaExceeded) {
            _ = try await coordinator.generatePreview(sessionID: record.sessionID)
        }
        current = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(current.preview?.byteCount, 4096, "既有预览保留")

        // 生成器失败：类别透传且预览保留。
        fixture.thumbnail.fail(
            with: PluginError.dependencyUnavailable("fake thumbnail down"))
        await assertPluginError(kind: .dependencyUnavailable) {
            _ = try await coordinator.generatePreview(sessionID: record.sessionID)
        }
        current = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(current.preview?.byteCount, 4096)

        // 尺寸超过声明上限：结构化拒绝且预览保留。
        fixture.thumbnail.fail(with: nil)
        fixture.thumbnail.respond(with: try ScreenshotEditorPreviewInfo(
            width: 3000, height: 180, byteCount: 100,
            contentDigest: "oversized-dims"))
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.generatePreview(
                sessionID: record.sessionID, maxPixelDimension: 2048)
        }
        current = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(current.preview?.byteCount, 4096)

        // 非法最长边口径拒绝（不触达生成器）。
        let callsBefore = fixture.thumbnail.callCount
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.generatePreview(
                sessionID: record.sessionID, maxPixelDimension: 0)
        }
        XCTAssertEqual(fixture.thumbnail.callCount, callsBefore)
        assertNoLeaks(fixture.counter)
    }

    func testAnnotationQuotaRejectedPreservesSession() async throws {
        let limits = try makeLimits(maxSessionBytes: 1100)
        let fixture = try makeFixture(limits: limits)
        let coordinator = fixture.coordinator
        let record = try await coordinator.startSession(
            frame: makeFrame(byteCount: 1000))
        // 512 码点文本序列化远超 100 字节余量 → quotaExceeded 且不驱逐现会话。
        let longText = String(repeating: "注", count: 512)
        await assertPluginError(kind: .quotaExceeded) {
            _ = try await coordinator.addElement(
                sessionID: record.sessionID, expectedVersion: record.version,
                element: try textElement("heavy", 0.5, 0.5, longText))
        }
        let after = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(after, record, "超限拒绝后会话逐项不变（含源帧）")
        assertNoLeaks(fixture.counter)
    }

    // MARK: 无缝隙装配的诚实拒绝

    func testMissingSeamsRejectHonestly() async throws {
        let clock = VirtualClock()
        let coordinator = ScreenshotEditorCoordinator(
            clock: EditorTestClockAdapter(clock: clock),
            limits: try makeLimits())
        let record = try await coordinator.startSession(frame: makeFrame())
        let counter = ResourceCounter()

        let request = try ScreenshotEditorImportRequest(sourceIdentifier: "src-1")
        await assertPluginError(kind: .dependencyUnavailable) {
            _ = try await coordinator.importFrame(
                sessionID: record.sessionID, expectedVersion: record.version,
                request: request)
        }
        await assertPluginError(kind: .dependencyUnavailable) {
            _ = try await coordinator.generatePreview(sessionID: record.sessionID)
        }
        let parts = try makeEngineParts()
        let operation = try parts.context("op-producer")
        await assertPluginError(kind: .dependencyUnavailable) {
            _ = try await coordinator.export(
                sessionID: record.sessionID, expectedVersion: record.version,
                format: .png, operation: operation)
        }
        let recordEditing = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(recordEditing.status, .editing)
        assertNoLeaks(counter)
        assertNoLeaks(parts.counter)
    }

    // MARK: T49-04 原图导出与编码

    func testExportPNGWithConsumerLeaseSurvivesSessionClose() async throws {
        let parts = try makeEngineParts()
        let fixture = try makeFixture(engineParts: parts)
        let coordinator = fixture.coordinator
        let fakePNG = Data("fake-png-bytes".utf8)
        fixture.codec.respond(data: fakePNG, width: 400, height: 300)

        var record = try await coordinator.startSession(frame: makeFrame())
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try rectElement("r1", 0.25, 0.25, 0.5, 0.5))
        record = try await coordinator.addElement(
            sessionID: record.sessionID, expectedVersion: record.version,
            element: try textElement("t1", 0.5, 0.5, "导出"))
        let crop = try ScreenshotEditorNormalizedRect(
            x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        record = try await coordinator.setCrop(
            sessionID: record.sessionID, expectedVersion: record.version, crop: crop)

        let operationA = try parts.context("op-producer")
        let consumer = try ScreenshotEditorExportConsumer(
            pluginID: parts.pluginB,
            operationID: try OperationID("op-consumer"),
            purpose: "截图导出消费")
        let result = try await coordinator.export(
            sessionID: record.sessionID, expectedVersion: record.version,
            format: .png, operation: operationA, consumer: consumer)

        XCTAssertEqual(result.format, .png)
        XCTAssertEqual(result.sessionVersion, record.version)
        XCTAssertEqual(result.sealed.byteLength, Int64(fakePNG.count))
        XCTAssertEqual(result.sealed.sha256, ResourceObjectStore.sha256Hex(fakePNG))
        XCTAssertEqual(result.producerLease.access, .readOnly)
        XCTAssertNotNil(result.consumerLease)
        XCTAssertEqual(result.pixelWidth, 400)
        XCTAssertEqual(result.pixelHeight, 300)
        XCTAssertEqual(result.viewport, crop)
        XCTAssertEqual(result.elementCount, 2)

        // 编解码输入为归一化区域与元素清单的纯值描述。
        let inputs = fixture.codec.inputs
        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(inputs.first?.viewport, crop)
        XCTAssertEqual(inputs.first?.format, .png)
        XCTAssertEqual(inputs.first?.elements.count, 2)
        XCTAssertEqual(inputs.first?.sourceFrame, record.sourceFrame)

        // 导出成功收敛关闭；租约记账 2（生产者 + 消费者）。
        let closed = try await coordinator.sessionRecord(record.sessionID)
        XCTAssertEqual(closed.status, .closed)
        XCTAssertEqual(parts.counter.activeCount(.lease), 2)

        // 关闭后编辑命令拒绝，但租约存活：释放生产者不影响消费者读取。
        await assertPluginError(kind: .invalidState) {
            _ = try await coordinator.addElement(
                sessionID: record.sessionID, expectedVersion: record.version,
                element: try textElement("late", 0.5, 0.5))
        }
        let released = try await parts.accessA.release(
            ResourceReleaseRequest(
                resourceID: result.producerLease.resourceID,
                leaseID: result.producerLease.leaseID),
            operation: operationA)
        XCTAssertTrue(released)
        XCTAssertEqual(parts.counter.activeCount(.lease), 1)

        let consumerLease = try XCTUnwrap(result.consumerLease)
        let operationB = try parts.context("op-consumer")
        let chunk = try await parts.accessB.read(
            ResourceReadRequest(
                resourceID: consumerLease.resourceID,
                leaseID: consumerLease.leaseID,
                offset: 0, length: Int64(fakePNG.count)),
            operation: operationB)
        XCTAssertEqual(chunk.data, fakePNG)
        XCTAssertEqual(chunk.sha256, ResourceObjectStore.sha256Hex(fakePNG))
        XCTAssertTrue(chunk.isFinal)

        // 消费者释放后底层数据销毁、计数归零。
        let releasedConsumer = try await parts.accessB.release(
            ResourceReleaseRequest(
                resourceID: consumerLease.resourceID,
                leaseID: consumerLease.leaseID),
            operation: operationB)
        XCTAssertTrue(releasedConsumer)
        let snapshot = await parts.store.snapshot(
            resourceID: result.sealed.resourceID)
        XCTAssertNil(snapshot, "最后租约释放后资源销毁")
        let t49Awaited1 = await parts.store.globalUsageBytes()
        XCTAssertEqual(t49Awaited1, 0)
        assertNoLeaks(parts.counter)
        assertNoLeaks(fixture.counter)
    }

    func testExportJPEGProducerLeaseReadbackAndRelease() async throws {
        let parts = try makeEngineParts()
        let fixture = try makeFixture(engineParts: parts)
        let coordinator = fixture.coordinator
        let fakeJPEG = Data("fake-jpeg-bytes".utf8)
        fixture.codec.respond(data: fakeJPEG, width: 640, height: 480)

        let record = try await coordinator.startSession(frame: makeFrame())
        let operationA = try parts.context("op-producer")
        let result = try await coordinator.export(
            sessionID: record.sessionID, expectedVersion: record.version,
            format: .jpeg, operation: operationA)
        XCTAssertEqual(result.format, .jpeg)
        XCTAssertNil(result.consumerLease)
        XCTAssertEqual(result.sealed.byteLength, Int64(fakeJPEG.count))
        XCTAssertEqual(fixture.codec.inputs.first?.format, .jpeg)
        XCTAssertEqual(parts.counter.activeCount(.lease), 1)

        let chunk = try await parts.accessA.read(
            ResourceReadRequest(
                resourceID: result.producerLease.resourceID,
                leaseID: result.producerLease.leaseID,
                offset: 0, length: Int64(fakeJPEG.count)),
            operation: operationA)
        XCTAssertEqual(chunk.data, fakeJPEG)

        _ = try await parts.accessA.release(
            ResourceReleaseRequest(
                resourceID: result.producerLease.resourceID,
                leaseID: result.producerLease.leaseID),
            operation: operationA)
        let snapshotAfter = await parts.store.snapshot(resourceID: result.sealed.resourceID)
        XCTAssertNil(snapshotAfter)
        assertNoLeaks(parts.counter)
    }

    func testExportFailuresKeepSessionEditable() async throws {
        // (a) 编解码失败：会话回 editing 且可继续编辑。
        do {
            let parts = try makeEngineParts()
            let fixture = try makeFixture(engineParts: parts)
            let coordinator = fixture.coordinator
            let record = try await coordinator.startSession(frame: makeFrame())
            let operation = try parts.context("op-producer")

            // 守卫先行：未知会话导出拒绝且编解码器零调用。
            let unknownID = try SessionID("editor-never-issued")
            await assertPluginError(kind: .invalidState) {
                _ = try await coordinator.export(
                    sessionID: unknownID, expectedVersion: 0,
                    format: .png, operation: operation)
            }
            await assertPluginError(kind: .revisionConflict) {
                _ = try await coordinator.export(
                    sessionID: record.sessionID, expectedVersion: 99,
                    format: .png, operation: operation)
            }
            XCTAssertEqual(fixture.codec.inputs.count, 0)

            fixture.codec.fail(
                with: PluginError.dependencyUnavailable("fake codec down"))
            await assertPluginError(kind: .dependencyUnavailable) {
                _ = try await coordinator.export(
                    sessionID: record.sessionID, expectedVersion: record.version,
                    format: .png, operation: operation)
            }
            var current = try await coordinator.sessionRecord(record.sessionID)
            XCTAssertEqual(current.status, .editing, "编码失败不终结会话")
            fixture.codec.fail(with: nil)
            current = try await coordinator.addElement(
                sessionID: record.sessionID, expectedVersion: current.version,
                element: try textElement("after-failure", 0.5, 0.5))
            XCTAssertEqual(current.elements.count, 1, "失败后仍可继续编辑")
            assertNoLeaks(parts.counter)
            assertNoLeaks(fixture.counter)
        }

        // (b) 导出中取消：会话回 editing，资源面无泄漏。
        do {
            let parts = try makeEngineParts()
            let barrier = TaskBarrier(name: "editor-export")
            let clock = VirtualClock()
            let codec = EditorFakeCodec(barrier: barrier)
            let coordinator = ScreenshotEditorCoordinator(
                clock: EditorTestClockAdapter(clock: clock),
                importSource: EditorFakeImporter(),
                thumbnailGenerator: EditorFakeThumbnail(),
                codec: codec,
                resourceEngine: parts.engine,
                ownerPluginID: parts.pluginA,
                limits: try makeLimits())
            let record = try await coordinator.startSession(frame: makeFrame())
            let operation = try parts.context("op-producer")
            let sessionID = record.sessionID
            let exportTask = Task {
                try await coordinator.export(
                    sessionID: sessionID, expectedVersion: record.version,
                    format: .png, operation: operation)
            }
            try await barrier.waitForArrivals(1, at: "export-in-flight")
            // 导出进行中编辑类命令一律拒绝。
            await assertPluginError(kind: .invalidState) {
                _ = try await coordinator.addElement(
                    sessionID: sessionID, expectedVersion: record.version,
                    element: try textElement("during-export", 0.5, 0.5))
            }
            await assertPluginError(kind: .invalidState) {
                _ = try await coordinator.closeSession(
                    sessionID: sessionID, expectedVersion: record.version)
            }
            exportTask.cancel()
            switch await exportTask.result {
            case .success:
                XCTFail("导出取消必须抛出")
            case .failure(let error):
                XCTAssertEqual((error as? PluginError)?.kind, .cancelled)
            }
            let after = try await coordinator.sessionRecord(sessionID)
            XCTAssertEqual(after.status, .editing, "取消后会话恢复可编辑")
            barrier.release(phase: "export-in-flight")
            _ = try await coordinator.closeSession(
                sessionID: sessionID, expectedVersion: after.version)
            XCTAssertEqual(parts.counter.activeCount(.lease), 0)
            assertNoLeaks(parts.counter)
        }

        // (c) 资源额度不足：quotaExceeded 回传且会话保持可编辑、无租约泄漏。
        do {
            let parts = try makeEngineParts(maxObjectBytes: 4)
            let fixture = try makeFixture(engineParts: parts)
            let coordinator = fixture.coordinator
            let record = try await coordinator.startSession(frame: makeFrame())
            let operation = try parts.context("op-producer")
            await assertPluginError(kind: .quotaExceeded) {
                _ = try await coordinator.export(
                    sessionID: record.sessionID, expectedVersion: record.version,
                    format: .png, operation: operation)
            }
            let after = try await coordinator.sessionRecord(record.sessionID)
            XCTAssertEqual(after.status, .editing)
            XCTAssertEqual(parts.counter.activeCount(.lease), 0)
            let t49Awaited2 = await parts.store.globalUsageBytes()
            XCTAssertEqual(t49Awaited2, 0, "预留失败不泄漏配额")
            _ = try await coordinator.closeSession(
                sessionID: record.sessionID, expectedVersion: after.version)
            assertNoLeaks(parts.counter)
            assertNoLeaks(fixture.counter)
        }
    }
}
