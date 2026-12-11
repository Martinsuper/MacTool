import CoreTypes
import FeaturePlugins
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试时钟适配

/// 虚拟期限句柄包装（OperationDeadlineHandle 适配）。
private struct ScreenshotBoundaryDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// T07 VirtualClock 到 OperationClock 的适配器（读数与期限均由
/// advance 驱动，绝不读取系统挂钟）。
private struct ScreenshotBoundaryClockAdapter: OperationClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        ScreenshotBoundaryDeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

// MARK: - 假缝隙

/// 可变状态的假权限查询：按需切换 granted/denied 等状态并计数。
private final class ScreenshotBoundaryPermissionQuery:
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
        let lockGuard1 = LockGuardBox(lock)
        return queryCountStorage
    }

    func setStatus(_ newStatus: LifecyclePermissionStatus) {
        let lockGuard12 = LockGuardBox(lock)
        status = newStatus
    }

    func screenCapturePermissionSnapshot() async -> PermissionStatusSnapshot {
        let lockGuard11 = LockGuardBox(lock)
        queryCountStorage += 1
        let current = status
        return PermissionStatusSnapshot(capabilityID: capabilityID, status: current)
    }
}

/// 记录调用的假枚举缝隙：可配置显示器/窗口集合与注入失败。
private final class ScreenshotBoundaryEnumerator:
    ScreenshotTargetEnumerating, @unchecked Sendable {
    private let lock = NSLock()
    private var displays: [ScreenshotDisplayInfo]
    private var windows: [ScreenshotWindowInfo]
    private var failure: PluginError?
    private var listDisplaysCallCountStorage = 0
    private var listWindowsCallCountStorage = 0

    init(displays: [ScreenshotDisplayInfo], windows: [ScreenshotWindowInfo]) {
        self.displays = displays
        self.windows = windows
    }

    var listDisplaysCallCount: Int {
        let lockGuard2 = LockGuardBox(lock)
        return listDisplaysCallCountStorage
    }

    var listWindowsCallCount: Int {
        let lockGuard3 = LockGuardBox(lock)
        return listWindowsCallCountStorage
    }

    var totalCallCount: Int {
        listDisplaysCallCount + listWindowsCallCount
    }

    func setDisplays(_ newDisplays: [ScreenshotDisplayInfo]) {
        let lockGuard10 = LockGuardBox(lock)
        displays = newDisplays
    }

    func fail(with error: PluginError?) {
        let lockGuard9 = LockGuardBox(lock)
        failure = error
    }

    func listDisplays() async throws -> [ScreenshotDisplayInfo] {
        let lockGuard8 = LockGuardBox(lock)
        listDisplaysCallCountStorage += 1
        let injected = failure
        let current = displays
        if let injected { throw injected }
        return current
    }

    func listWindows() async throws -> [ScreenshotWindowInfo] {
        let lockGuard7 = LockGuardBox(lock)
        listWindowsCallCountStorage += 1
        let injected = failure
        let current = windows
        if let injected { throw injected }
        return current
    }
}

/// 假单帧采集缝隙：立即返回可配置帧，或被任务屏障挂起（取消时
/// 屏障确定性抛错，模拟协作式取消）；时间戳取自虚拟时钟。
private final class ScreenshotBoundaryFrameCapturer:
    ScreenshotFrameCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private let clock: VirtualClock
    private let barrier: TaskBarrier?
    private var width = 1920
    private var height = 1080
    private var byteCount: Int64 = 4096
    private var digestOverride: String?
    private var failure: PluginError?
    private var callCountStorage = 0
    private var capturedTargetsStorage: [ScreenshotTarget] = []

    init(clock: VirtualClock, barrier: TaskBarrier? = nil) {
        self.clock = clock
        self.barrier = barrier
    }

    var callCount: Int {
        let lockGuard4 = LockGuardBox(lock)
        return callCountStorage
    }

    var capturedTargets: [ScreenshotTarget] {
        let lockGuard5 = LockGuardBox(lock)
        return capturedTargetsStorage
    }

    /// 配置返回帧的宽高、字节数与摘要。
    func configure(width: Int, height: Int, byteCount: Int64, digest: String? = nil) {
        let lockGuard6 = LockGuardBox(lock)
        self.width = width
        self.height = height
        self.byteCount = byteCount
        digestOverride = digest
    }

    func fail(with error: PluginError?) {
        let lockGuard5 = LockGuardBox(lock)
        failure = error
    }

    func captureFrame(target: ScreenshotTarget) async throws -> ScreenshotFrameDescriptor {
        let snapshot = lock.withLock { () -> (injected: PluginError?, width: Int, height: Int, byteCount: Int64, digest: String?) in
            callCountStorage += 1
            capturedTargetsStorage.append(target)
            return (failure, width, height, byteCount, digestOverride)
        }
        let injected = snapshot.injected
        let frameWidth = snapshot.width
        let frameHeight = snapshot.height
        let frameBytes = snapshot.byteCount
        let digest = snapshot.digest
        if let injected { throw injected }
        if let barrier {
            try await barrier.arriveAndWait(at: "capture-in-flight")
        }
        if Task.isCancelled { throw CancellationError() }
        return ScreenshotFrameDescriptor(
            target: target,
            width: frameWidth,
            height: frameHeight,
            byteCount: frameBytes,
            contentDigest: digest ?? "fake-digest-\(target.identifier)",
            capturedAtMilliseconds: clock.currentMilliseconds
        )
    }
}

/// 记录调用的假覆盖呈现缝隙：签发递增令牌并记录关闭次数。
private final class ScreenshotBoundaryOverlayPresenter:
    ScreenshotOverlayPresenting, @unchecked Sendable {
    private let lock = NSLock()
    private var presentFailure: PluginError?
    private var presentCallCountStorage = 0
    private var closeCallCountStorage = 0
    private var nextTokenNumber = 0
    private var closedTokensStorage: [String] = []

    var presentCallCount: Int {
        let lockGuard6 = LockGuardBox(lock)
        return presentCallCountStorage
    }

    var closeCallCount: Int {
        let lockGuard7 = LockGuardBox(lock)
        return closeCallCountStorage
    }

    var closedTokens: [String] {
        let lockGuard8 = LockGuardBox(lock)
        return closedTokensStorage
    }

    func failPresent(with error: PluginError?) {
        let lockGuard3 = LockGuardBox(lock)
        presentFailure = error
    }

    func presentOverlay(
        target: ScreenshotTarget, size: ScreenshotSize
    ) async throws -> ScreenshotOverlayToken {
        let lockGuard2 = LockGuardBox(lock)
        presentCallCountStorage += 1
        let injected = presentFailure
        if let injected {
            throw injected
        }
        nextTokenNumber += 1
        let rawValue = "overlay-\(nextTokenNumber)"
        return ScreenshotOverlayToken(rawValue: rawValue)
    }

    func closeOverlay(token: ScreenshotOverlayToken) async throws {
        let lockGuard1 = LockGuardBox(lock)
        closeCallCountStorage += 1
        closedTokensStorage.append(token.rawValue)
    }
}

/// 每测试夹具：虚拟时钟、假缝隙、协调器与资源计数器。
private struct ScreenshotBoundaryFixture {
    let capability: CapabilityID
    let clock: VirtualClock
    let barrier: TaskBarrier
    let permission: ScreenshotBoundaryPermissionQuery
    let enumerator: ScreenshotBoundaryEnumerator
    let capturer: ScreenshotBoundaryFrameCapturer
    let overlay: ScreenshotBoundaryOverlayPresenter
    let coordinator: ScreenshotSessionCoordinator
    let counter: ResourceCounter
}

// MARK: - 测试

final class ScreenshotSessionBoundaryTests: XCTestCase {
    // MARK: 夹具与辅助

    private func makeFixture(
        status: LifecyclePermissionStatus = .granted,
        maxBytes: Int64 = 1_048_576,
        gatedCapture: Bool = false
    ) throws -> ScreenshotBoundaryFixture {
        let capability = try CapabilityID("screen.capture")
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "screenshot-capture")
        let permission = ScreenshotBoundaryPermissionQuery(
            capabilityID: capability, status: status
        )
        let enumerator = ScreenshotBoundaryEnumerator(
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
        let capturer = ScreenshotBoundaryFrameCapturer(
            clock: clock, barrier: gatedCapture ? barrier : nil
        )
        let overlay = ScreenshotBoundaryOverlayPresenter()
        let coordinator = ScreenshotSessionCoordinator(
            capabilityID: capability,
            clock: ScreenshotBoundaryClockAdapter(clock: clock),
            targetEnumerator: enumerator,
            frameCapturer: capturer,
            permissionQuery: permission,
            overlayPresenter: overlay,
            frameByteLimitPolicy: try ScreenshotFrameByteLimitPolicy(maxBytes: maxBytes)
        )
        return ScreenshotBoundaryFixture(
            capability: capability,
            clock: clock,
            barrier: barrier,
            permission: permission,
            enumerator: enumerator,
            capturer: capturer,
            overlay: overlay,
            coordinator: coordinator,
            counter: ResourceCounter()
        )
    }

    /// 建会并按覆盖令牌在资源计数器登记（测试侧记账）。
    private func createTracked(
        _ fixture: ScreenshotBoundaryFixture, target: ScreenshotTarget
    ) async throws -> ScreenshotSessionRecord {
        let record = try await fixture.coordinator.createSession(target: target)
        if let token = record.overlayToken {
            fixture.counter.acquire(.window, identifier: token.rawValue)
        }
        return record
    }

    /// 终态到达后核销覆盖令牌记账（重复核销无副作用）。
    private func releaseTracked(
        _ fixture: ScreenshotBoundaryFixture, record: ScreenshotSessionRecord
    ) {
        if let token = record.overlayToken {
            fixture.counter.release(.window, identifier: token.rawValue)
        }
    }

    /// 断言操作抛出指定类别（与可选重试口径）的 PluginError。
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

    // MARK: 权限与目标门禁

    func testCreateSessionDeniedForEveryNonGrantedStatusWithZeroBackendCalls() async throws {
        for status in [
            LifecyclePermissionStatus.denied, .notDetermined, .restricted
        ] {
            let fixture = try makeFixture(status: status)

            await assertPluginError(kind: .permissionDenied, retry: .afterUserAction) {
                try await fixture.coordinator.createSession(
                    target: .display(id: "display-1")
                )
            }
            await assertPluginError(kind: .permissionDenied) {
                try await fixture.coordinator.createSession(
                    target: .window(id: "window-1")
                )
            }
            await assertPluginError(kind: .permissionDenied) {
                _ = try await fixture.coordinator.listDisplays()
            }

            XCTAssertEqual(fixture.enumerator.totalCallCount, 0, "拒绝时枚举后端零调用")
            XCTAssertEqual(fixture.capturer.callCount, 0, "拒绝时采集后端零调用")
            XCTAssertEqual(fixture.overlay.presentCallCount, 0, "拒绝时不得呈现覆盖窗口")
            let t48Awaited5 = await fixture.coordinator.activeSessionCount
            XCTAssertEqual(t48Awaited5, 0)
            assertNoLeaks(fixture.counter)
        }
    }

    func testCreateSessionUnknownTargetRejectedWithoutPresentingOverlay() async throws {
        let fixture = try makeFixture()

        await assertPluginError(kind: .invalidState) {
            try await fixture.coordinator.createSession(
                target: .display(id: "display-missing")
            )
        }
        await assertPluginError(kind: .invalidState) {
            try await fixture.coordinator.createSession(
                target: .window(id: "window-missing")
            )
        }
        await assertPluginError(kind: .invalidState) {
            try await fixture.coordinator.createSession(target: .display(id: ""))
        }

        XCTAssertEqual(fixture.enumerator.listDisplaysCallCount, 1)
        XCTAssertEqual(fixture.enumerator.listWindowsCallCount, 1)
        XCTAssertEqual(fixture.capturer.callCount, 0)
        XCTAssertEqual(fixture.overlay.presentCallCount, 0, "未知目标不得呈现覆盖窗口")
        let t48Awaited4 = await fixture.coordinator.activeSessionCount
        XCTAssertEqual(t48Awaited4, 0)
        assertNoLeaks(fixture.counter)
    }

    func testCaptureAfterPermissionRevokedRejectedAndSessionStaysCreated() async throws {
        let fixture = try makeFixture()
        let session = try await createTracked(
            fixture, target: .display(id: "display-1")
        )

        fixture.permission.setStatus(.denied)
        await assertPluginError(kind: .permissionDenied, retry: .afterUserAction) {
            try await fixture.coordinator.capture(sessionID: session.sessionID)
        }
        XCTAssertEqual(fixture.capturer.callCount, 0, "撤回后不得触达采集后端")

        let record = try await fixture.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(record.status, .created, "拒绝采集不得改变会话状态")
        XCTAssertNil(record.frame)

        let ended = try await fixture.coordinator.endSession(session.sessionID)
        releaseTracked(fixture, record: ended)
        assertNoLeaks(fixture.counter)
    }

    // MARK: 独占

    func testSameTargetExclusiveDifferentTargetsParallelAndRecreateAfterEnd() async throws {
        let fixture = try makeFixture()

        let first = try await createTracked(fixture, target: .display(id: "display-1"))
        XCTAssertEqual(first.status, .created)
        XCTAssertEqual(first.overlayToken?.rawValue, "overlay-1")

        // 同目标第二会话：结构化冲突拒绝，覆盖窗口不重复呈现。
        await assertPluginError(kind: .invalidState, retry: .afterUserAction) {
            try await fixture.coordinator.createSession(
                target: .display(id: "display-1")
            )
        }
        XCTAssertEqual(fixture.overlay.presentCallCount, 1)

        // 不同目标可并行建会。
        let parallelDisplay = try await createTracked(
            fixture, target: .display(id: "display-2")
        )
        let parallelWindow = try await createTracked(
            fixture, target: .window(id: "window-1")
        )
        let t48Awaited3 = await fixture.coordinator.activeSessionCount
        XCTAssertEqual(t48Awaited3, 3)

        // 释放首个后同目标可再建。
        let firstEnded = try await fixture.coordinator.endSession(first.sessionID)
        releaseTracked(fixture, record: firstEnded)
        let recreated = try await createTracked(
            fixture, target: .display(id: "display-1")
        )
        XCTAssertNotEqual(recreated.sessionID, first.sessionID)
        let t48Awaited2 = await fixture.coordinator.activeSessionCount
        XCTAssertEqual(t48Awaited2, 3)

        for record in [recreated, parallelDisplay, parallelWindow] {
            let ended = try await fixture.coordinator.endSession(record.sessionID)
            XCTAssertEqual(ended.status, .ended)
            releaseTracked(fixture, record: ended)
        }
        let t48Awaited1 = await fixture.coordinator.activeSessionCount
        XCTAssertEqual(t48Awaited1, 0)
        XCTAssertEqual(fixture.overlay.presentCallCount, 4)
        XCTAssertEqual(fixture.overlay.closeCallCount, 4, "每个覆盖令牌恰关闭一次")
        assertNoLeaks(fixture.counter)
    }

    // MARK: 采集

    func testCaptureSuccessFrameFieldsDigestAndInjectedTimestamps() async throws {
        let fixture = try makeFixture()
        fixture.clock.advance(byMilliseconds: 500)

        let session = try await createTracked(fixture, target: .display(id: "display-1"))
        XCTAssertEqual(session.status, .created)
        XCTAssertEqual(session.createdAtMilliseconds, 500, "创建时间戳取自注入时钟")
        XCTAssertNil(session.frame)

        fixture.clock.advance(byMilliseconds: 700)
        let frame = try await fixture.coordinator.capture(sessionID: session.sessionID)
        XCTAssertEqual(frame.target, .display(id: "display-1"))
        XCTAssertEqual(frame.width, 1920)
        XCTAssertEqual(frame.height, 1080)
        XCTAssertEqual(frame.byteCount, 4096)
        XCTAssertEqual(frame.contentDigest, "fake-digest-display-1")
        XCTAssertEqual(frame.capturedAtMilliseconds, 1200)

        let record = try await fixture.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(record.status, .captured)
        XCTAssertEqual(record.frame, frame)
        XCTAssertEqual(fixture.capturer.capturedTargets, [.display(id: "display-1")])

        let ended = try await fixture.coordinator.endSession(session.sessionID)
        releaseTracked(fixture, record: ended)
        assertNoLeaks(fixture.counter)
    }

    func testSecondCaptureAfterCapturedRejectedWithSingleBackendCall() async throws {
        let fixture = try makeFixture()
        let session = try await createTracked(fixture, target: .window(id: "window-1"))

        _ = try await fixture.coordinator.capture(sessionID: session.sessionID)
        await assertPluginError(kind: .invalidState) {
            try await fixture.coordinator.capture(sessionID: session.sessionID)
        }
        XCTAssertEqual(fixture.capturer.callCount, 1, "恰一次采集：再采不得触达后端")

        let record = try await fixture.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(record.status, .captured)
        XCTAssertNotNil(record.frame)

        let ended = try await fixture.coordinator.endSession(session.sessionID)
        releaseTracked(fixture, record: ended)
        assertNoLeaks(fixture.counter)
    }

    func testCaptureExceedingByteLimitRejectedAndRetryAfterFixingFrame() async throws {
        let fixture = try makeFixture(maxBytes: 1024)
        let session = try await createTracked(fixture, target: .display(id: "display-1"))

        // 假后端默认字节数 4096 超过上限 1024：拒绝且会话回已创建。
        await assertPluginError(kind: .quotaExceeded) {
            try await fixture.coordinator.capture(sessionID: session.sessionID)
        }
        let rejected = try await fixture.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(rejected.status, .created)
        XCTAssertNil(rejected.frame)

        fixture.capturer.configure(width: 640, height: 480, byteCount: 512)
        let frame = try await fixture.coordinator.capture(sessionID: session.sessionID)
        XCTAssertEqual(frame.byteCount, 512)
        let capturedRecord = try await fixture.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(capturedRecord.status, .captured)

        let ended = try await fixture.coordinator.endSession(session.sessionID)
        releaseTracked(fixture, record: ended)
        assertNoLeaks(fixture.counter)
    }

    func testCaptureBackendFailurePropagatesAndSessionRemainsCreated() async throws {
        let fixture = try makeFixture()
        let session = try await createTracked(fixture, target: .display(id: "display-1"))
        fixture.capturer.fail(
            with: PluginError.dependencyUnavailable("fake capture backend down")
        )

        await assertPluginError(kind: .dependencyUnavailable) {
            try await fixture.coordinator.capture(sessionID: session.sessionID)
        }
        let record = try await fixture.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(record.status, .created, "后端失败后可重试采集")
        XCTAssertNil(record.frame)

        fixture.capturer.fail(with: nil)
        _ = try await fixture.coordinator.capture(sessionID: session.sessionID)
        let ended = try await fixture.coordinator.endSession(session.sessionID)
        releaseTracked(fixture, record: ended)
        assertNoLeaks(fixture.counter)
    }

    // MARK: 取消与竞态

    func testCaptureTaskCancelledWhileInFlightConvergesCancelledWithoutFrame() async throws {
        let fixture = try makeFixture(gatedCapture: true)
        let session = try await createTracked(fixture, target: .display(id: "display-1"))

        let captureTask = Task {
            try await fixture.coordinator.capture(sessionID: session.sessionID)
        }
        try await fixture.barrier.waitForArrivals(1, at: "capture-in-flight")
        captureTask.cancel()

        switch await captureTask.result {
        case .success:
            XCTFail("采集中取消必须抛出")
        case .failure(let error):
            XCTAssertEqual((error as? PluginError)?.kind, .cancelled)
        }

        let record = try await fixture.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(record.status, .cancelled, "取消后确定性收敛为已取消")
        XCTAssertNil(record.frame, "取消后无帧滞留")
        XCTAssertEqual(fixture.overlay.closeCallCount, 1, "覆盖令牌恰关闭一次")
        XCTAssertEqual(
            fixture.overlay.closedTokens, [session.overlayToken?.rawValue].compactMap { $0 }
        )
        releaseTracked(fixture, record: record)

        // 终态后结束幂等返回取消终态，仍不重复关闭。
        let ended = try await fixture.coordinator.endSession(session.sessionID)
        XCTAssertEqual(ended.status, .cancelled)
        XCTAssertEqual(fixture.overlay.closeCallCount, 1)

        // 取消已释放同目标独占，可再建会话。
        let next = try await createTracked(fixture, target: .display(id: "display-1"))
        let nextEnded = try await fixture.coordinator.endSession(next.sessionID)
        releaseTracked(fixture, record: nextEnded)
        assertNoLeaks(fixture.counter)
    }

    func testCancelSessionDuringCaptureDiscardsLateFrame() async throws {
        let fixture = try makeFixture(gatedCapture: true)
        let session = try await createTracked(fixture, target: .window(id: "window-1"))

        let captureTask = Task {
            try await fixture.coordinator.capture(sessionID: session.sessionID)
        }
        try await fixture.barrier.waitForArrivals(1, at: "capture-in-flight")

        // 先行取消认领终态，再放行迟到帧。
        let cancelled = try await fixture.coordinator.cancelSession(session.sessionID)
        XCTAssertEqual(cancelled.status, .cancelled)
        XCTAssertNil(cancelled.frame)
        XCTAssertEqual(fixture.overlay.closeCallCount, 1)
        fixture.barrier.release(phase: "capture-in-flight")

        switch await captureTask.result {
        case .success:
            XCTFail("已被取消的迟到帧不得交付")
        case .failure(let error):
            XCTAssertEqual((error as? PluginError)?.kind, .cancelled)
        }
        let record = try await fixture.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(record.status, .cancelled)
        XCTAssertNil(record.frame, "迟到帧被丢弃后记录仍无帧")
        XCTAssertEqual(fixture.overlay.closeCallCount, 1)

        releaseTracked(fixture, record: record)
        assertNoLeaks(fixture.counter)
    }

    func testEndSessionDuringCaptureDiscardsLateFrame() async throws {
        let fixture = try makeFixture(gatedCapture: true)
        let session = try await createTracked(fixture, target: .display(id: "display-2"))

        let captureTask = Task {
            try await fixture.coordinator.capture(sessionID: session.sessionID)
        }
        try await fixture.barrier.waitForArrivals(1, at: "capture-in-flight")

        // 先行结束认领终态，再放行迟到帧。
        let ended = try await fixture.coordinator.endSession(session.sessionID)
        XCTAssertEqual(ended.status, .ended)
        XCTAssertNil(ended.frame)
        XCTAssertEqual(fixture.overlay.closeCallCount, 1)
        fixture.barrier.release(phase: "capture-in-flight")

        switch await captureTask.result {
        case .success:
            XCTFail("已被结束的迟到帧不得交付")
        case .failure(let error):
            XCTAssertEqual((error as? PluginError)?.kind, .invalidState)
        }
        let record = try await fixture.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(record.status, .ended)
        XCTAssertNil(record.frame)
        XCTAssertEqual(fixture.overlay.closeCallCount, 1)

        releaseTracked(fixture, record: record)
        assertNoLeaks(fixture.counter)
    }

    func testEndAndCancelRaceHasExactlyOneTerminalState() async throws {
        let fixture = try makeFixture(gatedCapture: true)
        let session = try await createTracked(fixture, target: .display(id: "display-1"))

        let captureTask = Task {
            try await fixture.coordinator.capture(sessionID: session.sessionID)
        }
        try await fixture.barrier.waitForArrivals(1, at: "capture-in-flight")

        // 结束与取消并发争抢终态；两者须在放行采集前双双收敛。
        let endTask = Task {
            try await fixture.coordinator.endSession(session.sessionID)
        }
        let cancelTask = Task {
            try await fixture.coordinator.cancelSession(session.sessionID)
        }
        let ended = try await endTask.value
        let cancelled = try await cancelTask.value
        XCTAssertEqual(ended.status, cancelled.status, "竞态后只一终态，败方返回胜方终态")
        let winningStatus = ended.status
        XCTAssertTrue(
            winningStatus == .ended || winningStatus == .cancelled,
            "胜出终态必为已结束或已取消"
        )

        fixture.barrier.release(phase: "capture-in-flight")
        switch await captureTask.result {
        case .success:
            XCTFail("终态认领后的迟到帧不得交付")
        case .failure(let error):
            let kind = (error as? PluginError)?.kind
            XCTAssertTrue(
                kind == .cancelled || kind == .invalidState,
                "迟到帧以结构化错误拒绝（实际 \(String(describing: kind))）"
            )
        }

        let record = try await fixture.coordinator.sessionRecord(session.sessionID)
        XCTAssertEqual(record.status, winningStatus)
        XCTAssertNil(record.frame)
        XCTAssertEqual(fixture.overlay.closeCallCount, 1, "竞态下覆盖令牌只关闭一次")

        releaseTracked(fixture, record: record)
        assertNoLeaks(fixture.counter)
    }

    // MARK: 结束幂等与未知会话

    func testEndSessionIdempotentClosesOverlayTokenExactlyOnce() async throws {
        let fixture = try makeFixture()
        let session = try await createTracked(fixture, target: .display(id: "display-1"))
        _ = try await fixture.coordinator.capture(sessionID: session.sessionID)

        let firstEnd = try await fixture.coordinator.endSession(session.sessionID)
        XCTAssertEqual(firstEnd.status, .ended)
        XCTAssertNotNil(firstEnd.frame, "结束后已捕获帧仍保留于记录")
        XCTAssertEqual(fixture.overlay.closeCallCount, 1)

        let secondEnd = try await fixture.coordinator.endSession(session.sessionID)
        XCTAssertEqual(secondEnd, firstEnd, "重复结束返回同一终态记录")
        XCTAssertEqual(fixture.overlay.closeCallCount, 1, "重复结束不得二次关闭")

        let cancelledAfterEnd = try await fixture.coordinator.cancelSession(session.sessionID)
        XCTAssertEqual(cancelledAfterEnd.status, .ended, "终态不可被取消改判")
        XCTAssertEqual(fixture.overlay.closeCallCount, 1)

        await assertPluginError(kind: .invalidState) {
            try await fixture.coordinator.capture(sessionID: session.sessionID)
        }
        XCTAssertEqual(fixture.capturer.callCount, 1)

        releaseTracked(fixture, record: firstEnd)
        assertNoLeaks(fixture.counter)
    }

    func testUnknownSessionOperationsRejected() async throws {
        let fixture = try makeFixture()
        let unknownID = try SessionID("screenshot-never-issued")

        await assertPluginError(kind: .invalidState) {
            try await fixture.coordinator.capture(sessionID: unknownID)
        }
        await assertPluginError(kind: .invalidState) {
            try await fixture.coordinator.endSession(unknownID)
        }
        await assertPluginError(kind: .invalidState) {
            try await fixture.coordinator.cancelSession(unknownID)
        }
        await assertPluginError(kind: .invalidState) {
            try await fixture.coordinator.sessionRecord(unknownID)
        }

        XCTAssertEqual(fixture.enumerator.totalCallCount, 0)
        XCTAssertEqual(fixture.capturer.callCount, 0)
        XCTAssertEqual(fixture.overlay.presentCallCount, 0)
        XCTAssertEqual(fixture.overlay.closeCallCount, 0)
        assertNoLeaks(fixture.counter)
    }

    // MARK: 多显示器排序

    func testMultiDisplayEnumerationDeterministicSortAndDeniedEnumeration() async throws {
        let fixture = try makeFixture()
        fixture.enumerator.setDisplays([
            ScreenshotDisplayInfo(
                id: "display-3", label: "第三",
                size: ScreenshotSize(width: 1280, height: 720)
            ),
            ScreenshotDisplayInfo(
                id: "display-1", label: "第一",
                size: ScreenshotSize(width: 1920, height: 1080), isMain: true
            ),
            ScreenshotDisplayInfo(
                id: "display-2", label: "第二",
                size: ScreenshotSize(width: 2560, height: 1440)
            )
        ])

        let displays = try await fixture.coordinator.listDisplays()
        XCTAssertEqual(displays.map(\.id), ["display-1", "display-2", "display-3"])
        XCTAssertEqual(displays.map(\.isMain), [true, false, false])
        XCTAssertEqual(displays.first?.label, "第一")

        let windows = try await fixture.coordinator.listWindows()
        XCTAssertEqual(windows.map(\.id), ["window-1"])
        XCTAssertEqual(windows.first?.owningApplicationLabel, "com.example.editor")
        XCTAssertEqual(windows.first?.bounds.size, ScreenshotSize(width: 800, height: 600))
        assertNoLeaks(fixture.counter)

        // 未授权枚举同样拒绝且不触达后端（独立夹具）。
        let denied = try makeFixture(status: .denied)
        await assertPluginError(kind: .permissionDenied) {
            _ = try await denied.coordinator.listWindows()
        }
        XCTAssertEqual(denied.enumerator.totalCallCount, 0)
        assertNoLeaks(denied.counter)
    }
}
