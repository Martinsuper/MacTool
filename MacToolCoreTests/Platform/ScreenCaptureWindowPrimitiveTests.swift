//
// ScreenCaptureWindowPrimitiveTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T27-04 屏幕采集与受管窗口原语单元测试：
// - 未授权/非 granted 时采集与建窗一律拒绝且后端零调用；
// - 授权后枚举/单帧采集成功回传元数据（尺寸、时间戳由 VirtualClock 推进）；
// - 后端失败结构化透传且临时独占占用归零；
// - 独占单持有者：第二持有者繁忙拒绝、释放后可再获取、窗口关闭连带释放；
// - 窗口创建/关闭幂等，后端关窗恰一次；撤回/invalidateAll 后全关并拒绝新工作；
// - 每个测试结束以 ResourceCounter 断言窗口资源归零。
// 全部经假后端驱动，严禁真实屏幕采集、真实窗口、Task.sleep 与 AppKit。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import XCTest

// MARK: - 假供给

/// 内存权限状态供给：支持同步推送变化（模拟系统撤回/授予）。
final class FakeScreenPermissionProvider: PermissionStatusProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [CapabilityID: LifecyclePermissionStatus]
    private var observers: [(id: UUID, handler: @Sendable (PermissionStatusSnapshot) -> Void)] = []

    init(initial: [CapabilityID: LifecyclePermissionStatus] = [:]) {
        self.statuses = initial
    }

    func currentStatus(for capabilityID: CapabilityID) -> LifecyclePermissionStatus {
        let lockGuard10 = LockGuardBox(lock)
        defer { lock.unlock() }
        return statuses[capabilityID] ?? .notDetermined
    }

    func observeStatusChanges(
        _ handler: @escaping @Sendable (PermissionStatusSnapshot) -> Void
    ) -> PermissionStatusObservation {
        let id = UUID()
        let lockGuard9 = LockGuardBox(lock)
        observers.append((id: id, handler: handler))
        return PermissionStatusObservation { [weak self] in
            self?.removeObserver(id)
        }
    }

    /// 更新状态并同步推送（模拟系统撤回或授予）。
    func update(_ status: LifecyclePermissionStatus, for capabilityID: CapabilityID) {
        let lockGuard8 = LockGuardBox(lock)
        statuses[capabilityID] = status
        let handlers = observers.map { $0.handler }
        let snapshot = PermissionStatusSnapshot(capabilityID: capabilityID, status: status)
        for handler in handlers { handler(snapshot) }
    }

    private func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeAll { $0.id == id }
        lock.unlock()
    }
}

// MARK: - 假采集后端

/// 记录调用的假采集后端：时间戳取自 VirtualClock，可注入结构化失败。
final class RecordingScreenCaptureBackend: ScreenCaptureBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let clock: VirtualClock
    private let displays: [ScreenDisplayInfo]
    private let windows: [ScreenWindowInfo]
    private var failure: PluginError?
    private var listDisplaysCallCount = 0
    private var listWindowsCallCount = 0
    private var captureCallCountStorage = 0

    init(clock: VirtualClock, displays: [ScreenDisplayInfo], windows: [ScreenWindowInfo]) {
        self.clock = clock
        self.displays = displays
        self.windows = windows
    }

    /// 枚举显示器调用次数（含失败尝试）。
    var listDisplaysCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return listDisplaysCallCount
    }

    /// 枚举窗口调用次数（含失败尝试）。
    var listWindowsCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return listWindowsCallCount
    }

    /// 单帧采集调用次数（含失败尝试）。
    var captureCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return captureCallCountStorage
    }

    /// 全部后端调用次数。
    var totalCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return listDisplaysCallCount + listWindowsCallCount + captureCallCountStorage
    }

    /// 注入/清除后端失败。
    func fail(with error: PluginError?) {
        let lockGuard7 = LockGuardBox(lock)
        failure = error
    }

    func listDisplays() async throws -> [ScreenDisplayInfo] {
        let lockGuard6 = LockGuardBox(lock)
        listDisplaysCallCount += 1
        let injected = failure
        if let injected { throw injected }
        return displays
    }

    func listWindows() async throws -> [ScreenWindowInfo] {
        let lockGuard5 = LockGuardBox(lock)
        listWindowsCallCount += 1
        let injected = failure
        if let injected { throw injected }
        return windows
    }

    func captureFrame(target: ScreenCaptureTarget) async throws -> ScreenCaptureFrame {
        let lockGuardCapture = LockGuardBox(lock)
        captureCallCountStorage += 1
        let injected = failure
        if let injected { throw injected }
        let timestamp = clock.currentMilliseconds
        switch target {
        case .display(let id):
            let size = displays.first { $0.displayID == id }?.size
                ?? ScreenCaptureSize(width: 800, height: 600)
            return ScreenCaptureFrame(
                target: target, displayID: id,
                width: size.width, height: size.height,
                capturedAtMilliseconds: timestamp
            )
        case .window(let id):
            let size = windows.first { $0.windowID == id }?.size
                ?? ScreenCaptureSize(width: 800, height: 600)
            return ScreenCaptureFrame(
                target: target, windowID: id,
                width: size.width, height: size.height,
                capturedAtMilliseconds: timestamp
            )
        }
    }
}

// MARK: - 假窗口后端

/// 记录调用的假窗口后端：同步创建/关闭句柄，可分别注入失败。
final class RecordingManagedWindowBackend: ManagedWindowBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var createFailure: PluginError?
    private var closeFailure: PluginError?
    private var createCallCountStorage = 0
    private var closeCallCountStorage = 0
    private var nextHandle = 0
    private var closedHandlesStorage: [String] = []

    /// 创建调用次数（含失败尝试）。
    var createCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return createCallCountStorage
    }

    /// 关闭调用次数（含失败尝试）。
    var closeCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return closeCallCountStorage
    }

    /// 已关闭句柄（按调用序）。
    var closedHandles: [String] {
        lock.lock()
        defer { lock.unlock() }
        return closedHandlesStorage
    }

    /// 注入/清除创建失败。
    func failCreate(with error: PluginError?) {
        let lockGuard4 = LockGuardBox(lock)
        createFailure = error
    }

    /// 注入/清除关闭失败。
    func failClose(with error: PluginError?) {
        let lockGuard3 = LockGuardBox(lock)
        closeFailure = error
    }

    func createWindow(request: ManagedWindowCreateRequest) throws -> String {
        let lockGuard2 = LockGuardBox(lock)
        defer { lock.unlock() }
        createCallCountStorage += 1
        if let createFailure { throw createFailure }
        nextHandle += 1
        return "backend-window-\(nextHandle)"
    }

    func closeWindow(handle: String) throws {
        let lockGuard1 = LockGuardBox(lock)
        defer { lock.unlock() }
        closeCallCountStorage += 1
        closedHandlesStorage.append(handle)
        if let closeFailure { throw closeFailure }
    }
}

// MARK: - 测试

final class ScreenCaptureWindowPrimitiveTests: XCTestCase {
    // MARK: 夹具

    private struct Fixture {
        let capability: CapabilityID
        let provider: FakeScreenPermissionProvider
        let statusAdapter: SystemPermissionStateAdapter
        let clock: VirtualClock
        let captureBackend: RecordingScreenCaptureBackend
        let windowBackend: RecordingManagedWindowBackend
        let coordinator: ExclusiveInteractionCoordinator
        let captureService: ScreenCaptureService
        let windowRegistry: ManagedWindowRegistry
        let counter: ResourceCounter
    }

    private func makeCapability(_ raw: String = "screen.capture") throws -> CapabilityID {
        try CapabilityID(raw)
    }

    private func makeFixture(
        status: LifecyclePermissionStatus = .granted
    ) throws -> Fixture {
        let capability = try makeCapability()
        let provider = FakeScreenPermissionProvider(initial: [capability: status])
        let statusAdapter = SystemPermissionStateAdapter(provider: provider)
        let clock = VirtualClock()
        let captureBackend = RecordingScreenCaptureBackend(
            clock: clock,
            displays: [
                ScreenDisplayInfo(
                    displayID: "display-1",
                    size: ScreenCaptureSize(width: 1920, height: 1080),
                    isMain: true
                ),
                ScreenDisplayInfo(
                    displayID: "display-2",
                    size: ScreenCaptureSize(width: 2560, height: 1440)
                )
            ],
            windows: [
                ScreenWindowInfo(
                    windowID: "window-1",
                    size: ScreenCaptureSize(width: 800, height: 600)
                )
            ]
        )
        let windowBackend = RecordingManagedWindowBackend()
        let coordinator = ExclusiveInteractionCoordinator()
        let captureService = ScreenCaptureService(
            capabilityID: capability,
            statusAdapter: statusAdapter,
            backend: captureBackend,
            exclusiveCoordinator: coordinator
        )
        let windowRegistry = ManagedWindowRegistry(
            capabilityID: capability,
            statusAdapter: statusAdapter,
            backend: windowBackend,
            exclusiveCoordinator: coordinator
        )
        return Fixture(
            capability: capability,
            provider: provider,
            statusAdapter: statusAdapter,
            clock: clock,
            captureBackend: captureBackend,
            windowBackend: windowBackend,
            coordinator: coordinator,
            captureService: captureService,
            windowRegistry: windowRegistry,
            counter: ResourceCounter()
        )
    }

    /// 创建窗口并在 ResourceCounter 中登记（测试侧记账）。
    private func trackedCreate(
        _ fixture: Fixture, width: Int = 640, height: Int = 480
    ) throws -> ManagedWindowToken {
        let token = try fixture.windowRegistry.createWindow(width: width, height: height)
        fixture.counter.acquire(.window, identifier: token.rawValue)
        return token
    }

    /// 关闭窗口并在 ResourceCounter 中核销（窗口确被关闭时）。
    @discardableResult
    private func trackedClose(
        _ fixture: Fixture, token: ManagedWindowToken
    ) throws -> Bool {
        let closed = try fixture.windowRegistry.closeWindow(token: token)
        if closed {
            fixture.counter.release(.window, identifier: token.rawValue)
        }
        return closed
    }

    // MARK: 权限门禁

    func testCaptureAndWindowCreationDeniedForEveryNonGrantedStatus() async throws {
        for status in [
            LifecyclePermissionStatus.denied, .notDetermined, .restricted
        ] {
            let fixture = try makeFixture(status: status)

            do {
                _ = try await fixture.captureService.listDisplays()
                XCTFail("状态 \(status) 必须拒绝枚举")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .permissionDenied)
            }

            do {
                _ = try await fixture.captureService.captureFrame(
                    target: .display(id: "display-1"), holderID: "session-a"
                )
                XCTFail("状态 \(status) 必须拒绝采集")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .permissionDenied)
            }

            do {
                _ = try fixture.captureService.acquireExclusive(holderID: "session-a")
                XCTFail("状态 \(status) 必须拒绝获取独占")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .permissionDenied)
            }

            do {
                _ = try fixture.windowRegistry.createWindow(width: 640, height: 480)
                XCTFail("状态 \(status) 必须拒绝建窗")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .permissionDenied)
            }

            XCTAssertEqual(fixture.captureBackend.totalCallCount, 0, "拒绝时后端零调用")
            XCTAssertEqual(fixture.windowBackend.createCallCount, 0, "拒绝时后端零调用")
            XCTAssertFalse(fixture.coordinator.isHeld, "拒绝时不得占用独占")
            XCTAssertEqual(fixture.windowRegistry.activeWindowCount, 0)
            assertNoLeaks(fixture.counter)
        }
    }

    // MARK: 枚举与采集元数据

    func testEnumerationAndCaptureReturnMetadataWithVirtualClockTimestamps() async throws {
        let fixture = try makeFixture()

        let displays = try await fixture.captureService.listDisplays()
        XCTAssertEqual(displays.map(\.displayID), ["display-1", "display-2"])
        XCTAssertEqual(displays.first?.size, ScreenCaptureSize(width: 1920, height: 1080))
        XCTAssertEqual(displays.first?.isMain, true)

        let windows = try await fixture.captureService.listWindows()
        XCTAssertEqual(windows.map(\.windowID), ["window-1"])
        XCTAssertEqual(windows.first?.size, ScreenCaptureSize(width: 800, height: 600))

        fixture.clock.advance(byMilliseconds: 1500)
        let displayFrame = try await fixture.captureService.captureFrame(
            target: .display(id: "display-1"), holderID: "session-a"
        )
        XCTAssertEqual(displayFrame.target, .display(id: "display-1"))
        XCTAssertEqual(displayFrame.displayID, "display-1")
        XCTAssertNil(displayFrame.windowID)
        XCTAssertEqual(displayFrame.width, 1920)
        XCTAssertEqual(displayFrame.height, 1080)
        XCTAssertEqual(displayFrame.capturedAtMilliseconds, 1500)
        XCTAssertFalse(fixture.coordinator.isHeld, "单帧临时独占采集后必须释放")

        fixture.clock.advance(byMilliseconds: 500)
        let windowFrame = try await fixture.captureService.captureFrame(
            target: .window(id: "window-1"), holderID: "session-a"
        )
        XCTAssertEqual(windowFrame.windowID, "window-1")
        XCTAssertNil(windowFrame.displayID)
        XCTAssertEqual(windowFrame.width, 800)
        XCTAssertEqual(windowFrame.capturedAtMilliseconds, 2000)
        XCTAssertFalse(fixture.coordinator.isHeld)

        XCTAssertEqual(fixture.captureBackend.listDisplaysCalls, 1)
        XCTAssertEqual(fixture.captureBackend.listWindowsCalls, 1)
        XCTAssertEqual(fixture.captureBackend.captureCallCount, 2)
        assertNoLeaks(fixture.counter)
    }

    // MARK: 后端失败

    func testBackendCaptureFailurePropagatesAndLeavesNoExclusiveOccupancy() async throws {
        let fixture = try makeFixture()
        fixture.captureBackend.fail(
            with: PluginError.dependencyUnavailable("fake capture backend down")
        )

        do {
            _ = try await fixture.captureService.captureFrame(
                target: .display(id: "display-1"), holderID: "session-a"
            )
            XCTFail("后端失败必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable, "后端错误结构化透传")
        }
        XCTAssertFalse(fixture.coordinator.isHeld, "失败不得残留独占占用")
        XCTAssertEqual(fixture.captureBackend.captureCallCount, 1)

        // 临时独占路径：失败后立即占用归零，同持有者可重新采集。
        fixture.captureBackend.fail(with: nil)
        let frame = try await fixture.captureService.captureFrame(
            target: .display(id: "display-1"), holderID: "session-a"
        )
        XCTAssertEqual(frame.displayID, "display-1")
        XCTAssertFalse(fixture.coordinator.isHeld)

        // 显式会话路径：失败不强制释放持有者自己的会话。
        let token = try fixture.captureService.acquireExclusive(holderID: "session-a")
        fixture.captureBackend.fail(
            with: PluginError.dependencyUnavailable("fake capture backend down")
        )
        do {
            _ = try await fixture.captureService.captureFrame(
                target: .display(id: "display-1"), holderID: "session-a"
            )
            XCTFail("后端失败必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }
        XCTAssertTrue(fixture.coordinator.isTokenActive(token), "显式会话失败后仍由持有者掌控")
        XCTAssertTrue(fixture.captureService.releaseExclusive(token: token))
        XCTAssertFalse(fixture.coordinator.isHeld)
        assertNoLeaks(fixture.counter)
    }

    // MARK: 独占协调

    func testExplicitExclusiveRejectsSecondHolderAndAllowsReacquireAfterRelease() throws {
        let fixture = try makeFixture()

        let first = try fixture.captureService.acquireExclusive(holderID: "holder-a")
        XCTAssertTrue(fixture.coordinator.isTokenActive(first))
        XCTAssertEqual(fixture.coordinator.currentHolderID, "holder-a")

        // 同持有者幂等复用既有令牌。
        let again = try fixture.captureService.acquireExclusive(holderID: "holder-a")
        XCTAssertEqual(again, first)

        // 第二持有者：结构化繁忙拒绝，不排队。
        do {
            _ = try fixture.captureService.acquireExclusive(holderID: "holder-b")
            XCTFail("独占被占用时第二持有者必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(error.retry, .afterUserAction)
        }
        XCTAssertEqual(fixture.coordinator.currentHolderID, "holder-a")

        XCTAssertTrue(fixture.captureService.releaseExclusive(token: first))
        XCTAssertFalse(fixture.captureService.releaseExclusive(token: first), "重复释放无副作用")
        XCTAssertFalse(fixture.coordinator.isHeld)

        let second = try fixture.captureService.acquireExclusive(holderID: "holder-b")
        XCTAssertNotEqual(second.id, first.id, "释放后签发新令牌，旧令牌不复用")
        XCTAssertTrue(fixture.captureService.releaseExclusive(token: second))
        assertNoLeaks(fixture.counter)
    }

    func testCaptureByOtherHolderWhileExclusiveHeldIsBusyAndSkipsBackend() async throws {
        let fixture = try makeFixture()
        let token = try fixture.captureService.acquireExclusive(holderID: "holder-a")
        let callsBefore = fixture.captureBackend.captureCallCount

        do {
            _ = try await fixture.captureService.captureFrame(
                target: .display(id: "display-1"), holderID: "holder-b"
            )
            XCTFail("独占被占用时其他持有者采集必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(error.retry, .afterUserAction)
        }
        XCTAssertEqual(fixture.captureBackend.captureCallCount, callsBefore, "繁忙拒绝不得触达后端")

        XCTAssertTrue(fixture.captureService.releaseExclusive(token: token))
        let frame = try await fixture.captureService.captureFrame(
            target: .display(id: "display-1"), holderID: "holder-b"
        )
        XCTAssertEqual(frame.displayID, "display-1")
        XCTAssertFalse(fixture.coordinator.isHeld, "临时独占在单帧后释放")
        assertNoLeaks(fixture.counter)
    }

    func testConcurrentExclusiveAcquireHasExactlyOneWinner() async throws {
        let fixture = try makeFixture()

        let results = await withTaskGroup(
            of: Result<ExclusiveCaptureToken, PluginError>.self
        ) { group in
            for index in 0..<16 {
                group.addTask {
                    do {
                        let token = try fixture.captureService.acquireExclusive(
                            holderID: "holder-\(index)"
                        )
                        return .success(token)
                    } catch let error as PluginError {
                        return .failure(error)
                    } catch {
                        return .failure(
                            PluginError.dependencyUnavailable("unexpected error type")
                        )
                    }
                }
            }
            var collected: [Result<ExclusiveCaptureToken, PluginError>] = []
            for await result in group { collected.append(result) }
            return collected
        }

        let successes = results.compactMap { try? $0.get() }
        XCTAssertEqual(successes.count, 1, "并发获取独占必须有且仅有一个赢家")
        let failures = results.filter { if case .failure = $0 { return true }; return false }
        XCTAssertEqual(failures.count, 15)
        for failure in failures {
            if case .failure(let error) = failure {
                XCTAssertEqual(error.kind, .invalidState)
                XCTAssertEqual(error.retry, .afterUserAction)
            }
        }

        let winner = try XCTUnwrap(successes.first)
        XCTAssertTrue(fixture.coordinator.isTokenActive(winner))
        XCTAssertTrue(fixture.captureService.releaseExclusive(token: winner))
        let next = try fixture.captureService.acquireExclusive(holderID: "after-race")
        XCTAssertTrue(fixture.captureService.releaseExclusive(token: next))
        assertNoLeaks(fixture.counter)
    }

    // MARK: 受管窗口

    func testWindowCreateCloseIdempotentWithSingleBackendClose() throws {
        let fixture = try makeFixture()

        let first = try trackedCreate(fixture)
        let second = try trackedCreate(fixture, width: 320, height: 240)
        XCTAssertEqual(fixture.windowRegistry.activeWindowCount, 2)
        XCTAssertTrue(fixture.windowRegistry.isWindowActive(first))
        XCTAssertEqual(
            Set(fixture.windowRegistry.activeWindowTokens().map(\.rawValue)),
            [first.rawValue, second.rawValue]
        )

        // 作用域跟踪令牌形态（宿主组装侧登记用）。
        let tracked = try fixture.windowRegistry.trackedToken(for: first)
        XCTAssertEqual(tracked.kind, .window)
        XCTAssertEqual(tracked.identifier, first.rawValue)

        XCTAssertTrue(try trackedClose(fixture, token: first))
        XCTAssertEqual(fixture.windowBackend.closeCallCount, 1, "后端只关一次")
        XCTAssertFalse(fixture.windowRegistry.isWindowActive(first))

        XCTAssertFalse(try trackedClose(fixture, token: first), "重复关闭幂等无副作用")
        XCTAssertEqual(fixture.windowBackend.closeCallCount, 1)

        let unknown = try ManagedWindowToken("window-never-registered")
        XCTAssertFalse(try fixture.windowRegistry.closeWindow(token: unknown))
        XCTAssertEqual(fixture.windowBackend.closeCallCount, 1, "未知令牌不得触达后端")

        XCTAssertTrue(try trackedClose(fixture, token: second))
        XCTAssertEqual(fixture.windowBackend.closeCallCount, 2)
        XCTAssertEqual(fixture.windowRegistry.activeWindowCount, 0)
        assertNoLeaks(fixture.counter)
    }

    func testWindowCreateFailureAndInvalidSizeLeaveNoRegistration() throws {
        let fixture = try makeFixture()
        fixture.windowBackend.failCreate(
            with: PluginError.dependencyUnavailable("fake create backend down")
        )

        do {
            _ = try fixture.windowRegistry.createWindow(width: 640, height: 480)
            XCTFail("后端创建失败必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }
        XCTAssertEqual(fixture.windowRegistry.activeWindowCount, 0, "失败不得残留登记")
        XCTAssertEqual(fixture.windowBackend.createCallCount, 1)

        // 非法尺寸在触达后端前拒绝。
        do {
            _ = try fixture.windowRegistry.createWindow(width: 0, height: 480)
            XCTFail("非法尺寸必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.windowBackend.createCallCount, 1, "非法尺寸不得触达后端")

        fixture.windowBackend.failCreate(with: nil)
        let token = try trackedCreate(fixture)
        XCTAssertTrue(try trackedClose(fixture, token: token))
        assertNoLeaks(fixture.counter)
    }

    func testWindowBackendCloseFailureStillDeregistersWithoutRetry() throws {
        let fixture = try makeFixture()
        let token = try trackedCreate(fixture)
        fixture.windowBackend.failClose(
            with: PluginError.dependencyUnavailable("fake close backend down")
        )

        do {
            _ = try fixture.windowRegistry.closeWindow(token: token)
            XCTFail("后端关闭失败必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }
        XCTAssertFalse(fixture.windowRegistry.isWindowActive(token), "登记已移除，不残留")
        XCTAssertEqual(fixture.windowBackend.closeCallCount, 1)

        // 幂等重试：无登记即无副作用，后端不二次关闭。
        XCTAssertFalse(try fixture.windowRegistry.closeWindow(token: token))
        XCTAssertEqual(fixture.windowBackend.closeCallCount, 1)

        fixture.counter.release(.window, identifier: token.rawValue)
        assertNoLeaks(fixture.counter)
    }

    func testWindowCloseReleasesLinkedExclusive() throws {
        let fixture = try makeFixture()
        let window = try trackedCreate(fixture)
        let token = try fixture.captureService.acquireExclusive(
            holderID: window.rawValue, windowToken: window
        )
        XCTAssertTrue(fixture.coordinator.isTokenActive(token))

        do {
            _ = try fixture.captureService.acquireExclusive(holderID: "holder-b")
            XCTFail("关联窗口持有独占时其他持有者必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        XCTAssertTrue(try trackedClose(fixture, token: window))
        XCTAssertFalse(fixture.coordinator.isHeld, "窗口关闭连带释放独占")
        XCTAssertFalse(fixture.coordinator.isTokenActive(token))
        XCTAssertEqual(fixture.windowBackend.closeCallCount, 1)

        let next = try fixture.captureService.acquireExclusive(holderID: "holder-b")
        XCTAssertTrue(fixture.captureService.releaseExclusive(token: next))
        assertNoLeaks(fixture.counter)
    }

    // MARK: 撤回与整体失效

    func testRevocationClosesAllWindowsReleasesExclusiveAndRejectsFurtherWork() async throws {
        let fixture = try makeFixture()
        let first = try trackedCreate(fixture)
        let second = try trackedCreate(fixture, width: 320, height: 240)
        let token = try fixture.captureService.acquireExclusive(
            holderID: first.rawValue, windowToken: first
        )
        let captureCallsBefore = fixture.captureBackend.captureCallCount

        // 撤回：供给方同步推送，两个服务同步完成失效。
        fixture.provider.update(.denied, for: fixture.capability)

        XCTAssertTrue(fixture.windowRegistry.isInvalidated)
        XCTAssertTrue(fixture.captureService.isInvalidated)
        XCTAssertEqual(fixture.windowRegistry.activeWindowCount, 0)
        XCTAssertEqual(fixture.windowBackend.closeCallCount, 2, "全部窗口被关闭且各关一次")
        XCTAssertFalse(fixture.windowRegistry.isWindowActive(first))
        XCTAssertFalse(fixture.windowRegistry.isWindowActive(second))
        XCTAssertFalse(fixture.coordinator.isHeld, "独占连带释放")
        XCTAssertFalse(fixture.coordinator.isTokenActive(token))

        do {
            _ = try fixture.windowRegistry.createWindow(width: 640, height: 480)
            XCTFail("撤回后必须拒绝建窗")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        do {
            _ = try await fixture.captureService.captureFrame(
                target: .display(id: "display-1"), holderID: "holder-a"
            )
            XCTFail("撤回后必须拒绝采集")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(fixture.captureBackend.captureCallCount, captureCallsBefore)

        fixture.counter.release(.window, identifier: first.rawValue)
        fixture.counter.release(.window, identifier: second.rawValue)
        assertNoLeaks(fixture.counter)
    }

    func testInvalidateAllOnBothServicesClosesWindowsAndIsIdempotent() async throws {
        let fixture = try makeFixture()
        let window = try trackedCreate(fixture)
        _ = try fixture.captureService.acquireExclusive(holderID: "holder-x")

        XCTAssertEqual(fixture.captureService.invalidateAll(), 1, "释放当前独占")
        XCTAssertTrue(fixture.captureService.isInvalidated)
        XCTAssertFalse(fixture.coordinator.isHeld)

        XCTAssertEqual(fixture.windowRegistry.invalidateAll(), 1, "关闭全部活跃窗口")
        XCTAssertTrue(fixture.windowRegistry.isInvalidated)
        XCTAssertEqual(fixture.windowBackend.closeCallCount, 1)
        XCTAssertEqual(fixture.windowRegistry.activeWindowCount, 0)

        // 幂等：再次失效不重复关闭后端窗口。
        XCTAssertEqual(fixture.captureService.invalidateAll(), 0)
        XCTAssertEqual(fixture.windowRegistry.invalidateAll(), 0)
        XCTAssertEqual(fixture.windowBackend.closeCallCount, 1)

        do {
            _ = try fixture.windowRegistry.createWindow(width: 640, height: 480)
            XCTFail("失效后必须拒绝建窗")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        do {
            _ = try await fixture.captureService.listDisplays()
            XCTFail("失效后必须拒绝枚举")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        fixture.counter.release(.window, identifier: window.rawValue)
        assertNoLeaks(fixture.counter)
    }
}
