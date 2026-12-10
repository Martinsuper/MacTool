//
// LauncherPluginTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T44 启动器插件单元测试（docs/plugin-implementation-tasks.md T44）：
// - 搜索：四层质量排序、归一化、空查询最近序（有/无记录）、运行中
//   范围过滤、模糊开关、上限截断、确定性重复查询全等；
// - 启动：bundle 与进程双目标激活回快照、未知目标结构化拒绝且后端
//   零激活、畸形目标拒绝、后端失败透传、重复触发与首次一致；
// - 前台查询（含空情形）；设置缺省与非法值拒绝（后端零调用）；
// - 清单工厂过 ManifestValidator 全量校验、菜单快照构建器可消费、
//   模块注册后经记录的真实 Handler（测试替身上下文）可调用搜索；
// - 生命周期：激活仅记录运行身份，停用幂等且不持有跨代次状态。
// 全部经假目录后端驱动，严禁真实应用查询/激活与真实 Task.sleep；
// 结尾以 ResourceCounter 断言资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import PluginUI
import XCTest

// MARK: - 假应用目录后端

/// 记录调用的假应用目录后端：内存应用表、激活状态迁移（分配进程标识
/// 并置为前台）、可注入的 PluginError / 原始错误失败与激活后消失。
private final class LauncherT44FakeDirectoryBackend:
    LauncherApplicationDirectoryBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var applications: [LauncherApplicationEntry]
    private var frontmost: LauncherApplicationEntry?
    private var injectedError: PluginError?
    private var activateInjectedError: PluginError?
    private var rawFailure = false
    private var disappearingBundleIDs: Set<String> = []
    private var listCallCount = 0
    private var queryCallCount = 0
    private var activateCallCount = 0
    private var frontmostCallCount = 0
    private var activatedTargetsStorage: [LauncherLaunchTarget] = []

    /// 后端为未运行应用分配的（假）进程标识。
    static let assignedProcessIdentifier: Int32 = 4321

    init(
        applications: [LauncherApplicationEntry],
        frontmost: LauncherApplicationEntry? = nil
    ) {
        self.applications = applications
        self.frontmost = frontmost
    }

    var listCalls: Int { locked { listCallCount } }
    var queryCalls: Int { locked { queryCallCount } }
    var activateCalls: Int { locked { activateCallCount } }
    var frontmostCalls: Int { locked { frontmostCallCount } }
    var totalCallCount: Int {
        locked { listCallCount + queryCallCount + activateCallCount + frontmostCallCount }
    }

    var activatedTargets: [LauncherLaunchTarget] { locked { activatedTargetsStorage } }

    func setInjectedError(_ error: PluginError?) {
        locked { injectedError = error }
    }

    func setActivateInjectedError(_ error: PluginError?) {
        locked { activateInjectedError = error }
    }

    func setRawFailure(_ enabled: Bool) {
        locked { rawFailure = enabled }
    }

    func markDisappearingAfterActivate(bundleID: String) {
        locked { disappearingBundleIDs.insert(bundleID) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func index(matching target: LauncherLaunchTarget) -> Int? {
        switch target {
        case .bundleID(let bundleID):
            return applications.firstIndex { $0.bundleID == bundleID }
        case .processIdentifier(let pid):
            return applications.firstIndex { $0.processIdentifier == pid }
        }
    }

    private func failureToThrow() -> Error? {
        if let injectedError { return injectedError }
        if rawFailure {
            return NSError(domain: "LauncherT44FakeDirectoryBackend", code: -1, userInfo: nil)
        }
        return nil
    }

    func listApplications() async throws -> [LauncherApplicationEntry] {
        lock.lock()
        listCallCount += 1
        let failure = failureToThrow()
        let current = applications
        lock.unlock()
        if let failure { throw failure }
        return current
    }

    func application(
        for target: LauncherLaunchTarget
    ) async throws -> LauncherApplicationEntry? {
        lock.lock()
        queryCallCount += 1
        let failure = failureToThrow()
        let found = index(matching: target).map { applications[$0] }
        lock.unlock()
        if let failure { throw failure }
        return found
    }

    func activate(target: LauncherLaunchTarget) async throws {
        lock.lock()
        activateCallCount += 1
        activatedTargetsStorage.append(target)
        if let activateInjectedError {
            lock.unlock()
            throw activateInjectedError
        }
        if let failure = failureToThrow() {
            lock.unlock()
            throw failure
        }
        guard let targetIndex = index(matching: target) else {
            lock.unlock()
            throw PluginError.dependencyUnavailable(
                "fake backend 未找到目标：\(target.kindName)=\(target.identifierValue)"
            )
        }
        let current = applications[targetIndex]
        if disappearingBundleIDs.remove(current.bundleID) != nil {
            applications.remove(at: targetIndex)
            if frontmost?.bundleID == current.bundleID { frontmost = nil }
            lock.unlock()
            return
        }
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
        frontmostCallCount += 1
        let failure = failureToThrow()
        let result = frontmost
        lock.unlock()
        if let failure { throw failure }
        return result
    }
}

// MARK: - 测试主体

@MainActor
final class LauncherPluginTests: XCTestCase {
    private let counter = ResourceCounter()

    // MARK: 夹具辅助

    private func launcherEntry(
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

    /// 四层命中样例表（输入次序刻意打乱，查询 "alp"）：
    /// Alpha/Alpine/Alps 前缀、Scalp 名称包含、Zebra bundle 包含、
    /// Aardvark Leap 字符子序、Beta 不命中。
    private func tierApplications() throws -> [LauncherApplicationEntry] {
        [
            try launcherEntry("com.example.beta", "Beta"),
            try launcherEntry("com.example.volley", "Aardvark Leap"),
            try launcherEntry("com.example.alpine-tools", "Zebra"),
            try launcherEntry("com.example.sweep", "Scalp"),
            try launcherEntry("com.example.alps", "Alps"),
            try launcherEntry("com.example.alpine", "Alpine"),
            try launcherEntry("com.example.alpha", "Alpha", pid: 101, running: true)
        ]
    }

    private func launcherContext(
        settingsValues: JSONValue,
        isCancelled: Bool = false
    ) throws -> StaticOperationContext {
        let route = try SettingsRoute(LauncherPluginManifestFactory.settingsRouteRaw)
        let settings = SettingsDouble(route: route, revision: 1, values: settingsValues)
        return try OperationContextFixture.makeContext(
            isCancelled: isCancelled, settings: settings
        )
    }

    private func launcherSettingsValues(
        maxResults: Int? = nil,
        fuzzyMatchingEnabled: Bool? = nil,
        scope: String? = nil
    ) -> JSONValue {
        var object: [String: JSONValue] = [:]
        if let maxResults { object["maxResults"] = .number(.int(Int64(maxResults))) }
        if let fuzzyMatchingEnabled {
            object["fuzzyMatchingEnabled"] = .bool(fuzzyMatchingEnabled)
        }
        if let scope { object["searchScope"] = .string(scope) }
        return .object(object)
    }

    private func assertThrowsKind(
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

    // MARK: - 领域校验与目标

    func testEntryAndTargetValidation() throws {
        let bundle = try LauncherLaunchTarget(bundleID: " com.example.alpha ")
        XCTAssertEqual(bundle, .bundleID("com.example.alpha"))
        XCTAssertEqual(bundle.kindName, "bundleID")
        XCTAssertEqual(bundle.targetBundleID, "com.example.alpha")
        XCTAssertNil(bundle.targetProcessIdentifier)

        let byProcess = try LauncherLaunchTarget(processIdentifier: 202)
        XCTAssertEqual(byProcess.kindName, "processIdentifier")
        XCTAssertEqual(byProcess.identifierValue, "202")
        XCTAssertEqual(byProcess.targetProcessIdentifier, 202)

        for invalidBundle in ["", "   ", "com.example.alpha beta"] {
            XCTAssertThrowsError(try LauncherLaunchTarget(bundleID: invalidBundle)) { error in
                XCTAssertEqual((error as? PluginError)?.kind, .invalidState)
            }
        }
        for invalidPID in [Int32(0), Int32(-1)] {
            XCTAssertThrowsError(
                try LauncherLaunchTarget(processIdentifier: invalidPID)
            ) { error in
                XCTAssertEqual((error as? PluginError)?.kind, .invalidState)
            }
        }
        XCTAssertThrowsError(
            try LauncherApplicationEntry(bundleID: "", displayName: "Bad")
        ) { error in XCTAssertEqual((error as? PluginError)?.kind, .invalidState) }
        XCTAssertThrowsError(
            try LauncherApplicationEntry(
                bundleID: "com.example.bad", displayName: "Bad", processIdentifier: -5
            )
        ) { error in XCTAssertEqual((error as? PluginError)?.kind, .invalidState) }

        // 归一化：规范化仍去除全部空白并转小写（供层级匹配使用）。
        XCTAssertEqual(LauncherSearchDomain.normalizedQuery(" A L\tP "), "alp")
        XCTAssertEqual(LauncherSearchDomain.normalizedQuery(""), "")
        XCTAssertTrue(LauncherSearchDomain.isSubsequence("aph", of: "alphabet"))
        XCTAssertFalse(LauncherSearchDomain.isSubsequence("az", of: "alphabet"))
        assertNoLeaks(counter)
    }

    // MARK: - 设置解码

    func testSettingsDecodeDefaultsAndFactorySchemaDefaults() throws {
        let decoded = try LauncherPluginSettings.decode(values: .object([:]))
        XCTAssertEqual(decoded, LauncherPluginSettings.defaults)
        XCTAssertEqual(decoded.searchScope, .all)
        XCTAssertEqual(decoded.maxResults, LauncherPluginLimits.defaultMaxResults)
        XCTAssertTrue(decoded.fuzzyMatchingEnabled)

        let manifest = try LauncherPluginManifestFactory.manifest()
        let contribution = try XCTUnwrap(manifest.contributions.settings.first)
        XCTAssertEqual(contribution.route, LauncherPluginManifestFactory.settingsRouteRaw)
        let properties = try XCTUnwrap(contribution.schema.properties)
        XCTAssertEqual(
            properties[LauncherPluginSettings.searchScopeSettingKey]?.defaultValue,
            JSONValue.string(LauncherSearchScope.all.rawValue)
        )
        XCTAssertEqual(
            properties[LauncherPluginSettings.maxResultsSettingKey]?.defaultValue,
            JSONValue.number(.int(Int64(LauncherPluginLimits.defaultMaxResults)))
        )
        XCTAssertEqual(
            properties[LauncherPluginSettings.fuzzyMatchingEnabledSettingKey]?.defaultValue,
            JSONValue.bool(true)
        )
        assertNoLeaks(counter)
    }

    func testSettingsIllegalValuesRejectSearchWithoutTouchingBackend() async throws {
        let illegalValues: [JSONValue] = [
            .object(["maxResults": .number(.int(0))]),
            .object(["maxResults": .number(.int(101))]),
            .object(["maxResults": .string("20")]),
            .object(["maxResults": .number(.double(2.5))]),
            .object(["fuzzyMatchingEnabled": .string("true")]),
            .object(["searchScope": .string("everything")]),
            .object(["searchScope": .number(.int(1))]),
            .object(["unknownKey": .bool(true)])
        ]
        for values in illegalValues {
            let backend = LauncherT44FakeDirectoryBackend(applications: try tierApplications())
            let handler = LauncherSearchHandler(backend: backend)
            let context = try launcherContext(settingsValues: values)
            await assertThrowsKind(.invalidState) {
                _ = try await handler.execute(
                    LauncherSearchInput(query: "alp"), context: context
                )
            }
            XCTAssertEqual(backend.totalCallCount, 0, "设置非法时后端零调用：\(values)")
        }
        assertNoLeaks(counter)
    }

    // MARK: - 搜索

    func testSearchRanksFourTiersWithDeterministicOrdering() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: try tierApplications())
        let handler = LauncherSearchHandler(backend: backend)
        let context = try launcherContext(settingsValues: .object([:]))

        let output = try await handler.execute(
            LauncherSearchInput(query: "alp"), context: context
        )
        XCTAssertEqual(
            output.results.map(\.application.bundleID),
            [
                "com.example.alpha", "com.example.alpine", "com.example.alps",
                "com.example.sweep", "com.example.alpine-tools", "com.example.volley"
            ]
        )
        XCTAssertEqual(
            output.results.map(\.tier),
            [.namePrefix, .namePrefix, .namePrefix, .nameContains,
             .bundleIDContains, .fuzzySubsequence]
        )
        XCTAssertEqual(backend.listCalls, 1)
        XCTAssertEqual(backend.totalCallCount, 1)
        assertNoLeaks(counter)
    }

    func testSearchNormalizationAndDeterministicRepeat() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: try tierApplications())
        let handler = LauncherSearchHandler(backend: backend)
        let context = try launcherContext(settingsValues: .object([:]))

        let plain = try await handler.execute(
            LauncherSearchInput(query: "alp"), context: context
        )
        let noisy = try await handler.execute(
            LauncherSearchInput(query: "  A L\tP \n"), context: context
        )
        XCTAssertEqual(noisy, plain, "去空白、大小写不敏感归一化后结果全等")

        let repeated = try await handler.execute(
            LauncherSearchInput(query: "alp"), context: context
        )
        XCTAssertEqual(repeated, plain, "确定性重复查询全等")
        assertNoLeaks(counter)
    }

    func testSearchFuzzyDisabledExcludesSubsequenceTier() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: try tierApplications())
        let handler = LauncherSearchHandler(backend: backend)
        let context = try launcherContext(settingsValues: launcherSettingsValues(
            fuzzyMatchingEnabled: false
        ))

        let output = try await handler.execute(
            LauncherSearchInput(query: "alp"), context: context
        )
        XCTAssertEqual(output.results.count, 5)
        XCTAssertFalse(output.results.contains { $0.tier == .fuzzySubsequence })
        XCTAssertEqual(output.results.last?.application.bundleID, "com.example.alpine-tools")
        assertNoLeaks(counter)
    }

    func testSearchLimitTruncatesAfterSorting() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: try tierApplications())
        let handler = LauncherSearchHandler(backend: backend)
        let context = try launcherContext(settingsValues: launcherSettingsValues(
            maxResults: 2
        ))

        let output = try await handler.execute(
            LauncherSearchInput(query: "alp"), context: context
        )
        XCTAssertEqual(
            output.results.map(\.application.bundleID),
            ["com.example.alpha", "com.example.alpine"]
        )
        assertNoLeaks(counter)
    }

    func testSearchScopeRunningOnlyFilters() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: try tierApplications())
        let handler = LauncherSearchHandler(backend: backend)
        let context = try launcherContext(settingsValues: launcherSettingsValues(
            scope: LauncherSearchScope.runningOnly.rawValue
        ))

        let output = try await handler.execute(
            LauncherSearchInput(query: "alp"), context: context
        )
        XCTAssertEqual(output.results.map(\.application.bundleID), ["com.example.alpha"])
        assertNoLeaks(counter)
    }

    func testEmptyQueryUsesRecentOrderThenRunningFirst() async throws {
        let applications = [
            try launcherEntry("com.example.delta", "Delta"),
            try launcherEntry("com.example.echo", "Echo", pid: 105, running: true),
            try launcherEntry("com.example.beta", "Beta"),
            try launcherEntry("com.example.gamma", "Gamma", pid: 103, running: true),
            try launcherEntry("com.example.alpha", "Alpha", pid: 101, running: true)
        ]
        let backend = LauncherT44FakeDirectoryBackend(applications: applications)
        let handler = LauncherSearchHandler(
            backend: backend,
            recentlyUsedBundleIDs: ["com.example.gamma", "com.example.alpha"]
        )
        let context = try launcherContext(settingsValues: .object([:]))

        let output = try await handler.execute(
            LauncherSearchInput(query: ""), context: context
        )
        XCTAssertEqual(
            output.results.map(\.application.bundleID),
            [
                "com.example.gamma", "com.example.alpha", "com.example.echo",
                "com.example.beta", "com.example.delta"
            ]
        )
        XCTAssertTrue(output.results.allSatisfy { $0.tier == .recent })

        let whitespace = try await handler.execute(
            LauncherSearchInput(query: " \t\n "), context: context
        )
        XCTAssertEqual(whitespace, output, "纯空白查询与空查询走同一最近序")
        assertNoLeaks(counter)
    }

    func testEmptyQueryWithoutRecordsFallsBackToRunningFirst() async throws {
        let applications = [
            try launcherEntry("com.example.delta", "Delta"),
            try launcherEntry("com.example.echo", "Echo", pid: 105, running: true),
            try launcherEntry("com.example.beta", "Beta"),
            try launcherEntry("com.example.gamma", "Gamma", pid: 103, running: true),
            try launcherEntry("com.example.alpha", "Alpha", pid: 101, running: true)
        ]
        let backend = LauncherT44FakeDirectoryBackend(applications: applications)
        let handler = LauncherSearchHandler(backend: backend)
        let context = try launcherContext(settingsValues: .object([:]))

        let output = try await handler.execute(
            LauncherSearchInput(query: ""), context: context
        )
        XCTAssertEqual(
            output.results.map(\.application.bundleID),
            [
                "com.example.alpha", "com.example.echo", "com.example.gamma",
                "com.example.beta", "com.example.delta"
            ]
        )
        assertNoLeaks(counter)
    }

    func testSearchBackendFailuresAreStructured() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: try tierApplications())
        let handler = LauncherSearchHandler(backend: backend)
        let context = try launcherContext(settingsValues: .object([:]))

        // PluginError 原样透传。
        backend.setInjectedError(PluginError.quotaExceeded("fake backend quota"))
        await assertThrowsKind(.quotaExceeded) {
            _ = try await handler.execute(
                LauncherSearchInput(query: "alp"), context: context
            )
        }
        // 非 PluginError 收敛为 dependencyUnavailable。
        backend.setInjectedError(nil)
        backend.setRawFailure(true)
        await assertThrowsKind(.dependencyUnavailable) {
            _ = try await handler.execute(
                LauncherSearchInput(query: "alp"), context: context
            )
        }
        assertNoLeaks(counter)
    }

    func testSearchCancelledContextRejectsBeforeBackend() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: try tierApplications())
        let handler = LauncherSearchHandler(backend: backend)
        let context = try launcherContext(
            settingsValues: .object([:]), isCancelled: true
        )
        await assertThrowsKind(.cancelled) {
            _ = try await handler.execute(
                LauncherSearchInput(query: "alp"), context: context
            )
        }
        XCTAssertEqual(backend.totalCallCount, 0)
        assertNoLeaks(counter)
    }

    // MARK: - 启动

    func testLaunchByBundleIDReturnsPostActivationSnapshotAndRepeatIsConsistent() async throws {
        let middle = try launcherEntry("com.example.middle", "Middle")
        let backend = LauncherT44FakeDirectoryBackend(applications: [
            try launcherEntry(
                "com.example.alpha", "Alpha", pid: 101, running: true
            ),
            middle
        ])
        let handler = LauncherLaunchHandler(backend: backend)
        let context = try launcherContext(settingsValues: .object([:]))
        let input = LauncherLaunchInput(bundleID: "com.example.middle")

        let first = try await handler.execute(input, context: context)
        XCTAssertEqual(first.application.bundleID, "com.example.middle")
        XCTAssertEqual(first.application.displayName, "Middle")
        XCTAssertTrue(first.application.isRunning, "激活后快照应为运行中")
        XCTAssertEqual(
            first.application.processIdentifier,
            LauncherT44FakeDirectoryBackend.assignedProcessIdentifier
        )
        XCTAssertEqual(backend.activateCalls, 1)
        XCTAssertEqual(backend.queryCalls, 2, "预查 + 激活后复查")
        XCTAssertEqual(
            backend.activatedTargets, [.bundleID("com.example.middle")]
        )

        let second = try await handler.execute(input, context: context)
        XCTAssertEqual(second, first, "重复触发同目标行为与首次一致")
        XCTAssertEqual(backend.activateCalls, 2, "每次触发均经后端激活（次数可测）")
        assertNoLeaks(counter)
    }

    func testLaunchByProcessIdentifierReturnsSnapshot() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: [
            try launcherEntry(
                "com.example.alpha", "Alpha", pid: 202, running: true
            ),
            try launcherEntry("com.example.middle", "Middle")
        ])
        let handler = LauncherLaunchHandler(backend: backend)
        let context = try launcherContext(settingsValues: .object([:]))

        let output = try await handler.execute(
            LauncherLaunchInput(processIdentifier: 202), context: context
        )
        XCTAssertEqual(output.application.bundleID, "com.example.alpha")
        XCTAssertEqual(output.application.processIdentifier, 202)
        XCTAssertEqual(backend.activateCalls, 1)
        XCTAssertEqual(backend.activatedTargets, [.processIdentifier(202)])
        assertNoLeaks(counter)
    }

    func testLaunchUnknownTargetRejectedWithZeroActivation() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: [
            try launcherEntry("com.example.alpha", "Alpha", pid: 101, running: true)
        ])
        let handler = LauncherLaunchHandler(backend: backend)
        let context = try launcherContext(settingsValues: .object([:]))

        do {
            _ = try await handler.execute(
                LauncherLaunchInput(bundleID: "com.example.ghost"), context: context
            )
            XCTFail("未知 bundle 目标必须被拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertTrue(error.message.contains("bundleID"))
            XCTAssertTrue(error.message.contains("com.example.ghost"))
            XCTAssertEqual(error.details?["targetKind"], JSONValue.string("bundleID"))
        }
        await assertThrowsKind(.dependencyUnavailable) {
            _ = try await handler.execute(
                LauncherLaunchInput(processIdentifier: 9999), context: context
            )
        }
        XCTAssertEqual(backend.activateCalls, 0, "目标不存在时后端零激活")
        XCTAssertEqual(backend.queryCalls, 2)
        assertNoLeaks(counter)
    }

    func testLaunchMalformedInputRejectedWithoutBackendCalls() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: [
            try launcherEntry("com.example.alpha", "Alpha", pid: 101, running: true)
        ])
        let handler = LauncherLaunchHandler(backend: backend)
        let context = try launcherContext(settingsValues: .object([:]))

        let malformed: [LauncherLaunchInput] = [
            LauncherLaunchInput(),
            LauncherLaunchInput(bundleID: "com.example.alpha", processIdentifier: 101),
            LauncherLaunchInput(processIdentifier: 0),
            LauncherLaunchInput(bundleID: "has space")
        ]
        for input in malformed {
            await assertThrowsKind(.invalidState) {
                _ = try await handler.execute(input, context: context)
            }
        }
        XCTAssertEqual(backend.totalCallCount, 0, "畸形目标不得触达后端")
        assertNoLeaks(counter)
    }

    func testLaunchBackendFailurePassthroughAndDisappearingTarget() async throws {
        let middle = try launcherEntry("com.example.middle", "Middle")
        let backend = LauncherT44FakeDirectoryBackend(applications: [middle])
        let handler = LauncherLaunchHandler(backend: backend)
        let context = try launcherContext(settingsValues: .object([:]))
        let input = LauncherLaunchInput(bundleID: "com.example.middle")

        backend.setActivateInjectedError(PluginError.quotaExceeded("fake activate quota"))
        await assertThrowsKind(.quotaExceeded) {
            _ = try await handler.execute(input, context: context)
        }
        XCTAssertEqual(backend.activateCalls, 1)
        XCTAssertEqual(backend.queryCalls, 1, "激活失败后不复查快照")

        backend.setActivateInjectedError(nil)
        backend.markDisappearingAfterActivate(bundleID: "com.example.middle")
        do {
            _ = try await handler.execute(input, context: context)
            XCTFail("激活后目标消失必须被拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertTrue(error.message.contains("已失效"))
        }
        XCTAssertEqual(backend.activateCalls, 2)
        assertNoLeaks(counter)
    }

    // MARK: - 前台查询

    func testFrontmostReturnsSnapshotAndNilWhenAbsent() async throws {
        let alpha = try launcherEntry(
            "com.example.alpha", "Alpha", pid: 101, running: true
        )
        let withFrontmost = LauncherT44FakeDirectoryBackend(
            applications: [alpha], frontmost: alpha
        )
        let handler = LauncherFrontmostHandler(backend: withFrontmost)
        let context = try launcherContext(settingsValues: .object([:]))

        let output = try await handler.execute(
            LauncherFrontmostInput(), context: context
        )
        XCTAssertEqual(output.application, alpha)
        XCTAssertEqual(withFrontmost.frontmostCalls, 1)

        let withoutFrontmost = LauncherT44FakeDirectoryBackend(applications: [alpha])
        let emptyHandler = LauncherFrontmostHandler(backend: withoutFrontmost)
        let empty = try await emptyHandler.execute(
            LauncherFrontmostInput(), context: context
        )
        XCTAssertNil(empty.application, "无前台应用时合法返回空")
        XCTAssertEqual(withoutFrontmost.frontmostCalls, 1)
        assertNoLeaks(counter)
    }

    // MARK: - 清单工厂与菜单快照

    func testManifestFactoryPassesValidatorAndFreezesContributions() throws {
        let issues = ManifestValidator.validateManifest(
            json: LauncherPluginManifestFactory.manifestJSONValue()
        )
        XCTAssertTrue(issues.isEmpty, "清单应通过全量校验：\(issues)")
        let textIssues = ManifestValidator.validateManifest(
            LauncherPluginManifestFactory.manifestJSON()
        )
        XCTAssertTrue(textIssues.isEmpty, "清单文本应通过全量校验：\(textIssues)")

        let manifest = try LauncherPluginManifestFactory.manifest()
        XCTAssertEqual(manifest.id.rawValue, LauncherPluginManifestFactory.pluginIDRaw)
        XCTAssertEqual(
            manifest.version.description, LauncherPluginManifestFactory.pluginVersionRaw
        )
        XCTAssertEqual(manifest.name, LauncherPluginManifestFactory.pluginName)
        switch manifest.execution {
        case .inProcess(let execution):
            XCTAssertEqual(execution.module, LauncherPluginManifestFactory.moduleName)
            XCTAssertEqual(execution.entrySymbol, LauncherPluginManifestFactory.entrySymbol)
        default:
            XCTFail("启动器清单应为 inProcess 执行方式")
        }

        let commandIDs = Set(manifest.contributions.commands.map(\.id.rawValue))
        XCTAssertEqual(commandIDs, [
            LauncherPluginManifestFactory.searchCommandIDRaw,
            LauncherPluginManifestFactory.launchCommandIDRaw,
            LauncherPluginManifestFactory.frontmostCommandIDRaw
        ])
        XCTAssertEqual(manifest.contributions.commands.count, 3)

        let menus = manifest.contributions.menus
        XCTAssertEqual(menus.count, 1)
        XCTAssertEqual(menus.first?.location, LauncherPluginManifestFactory.menuLocation)
        XCTAssertEqual(
            menus.first?.command.rawValue,
            LauncherPluginManifestFactory.searchCommandIDRaw
        )

        XCTAssertEqual(
            Set(manifest.capabilities.map(\.id.rawValue)),
            ["application.observe", "application.activate"]
        )
        XCTAssertEqual(
            Set(manifest.activation.map(\.jsonRepresentation)),
            [
                JSONValue.string(
                    "onCommand:\(LauncherPluginManifestFactory.searchCommandIDRaw)"
                ),
                JSONValue.string(
                    "onCommand:\(LauncherPluginManifestFactory.launchCommandIDRaw)"
                ),
                JSONValue.string(
                    "onCommand:\(LauncherPluginManifestFactory.frontmostCommandIDRaw)"
                )
            ]
        )
        assertNoLeaks(counter)
    }

    func testManifestMenuContributionConsumableBySnapshotBuilder() throws {
        let manifest = try LauncherPluginManifestFactory.manifest()

        let activated = PluginMenuSnapshotBuilder.build(
            manifests: [manifest],
            reservedCommandIDs: [],
            activatedPluginIDs: [manifest.id]
        )
        XCTAssertEqual(activated.sections.map(\.location), ["tools"])
        XCTAssertEqual(activated.entries.count, 1)
        let entry = try XCTUnwrap(activated.entries.first)
        XCTAssertEqual(
            entry.commandID.rawValue,
            LauncherPluginManifestFactory.searchCommandIDRaw
        )
        XCTAssertEqual(entry.pluginID, manifest.id)
        XCTAssertEqual(entry.title, LauncherPluginManifestFactory.searchCommandTitle)
        XCTAssertTrue(entry.isEnabled)

        let dormant = PluginMenuSnapshotBuilder.build(
            manifests: [manifest],
            reservedCommandIDs: [],
            activatedPluginIDs: []
        )
        XCTAssertEqual(dormant.entries.count, 1)
        let dormantEntry = try XCTUnwrap(dormant.entries.first)
        XCTAssertFalse(dormantEntry.isEnabled)
        XCTAssertEqual(dormantEntry.invalidReason, .pluginNotActivated)
        assertNoLeaks(counter)
    }

    // MARK: - 模块注册与真实 Handler 路由

    func testModuleRegistrationBindsThreeCommandsAndSearchHandlerIsCallable() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: try tierApplications())
        let module = try LauncherPluginModule(backend: backend)
        let registrar = RegistrarDouble()
        try module.register(in: registrar)

        XCTAssertEqual(registrar.services.count, 0)
        XCTAssertEqual(registrar.commands.count, 3)
        XCTAssertEqual(
            Set(registrar.commands.map(\.commandID.rawValue)),
            [
                LauncherPluginManifestFactory.searchCommandIDRaw,
                LauncherPluginManifestFactory.launchCommandIDRaw,
                LauncherPluginManifestFactory.frontmostCommandIDRaw
            ]
        )
        for recorded in registrar.commands {
            let expectedSchemaJSON: (String) -> JSONValue = { commandID in
                switch commandID {
                case LauncherPluginManifestFactory.searchCommandIDRaw:
                    return LauncherPluginManifestFactory.searchInputSchema.jsonRepresentation
                case LauncherPluginManifestFactory.launchCommandIDRaw:
                    return LauncherPluginManifestFactory.launchInputSchema.jsonRepresentation
                default:
                    return LauncherPluginManifestFactory.frontmostInputSchema.jsonRepresentation
                }
            }
            XCTAssertEqual(
                recorded.inputSchema.jsonRepresentation,
                expectedSchemaJSON(recorded.commandID.rawValue),
                "注册输入 schema 应与清单工厂同源"
            )
        }
        let launchRecorded = try XCTUnwrap(registrar.commands.first {
            $0.commandID.rawValue == LauncherPluginManifestFactory.launchCommandIDRaw
        })
        XCTAssertEqual(launchRecorded.effect, .localMutation)

        // 注册后以测试替身上下文驱动真实搜索 Handler（既有路由口径）。
        let searchRecorded = try XCTUnwrap(registrar.commands.first {
            $0.commandID.rawValue == LauncherPluginManifestFactory.searchCommandIDRaw
        })
        let searchHandler = try XCTUnwrap(
            searchRecorded.handler as? LauncherSearchHandler
        )
        let context = try launcherContext(settingsValues: .object([:]))
        let output = try await searchHandler.execute(
            LauncherSearchInput(query: "alp"), context: context
        )
        XCTAssertEqual(output.results.count, 6)
        XCTAssertEqual(output.results.first?.application.bundleID, "com.example.alpha")
        assertNoLeaks(counter)
    }

    // MARK: - 生命周期

    func testNativePluginLifecycleRecordsIdentityAndDeactivatesIdempotently() async throws {
        let backend = LauncherT44FakeDirectoryBackend(applications: [])
        let module = try LauncherPluginModule(backend: backend)
        let plugin = LauncherNativePlugin(module: module)
        let scope = ScopeDouble()
        let route = try SettingsRoute(LauncherPluginManifestFactory.settingsRouteRaw)
        let context = PluginContextDouble(
            identity: PluginIdentity(
                pluginID: try PluginID(LauncherPluginManifestFactory.pluginIDRaw),
                pluginVersion: try SemanticVersion(
                    parsing: LauncherPluginManifestFactory.pluginVersionRaw
                )
            ),
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-launcher"),
                generation: try GenerationID("gen-launcher-a")
            ),
            settings: SettingsDouble(route: route, revision: 1, values: .object([:])),
            services: ServiceClientsDouble(),
            scope: scope
        )

        try await plugin.activate(context: context)
        XCTAssertEqual(plugin.currentRuntime?.generation.rawValue, "gen-launcher-a")
        // 激活无副作用订阅：作用域无新增令牌，后端零调用。
        let trackedTokens = await scope.tokens
        XCTAssertEqual(trackedTokens.count, 0)
        XCTAssertEqual(backend.totalCallCount, 0)

        await plugin.deactivate(reason: .disabled)
        XCTAssertNil(plugin.currentRuntime)
        XCTAssertEqual(plugin.deactivationReasons, [.disabled])

        // 停用幂等：重复调用安全且不恢复运行身份。
        await plugin.deactivate(reason: .idle)
        XCTAssertNil(plugin.currentRuntime)
        XCTAssertEqual(plugin.deactivationReasons, [.disabled, .idle])

        // 新代次再次激活恢复运行身份（新实例口径由宿主工厂保证）。
        let nextContext = PluginContextDouble(
            identity: context.identity,
            runtime: RuntimeIdentity(
                sessionID: try SessionID("session-launcher"),
                generation: try GenerationID("gen-launcher-b")
            ),
            settings: context.settings,
            services: context.services,
            scope: scope
        )
        try await plugin.activate(context: nextContext)
        XCTAssertEqual(plugin.currentRuntime?.generation.rawValue, "gen-launcher-b")
        assertNoLeaks(counter)
    }
}
