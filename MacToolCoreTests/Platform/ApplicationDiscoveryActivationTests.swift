//
// ApplicationDiscoveryActivationTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T27-05 应用发现、上下文与激活原语单元测试：
// - 授权后枚举确定性排序、按 bundleID/进程标识查询命中与未命中、
//   前台快照（含无前台应用的 nil 情形）；
// - 激活成功返回激活后重新查询的快照且后端调用次数准确；激活目标
//   不存在/激活后失效结构化报错且不残留状态；
// - 未获批/非 granted 时查询与激活分别拒绝且后端零调用；畸形目标
//   拒绝不触达后端；后端失败结构化透传；
// - 撤回/invalidateAll() 后整体粘性失效且失效优先于权限错误；
// - 每个测试结束以 ResourceCounter 断言资源归零。
// 全部经假后端驱动，严禁真实应用查询/激活、真实睡眠与系统界面框架调用。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import XCTest

// MARK: - 假供给

/// 内存权限状态供给：支持同步推送变化（模拟系统撤回/授予）。
final class FakeApplicationPermissionProvider: PermissionStatusProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [CapabilityID: LifecyclePermissionStatus]
    private var observers: [(id: UUID, handler: @Sendable (PermissionStatusSnapshot) -> Void)] = []

    init(initial: [CapabilityID: LifecyclePermissionStatus] = [:]) {
        self.statuses = initial
    }

    func currentStatus(for capabilityID: CapabilityID) -> LifecyclePermissionStatus {
        lock.lock()
        defer { lock.unlock() }
        return statuses[capabilityID] ?? .notDetermined
    }

    func observeStatusChanges(
        _ handler: @escaping @Sendable (PermissionStatusSnapshot) -> Void
    ) -> PermissionStatusObservation {
        let id = UUID()
        lock.lock()
        observers.append((id: id, handler: handler))
        lock.unlock()
        return PermissionStatusObservation { [weak self] in
            self?.removeObserver(id)
        }
    }

    /// 更新状态并同步推送（模拟系统撤回或授予）。
    func update(_ status: LifecyclePermissionStatus, for capabilityID: CapabilityID) {
        lock.lock()
        statuses[capabilityID] = status
        let handlers = observers.map { $0.handler }
        lock.unlock()
        let snapshot = PermissionStatusSnapshot(capabilityID: capabilityID, status: status)
        for handler in handlers { handler(snapshot) }
    }

    private func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeAll { $0.id == id }
        lock.unlock()
    }
}

// MARK: - 假应用目录后端

/// 记录调用的假应用目录后端：内存应用表、激活状态迁移，
/// 可注入 PluginError 或原始错误失败，并可模拟激活后目标消失。
final class RecordingApplicationDirectoryBackend: ApplicationDirectoryBackend, @unchecked Sendable {
    private enum FailureMode {
        case none
        case plugin(PluginError)
        case raw
    }

    private let lock = NSLock()
    private var applications: [ApplicationInfo]
    private var failureMode: FailureMode = .none
    private var disappearingKeys: Set<String> = []
    private var listCallCount = 0
    private var queryCallCount = 0
    private var activateCallCount = 0
    private var frontmostCallCount = 0
    private var queriedTargetsStorage: [ApplicationActivationTarget] = []
    private var activatedTargetsStorage: [ApplicationActivationTarget] = []

    /// 后端为未运行应用分配的（假）进程标识。
    static let assignedProcessIdentifier: Int32 = 4321

    init(applications: [ApplicationInfo]) {
        self.applications = applications
    }

    /// 枚举调用次数（含失败尝试）。
    var listCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return listCallCount
    }

    /// 按目标查询调用次数（含失败尝试）。
    var queryCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return queryCallCount
    }

    /// 激活调用次数（含失败尝试）。
    var activateCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return activateCallCount
    }

    /// 前台查询调用次数（含失败尝试）。
    var frontmostCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return frontmostCallCount
    }

    /// 全部后端调用次数。
    var totalCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return listCallCount + queryCallCount + activateCallCount + frontmostCallCount
    }

    /// 实际被查询的目标（按调用序）。
    var queriedTargets: [ApplicationActivationTarget] {
        lock.lock()
        defer { lock.unlock() }
        return queriedTargetsStorage
    }

    /// 实际被激活的目标（按调用序）。
    var activatedTargets: [ApplicationActivationTarget] {
        lock.lock()
        defer { lock.unlock() }
        return activatedTargetsStorage
    }

    /// 当前内存应用表（不计数的测试窥视口）。
    func peekApplications() -> [ApplicationInfo] {
        lock.lock()
        defer { lock.unlock() }
        return applications
    }

    /// 替换内存应用表（不计数的测试设置口）。
    func setApplications(_ applications: [ApplicationInfo]) {
        lock.lock()
        defer { lock.unlock() }
        self.applications = applications
    }

    /// 注入/清除 PluginError 失败。
    func fail(with error: PluginError?) {
        lock.lock()
        defer { lock.unlock() }
        failureMode = error.map(FailureMode.plugin) ?? .none
    }

    /// 注入非 PluginError 的原始错误失败（服务应收敛为 dependencyUnavailable）。
    func failWithRawError() {
        lock.lock()
        defer { lock.unlock() }
        failureMode = .raw
    }

    /// 标记：下次激活该目标时应用先消失（模拟激活后复查未命中）。
    func markDisappearing(_ target: ApplicationActivationTarget) {
        lock.lock()
        defer { lock.unlock() }
        disappearingKeys.insert(Self.key(for: target))
    }

    private static func key(for target: ApplicationActivationTarget) -> String {
        switch target {
        case .bundleID(let bundleID): return "b:\(bundleID)"
        case .processIdentifier(let pid): return "p:\(pid)"
        }
    }

    private func index(matching target: ApplicationActivationTarget) -> Int? {
        switch target {
        case .bundleID(let bundleID):
            return applications.firstIndex { $0.bundleID == bundleID }
        case .processIdentifier(let pid):
            return applications.firstIndex { $0.processIdentifier == pid }
        }
    }

    private func failureToThrow() -> Error? {
        switch failureMode {
        case .none: return nil
        case .plugin(let error): return error
        case .raw:
            return NSError(
                domain: "RecordingApplicationDirectoryBackend", code: -1, userInfo: nil
            )
        }
    }

    func listApplications() async throws -> [ApplicationInfo] {
        lock.lock()
        listCallCount += 1
        let failure = failureToThrow()
        let current = applications
        lock.unlock()
        if let failure { throw failure }
        return current
    }

    func application(
        for target: ApplicationActivationTarget
    ) async throws -> ApplicationInfo? {
        lock.lock()
        queryCallCount += 1
        queriedTargetsStorage.append(target)
        let failure = failureToThrow()
        let found = index(matching: target).map { applications[$0] }
        lock.unlock()
        if let failure { throw failure }
        return found
    }

    func activate(target: ApplicationActivationTarget) async throws {
        lock.lock()
        activateCallCount += 1
        activatedTargetsStorage.append(target)
        let failure = failureToThrow()
        if let failure {
            lock.unlock()
            throw failure
        }
        guard let targetIndex = index(matching: target) else {
            lock.unlock()
            throw PluginError.dependencyUnavailable(
                "fake backend 未找到目标：\(target.kindName)=\(target.identifierValue)"
            )
        }
        if disappearingKeys.remove(Self.key(for: target)) != nil {
            applications.remove(at: targetIndex)
            lock.unlock()
            return
        }
        for index in applications.indices {
            let app = applications[index]
            applications[index] = ApplicationInfo(
                bundleID: app.bundleID,
                displayName: app.displayName,
                processIdentifier: app.processIdentifier,
                isRunning: app.isRunning,
                isForeground: false
            )
        }
        let current = applications[targetIndex]
        applications[targetIndex] = ApplicationInfo(
            bundleID: current.bundleID,
            displayName: current.displayName,
            processIdentifier: current.processIdentifier
                ?? Self.assignedProcessIdentifier,
            isRunning: true,
            isForeground: true
        )
        lock.unlock()
    }

    func frontmostApplication() async throws -> ApplicationInfo? {
        lock.lock()
        frontmostCallCount += 1
        let failure = failureToThrow()
        let frontmost = applications.first { $0.isForeground }
        lock.unlock()
        if let failure { throw failure }
        return frontmost
    }
}

// MARK: - 测试

final class ApplicationDiscoveryActivationTests: XCTestCase {
    // MARK: 夹具

    private struct Fixture {
        let provider: FakeApplicationPermissionProvider
        let statusAdapter: SystemPermissionStateAdapter
        let backend: RecordingApplicationDirectoryBackend
        let service: ApplicationDirectoryService
        let counter: ResourceCounter
    }

    /// 未排序存储的应用表：alpha（运行中且前台）、middle/zeta（未运行）。
    private func defaultApplications() -> [ApplicationInfo] {
        [
            ApplicationInfo(
                bundleID: "com.example.zeta", displayName: "Zeta"
            ),
            ApplicationInfo(
                bundleID: "com.example.alpha", displayName: "Alpha",
                processIdentifier: 202, isRunning: true, isForeground: true
            ),
            ApplicationInfo(
                bundleID: "com.example.middle", displayName: "Middle"
            )
        ]
    }

    private func makeFixture(
        observeApproved: Bool = true,
        activateApproved: Bool = true,
        observeStatus: LifecyclePermissionStatus = .granted,
        activateStatus: LifecyclePermissionStatus = .granted,
        applications: [ApplicationInfo]? = nil
    ) throws -> Fixture {
        let provider = FakeApplicationPermissionProvider(initial: [
            ApplicationCapability.observe: observeStatus,
            ApplicationCapability.activate: activateStatus
        ])
        let statusAdapter = SystemPermissionStateAdapter(provider: provider)
        let backend = RecordingApplicationDirectoryBackend(
            applications: applications ?? defaultApplications()
        )
        var approved: Set<CapabilityID> = []
        if observeApproved { approved.insert(ApplicationCapability.observe) }
        if activateApproved { approved.insert(ApplicationCapability.activate) }
        let service = ApplicationDirectoryService(
            statusAdapter: statusAdapter,
            approvedCapabilities: approved,
            backend: backend
        )
        return Fixture(
            provider: provider,
            statusAdapter: statusAdapter,
            backend: backend,
            service: service,
            counter: ResourceCounter()
        )
    }

    /// 断言异步操作抛出指定 kind 的 PluginError。
    private func expectPluginErrorKind(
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

    /// 断言同步构造抛出 invalidState。
    private func expectInvalidStateConstruction(
        _ operation: () throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            try operation()
            XCTFail("非法构造必须抛出 invalidState", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState, file: file, line: line)
        } catch {
            XCTFail("必须抛出 PluginError，实际为 \(error)", file: file, line: line)
        }
    }

    // MARK: 能力常量与目标构造

    func testCapabilityConstantsHaveExpectedRawValues() throws {
        XCTAssertEqual(ApplicationCapability.observe.rawValue, "application.observe")
        XCTAssertEqual(ApplicationCapability.activate.rawValue, "application.activate")
        XCTAssertEqual(
            Set(ApplicationCapability.supported),
            [ApplicationCapability.observe, ApplicationCapability.activate]
        )
        XCTAssertTrue(ApplicationCapability.isSupported(ApplicationCapability.observe))
        XCTAssertTrue(ApplicationCapability.isSupported(ApplicationCapability.activate))
        XCTAssertFalse(
            ApplicationCapability.isSupported(try CapabilityID("window.capture"))
        )
        assertNoLeaks(ResourceCounter())
    }

    func testActivationTargetValidatedConstructionAndKindAccessors() throws {
        let byBundle = try ApplicationActivationTarget(
            bundleID: " com.example.alpha "
        )
        XCTAssertEqual(byBundle, .bundleID("com.example.alpha"))
        XCTAssertEqual(byBundle.kindName, "bundleID")
        XCTAssertEqual(byBundle.identifierValue, "com.example.alpha")
        XCTAssertEqual(byBundle.targetBundleID, "com.example.alpha")
        XCTAssertNil(byBundle.targetProcessIdentifier)

        let byProcess = try ApplicationActivationTarget(processIdentifier: 123)
        XCTAssertEqual(byProcess, .processIdentifier(123))
        XCTAssertEqual(byProcess.kindName, "processIdentifier")
        XCTAssertEqual(byProcess.identifierValue, "123")
        XCTAssertEqual(byProcess.targetProcessIdentifier, 123)
        XCTAssertNil(byProcess.targetBundleID)

        expectInvalidStateConstruction {
            _ = try ApplicationActivationTarget(bundleID: "")
        }
        expectInvalidStateConstruction {
            _ = try ApplicationActivationTarget(bundleID: "   ")
        }
        expectInvalidStateConstruction {
            _ = try ApplicationActivationTarget(bundleID: "com.example.alpha beta")
        }
        expectInvalidStateConstruction {
            _ = try ApplicationActivationTarget(processIdentifier: 0)
        }
        expectInvalidStateConstruction {
            _ = try ApplicationActivationTarget(processIdentifier: -1)
        }
        assertNoLeaks(ResourceCounter())
    }

    // MARK: 枚举与查询

    func testListApplicationsIsDeterministicallySorted() async throws {
        let fixture = try makeFixture()

        let applications = try await fixture.service.listApplications()
        XCTAssertEqual(
            applications.map(\.bundleID),
            ["com.example.alpha", "com.example.middle", "com.example.zeta"]
        )
        let alpha = try XCTUnwrap(applications.first)
        XCTAssertEqual(alpha.displayName, "Alpha")
        XCTAssertEqual(alpha.processIdentifier, 202)
        XCTAssertTrue(alpha.isRunning)
        XCTAssertTrue(alpha.isForeground)
        XCTAssertEqual(fixture.backend.listCalls, 1)
        XCTAssertEqual(fixture.backend.totalCallCount, 1)

        let again = try await fixture.service.listApplications()
        XCTAssertEqual(again, applications, "重复枚举结果必须确定一致")
        XCTAssertEqual(fixture.backend.listCalls, 2)
        assertNoLeaks(fixture.counter)
    }

    func testListRunningApplicationsFiltersInstalledList() async throws {
        let fixture = try makeFixture()

        let running = try await fixture.service.listRunningApplications()
        XCTAssertEqual(running.map(\.bundleID), ["com.example.alpha"])
        XCTAssertTrue(running.allSatisfy(\.isRunning))
        XCTAssertEqual(fixture.backend.listCalls, 1)
        assertNoLeaks(fixture.counter)
    }

    func testQueryByBundleIDAndProcessIdentifierHits() async throws {
        let fixture = try makeFixture()

        let byBundle = try await fixture.service.application(
            for: .bundleID("com.example.alpha")
        )
        let byProcess = try await fixture.service.application(
            for: .processIdentifier(202)
        )
        XCTAssertEqual(byBundle, byProcess)
        XCTAssertEqual(byBundle.bundleID, "com.example.alpha")
        XCTAssertEqual(byBundle.displayName, "Alpha")
        XCTAssertEqual(fixture.backend.queryCalls, 2)
        XCTAssertEqual(
            fixture.backend.queriedTargets,
            [.bundleID("com.example.alpha"), .processIdentifier(202)]
        )
        assertNoLeaks(fixture.counter)
    }

    func testQueryMissIsDependencyUnavailableAndNamesTargetKind() async throws {
        let fixture = try makeFixture()

        do {
            _ = try await fixture.service.application(
                for: .bundleID("com.example.ghost")
            )
            XCTFail("bundleID 未命中必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertTrue(error.message.contains("bundleID"), "错误须注明目标类型")
            XCTAssertTrue(error.message.contains("com.example.ghost"))
        }

        do {
            _ = try await fixture.service.application(for: .processIdentifier(9999))
            XCTFail("进程标识未命中必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertTrue(
                error.message.contains("processIdentifier"), "错误须注明目标类型"
            )
            XCTAssertTrue(error.message.contains("9999"))
        }

        XCTAssertEqual(fixture.backend.queryCalls, 2)
        assertNoLeaks(fixture.counter)
    }

    func testFrontmostApplicationSnapshotAndNilWhenNoForeground() async throws {
        let fixture = try makeFixture()
        let frontmostOptional = try await fixture.service.frontmostApplication()
        let frontmost = try XCTUnwrap(frontmostOptional)
        XCTAssertEqual(frontmost.bundleID, "com.example.alpha")
        XCTAssertTrue(frontmost.isForeground)
        XCTAssertEqual(frontmost.processIdentifier, 202)
        XCTAssertEqual(fixture.backend.frontmostCalls, 1)
        assertNoLeaks(fixture.counter)

        let noForeground = try makeFixture(applications: [
            ApplicationInfo(bundleID: "com.example.alpha", displayName: "Alpha"),
            ApplicationInfo(bundleID: "com.example.zeta", displayName: "Zeta")
        ])
        let none = try await noForeground.service.frontmostApplication()
        XCTAssertNil(none, "无前台应用时合法返回 nil")
        XCTAssertEqual(noForeground.backend.frontmostCalls, 1)
        assertNoLeaks(noForeground.counter)
    }

    // MARK: 激活

    func testActivateByBundleIDReturnsPostActivationSnapshotWithExactCalls() async throws {
        let fixture = try makeFixture()

        let snapshot = try await fixture.service.activate(
            target: .bundleID("com.example.middle")
        )
        XCTAssertEqual(snapshot.bundleID, "com.example.middle")
        XCTAssertEqual(snapshot.displayName, "Middle")
        XCTAssertTrue(snapshot.isRunning, "激活后快照应为运行中")
        XCTAssertTrue(snapshot.isForeground, "激活后快照应为前台")
        XCTAssertEqual(
            snapshot.processIdentifier,
            RecordingApplicationDirectoryBackend.assignedProcessIdentifier
        )
        XCTAssertEqual(fixture.backend.activateCalls, 1)
        XCTAssertEqual(fixture.backend.queryCalls, 1, "激活成功后须重新查询快照")
        XCTAssertEqual(fixture.backend.listCalls, 0)
        XCTAssertEqual(fixture.backend.frontmostCalls, 0)
        XCTAssertEqual(
            fixture.backend.activatedTargets, [.bundleID("com.example.middle")]
        )
        XCTAssertEqual(
            fixture.backend.queriedTargets, [.bundleID("com.example.middle")]
        )

        let frontmost = try await fixture.service.frontmostApplication()
        XCTAssertEqual(frontmost, snapshot, "激活后前台应为目标应用")
        XCTAssertFalse(fixture.service.isInvalidated)
        assertNoLeaks(fixture.counter)
    }

    func testActivateByProcessIdentifierReturnsSnapshot() async throws {
        let fixture = try makeFixture()

        let snapshot = try await fixture.service.activate(
            target: .processIdentifier(202)
        )
        XCTAssertEqual(snapshot.bundleID, "com.example.alpha")
        XCTAssertEqual(snapshot.processIdentifier, 202)
        XCTAssertTrue(snapshot.isForeground)
        XCTAssertEqual(fixture.backend.activateCalls, 1)
        XCTAssertEqual(fixture.backend.queryCalls, 1)
        XCTAssertEqual(
            fixture.backend.activatedTargets, [.processIdentifier(202)]
        )
        assertNoLeaks(fixture.counter)
    }

    func testActivateMissingTargetStructuredErrorAndServiceStillUsable() async throws {
        let fixture = try makeFixture()

        await expectPluginErrorKind(.dependencyUnavailable) {
            _ = try await fixture.service.activate(
                target: .bundleID("com.example.ghost")
            )
        }
        XCTAssertEqual(fixture.backend.activateCalls, 1)
        XCTAssertEqual(fixture.backend.queryCalls, 0, "激活失败后不得复查快照")
        XCTAssertFalse(fixture.service.isInvalidated, "后端失败不得使服务失效")

        let applications = try await fixture.service.listApplications()
        XCTAssertEqual(applications.count, 3, "失败不残留状态，服务仍可用")
        assertNoLeaks(fixture.counter)
    }

    func testActivateDisappearingTargetFailsOnRequeryAndStaysUsable() async throws {
        let fixture = try makeFixture()
        fixture.backend.markDisappearing(.bundleID("com.example.middle"))

        do {
            _ = try await fixture.service.activate(
                target: .bundleID("com.example.middle")
            )
            XCTFail("激活后目标消失必须抛出")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertTrue(error.message.contains("已失效"))
            XCTAssertTrue(error.message.contains("bundleID"), "错误须注明目标类型")
        }
        XCTAssertEqual(fixture.backend.activateCalls, 1)
        XCTAssertEqual(fixture.backend.queryCalls, 1, "激活后复查恰一次")
        XCTAssertFalse(fixture.service.isInvalidated)

        let applications = try await fixture.service.listApplications()
        XCTAssertEqual(
            applications.map(\.bundleID),
            ["com.example.alpha", "com.example.zeta"],
            "已失效目标不残留在目录中"
        )
        assertNoLeaks(fixture.counter)
    }

    // MARK: 权限门禁

    func testObserveGateDeniesEveryQueryWithoutTouchingBackend() async throws {
        for status in [
            LifecyclePermissionStatus.denied, .notDetermined, .restricted
        ] {
            let fixture = try makeFixture(observeStatus: status)

            await expectPluginErrorKind(.permissionDenied) {
                _ = try await fixture.service.listApplications()
            }
            await expectPluginErrorKind(.permissionDenied) {
                _ = try await fixture.service.listRunningApplications()
            }
            await expectPluginErrorKind(.permissionDenied) {
                _ = try await fixture.service.application(
                    for: .bundleID("com.example.alpha")
                )
            }
            await expectPluginErrorKind(.permissionDenied) {
                _ = try await fixture.service.frontmostApplication()
            }

            XCTAssertEqual(fixture.backend.totalCallCount, 0, "拒绝时后端零调用")
            XCTAssertFalse(
                fixture.service.isInvalidated,
                "初始非 granted 为权限拒绝而非整体失效"
            )
            assertNoLeaks(fixture.counter)
        }

        // 已获批是门禁的另一半：状态 granted 但未获批同样拒绝。
        let unapproved = try makeFixture(observeApproved: false)
        await expectPluginErrorKind(.permissionDenied) {
            _ = try await unapproved.service.listApplications()
        }
        await expectPluginErrorKind(.permissionDenied) {
            _ = try await unapproved.service.application(
                for: .bundleID("com.example.alpha")
            )
        }
        XCTAssertEqual(unapproved.backend.totalCallCount, 0)
        assertNoLeaks(unapproved.counter)
    }

    func testActivateGateRequiresBothCapabilitiesWithoutTouchingBackend() async throws {
        // 仅缺 activate 获批：激活拒绝，查询仍可用。
        let missingApproval = try makeFixture(activateApproved: false)
        await expectPluginErrorKind(.permissionDenied) {
            _ = try await missingApproval.service.activate(
                target: .bundleID("com.example.middle")
            )
        }
        XCTAssertEqual(missingApproval.backend.totalCallCount, 0)
        let queried = try await missingApproval.service.application(
            for: .bundleID("com.example.alpha")
        )
        XCTAssertEqual(queried.bundleID, "com.example.alpha")
        XCTAssertEqual(missingApproval.backend.queryCalls, 1)
        assertNoLeaks(missingApproval.counter)

        // activate 任意非 granted 状态：激活拒绝且后端零调用。
        for status in [
            LifecyclePermissionStatus.denied, .notDetermined, .restricted
        ] {
            let fixture = try makeFixture(activateStatus: status)
            await expectPluginErrorKind(.permissionDenied) {
                _ = try await fixture.service.activate(
                    target: .bundleID("com.example.middle")
                )
            }
            XCTAssertEqual(fixture.backend.totalCallCount, 0, "拒绝时后端零调用")
            assertNoLeaks(fixture.counter)
        }

        // observe 未 granted 时激活同样拒绝（激活另含查询快照复查）。
        let observeDenied = try makeFixture(observeStatus: .denied)
        await expectPluginErrorKind(.permissionDenied) {
            _ = try await observeDenied.service.activate(
                target: .bundleID("com.example.middle")
            )
        }
        XCTAssertEqual(observeDenied.backend.totalCallCount, 0)
        assertNoLeaks(observeDenied.counter)
    }

    func testMalformedTargetsRejectedWithoutTouchingBackend() async throws {
        let fixture = try makeFixture()

        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.application(for: .bundleID(""))
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.application(for: .bundleID("  "))
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.application(for: .processIdentifier(0))
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.application(for: .processIdentifier(-7))
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.activate(target: .bundleID(""))
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.activate(target: .processIdentifier(0))
        }

        XCTAssertEqual(fixture.backend.totalCallCount, 0, "畸形目标不得触达后端")
        XCTAssertFalse(fixture.service.isInvalidated)
        assertNoLeaks(fixture.counter)
    }

    // MARK: 后端失败

    func testBackendFailuresAreStructuredPassthroughWithRawConvergence() async throws {
        let fixture = try makeFixture()

        // PluginError 原样透传（含非 dependencyUnavailable 类别）。
        fixture.backend.fail(
            with: PluginError.quotaExceeded("fake backend quota")
        )
        await expectPluginErrorKind(.quotaExceeded) {
            _ = try await fixture.service.listApplications()
        }

        // 非 PluginError 收敛为 dependencyUnavailable（各入口一致）。
        fixture.backend.failWithRawError()
        await expectPluginErrorKind(.dependencyUnavailable) {
            _ = try await fixture.service.listApplications()
        }
        await expectPluginErrorKind(.dependencyUnavailable) {
            _ = try await fixture.service.application(
                for: .bundleID("com.example.alpha")
            )
        }
        await expectPluginErrorKind(.dependencyUnavailable) {
            _ = try await fixture.service.frontmostApplication()
        }
        await expectPluginErrorKind(.dependencyUnavailable) {
            _ = try await fixture.service.activate(
                target: .bundleID("com.example.middle")
            )
        }
        XCTAssertEqual(fixture.backend.listCalls, 2)
        XCTAssertEqual(fixture.backend.queryCalls, 1)
        XCTAssertEqual(fixture.backend.frontmostCalls, 1)
        XCTAssertEqual(fixture.backend.activateCalls, 1)
        XCTAssertFalse(fixture.service.isInvalidated, "后端失败不得使服务失效")

        fixture.backend.fail(with: nil)
        let applications = try await fixture.service.listApplications()
        XCTAssertEqual(applications.count, 3)
        assertNoLeaks(fixture.counter)
    }

    func testUnavailableBackendIsExplicitlyUnavailable() async throws {
        let provider = FakeApplicationPermissionProvider(initial: [
            ApplicationCapability.observe: .granted,
            ApplicationCapability.activate: .granted
        ])
        let service = ApplicationDirectoryService(
            statusAdapter: SystemPermissionStateAdapter(provider: provider),
            approvedCapabilities: [
                ApplicationCapability.observe, ApplicationCapability.activate
            ],
            backend: UnavailableApplicationDirectoryBackend()
        )

        await expectPluginErrorKind(.dependencyUnavailable) {
            _ = try await service.listApplications()
        }
        await expectPluginErrorKind(.dependencyUnavailable) {
            _ = try await service.frontmostApplication()
        }
        await expectPluginErrorKind(.dependencyUnavailable) {
            _ = try await service.application(for: .bundleID("com.example.alpha"))
        }
        await expectPluginErrorKind(.dependencyUnavailable) {
            _ = try await service.activate(target: .bundleID("com.example.alpha"))
        }
        assertNoLeaks(ResourceCounter())
    }

    func testMalformedBackendMetadataIsRejected() async throws {
        let fixture = try makeFixture(applications: [
            ApplicationInfo(bundleID: "", displayName: "Bad")
        ])
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.listApplications()
        }
        XCTAssertEqual(fixture.backend.listCalls, 1)

        fixture.backend.setApplications([
            ApplicationInfo(
                bundleID: "com.example.bad", displayName: "Bad",
                processIdentifier: -1, isRunning: true
            )
        ])
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.listApplications()
        }
        assertNoLeaks(fixture.counter)
    }

    // MARK: 撤回与整体失效

    func testObserveRevocationInvalidatesStickilyWithPriorityOverPermission() async throws {
        let fixture = try makeFixture()
        _ = try await fixture.service.application(
            for: .bundleID("com.example.alpha")
        )
        XCTAssertEqual(fixture.backend.totalCallCount, 1)

        fixture.provider.update(.denied, for: ApplicationCapability.observe)

        XCTAssertTrue(fixture.service.isInvalidated)
        let callsAfterRevocation = fixture.backend.totalCallCount
        // 失效优先于权限：撤回后为 invalidState 而非 permissionDenied。
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.listApplications()
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.application(
                for: .bundleID("com.example.alpha")
            )
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.frontmostApplication()
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.activate(
                target: .bundleID("com.example.middle")
            )
        }
        XCTAssertEqual(fixture.backend.totalCallCount, callsAfterRevocation)

        // 重新授予不复活已失效服务（粘性），仍须重新装配。
        fixture.provider.update(.granted, for: ApplicationCapability.observe)
        XCTAssertTrue(fixture.service.isInvalidated)
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.application(
                for: .bundleID("com.example.alpha")
            )
        }
        XCTAssertEqual(fixture.backend.totalCallCount, callsAfterRevocation)
        assertNoLeaks(fixture.counter)
    }

    func testActivateRevocationAlsoInvalidatesWholeService() async throws {
        let fixture = try makeFixture()

        fixture.provider.update(.restricted, for: ApplicationCapability.activate)

        XCTAssertTrue(fixture.service.isInvalidated)
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.application(
                for: .bundleID("com.example.alpha")
            )
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.activate(
                target: .bundleID("com.example.middle")
            )
        }
        XCTAssertEqual(fixture.backend.totalCallCount, 0)
        assertNoLeaks(fixture.counter)
    }

    func testInvalidateAllIsStickyIdempotentAndPrecedesPermissions() async throws {
        let fixture = try makeFixture()
        _ = try await fixture.service.application(
            for: .bundleID("com.example.alpha")
        )
        XCTAssertEqual(fixture.backend.totalCallCount, 1)

        fixture.service.invalidateAll()
        XCTAssertTrue(fixture.service.isInvalidated)
        fixture.service.invalidateAll()
        XCTAssertTrue(fixture.service.isInvalidated, "重复失效幂等")

        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.listApplications()
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.frontmostApplication()
        }
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.activate(
                target: .bundleID("com.example.middle")
            )
        }
        XCTAssertEqual(fixture.backend.totalCallCount, 1)

        // 两能力均 granted 的后续推送也不能复活服务。
        fixture.provider.update(.granted, for: ApplicationCapability.observe)
        fixture.provider.update(.granted, for: ApplicationCapability.activate)
        XCTAssertTrue(fixture.service.isInvalidated)
        await expectPluginErrorKind(.invalidState) {
            _ = try await fixture.service.listApplications()
        }
        XCTAssertEqual(fixture.backend.totalCallCount, 1)
        assertNoLeaks(fixture.counter)
    }
}
