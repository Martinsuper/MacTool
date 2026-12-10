//
// TextToolsExternalEndToEndTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T21 文本整理外部示例端到端测试（docs/plugin-implementation-tasks.md
// T21；docs/plugin-development.md 第 3–6、8、10 节）：
// - 子进程为测试期以 SPM 源码编译的真实独立可执行文件（纯
//   Foundation + PluginSDK + ExtensionTransport + T15 同源领域层），
//   经 `FoundationProcessLauncher` 直接启动（不经 shell）到
//   `TemporaryPluginStorage`，宿主侧经 T20
//   `ExternalPluginLifecycleCoordinator` + `ExternalCommandRouter`
//   完成 plugin.initialize（只发送一次）/ plugin.activate /
//   command.execute / task.cancel / settings.snapshot（反向 RPC）/
//   plugin.deactivate / terminate 全链路；宿主业务代码无任何
//   text-tools 分支（仅清单与路由装配）；
// - 测试 1：真实子进程握手 + 执行 + 配置覆盖（T13 默认值、更新后
//   生效、显式参数优先）+ Unicode/换行（CRLF/LF/CR、组合字符、
//   Emoji ZWJ）；
// - 测试 2：真实子进程 task.cancel（accepted 非终态 → cancelled）
//   与 rpc.cancel（传输层按请求 ID 取消在途分发）；
// - 测试 3：真实子进程优雅停用 + 进程彻底消亡（exit 0、
//   kill(pid, 0) == -1 ESRCH）+ stderr 捕获 + stdout 零非 RPC 帧
//   污染（逐字节帧复核 finishAtEOF）+ ResourceCounter 归零；
// - 测试 4：真实子进程 SIGKILL 后按副作用裁决（pure →
//   dependencyUnavailable；remoteMutation 变体清单 →
//   outcomeUnknown）+ 进程消亡、无残留；
// - 纪律：全程零真实睡眠（VirtualClock / TaskBarrier 确定性
//   同步）；子进程与本示例均不导入界面框架、不访问系统剪贴板、
//   不向 stdout 写日志。//

import CoreTypes
import Darwin
import ExtensionTransport
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 虚拟时钟适配（OperationClock）

private struct TextToolsExtDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle
    func cancel() { timer.cancel() }
}

private struct TextToolsExtVirtualClock: OperationClock {
    let clock: VirtualClock
    var nowMilliseconds: Int64 { clock.currentMilliseconds }
    func scheduleDeadline(
        deadlineMilliseconds: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        TextToolsExtDeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadlineMilliseconds,
            identifier: identifier,
            callback: fire
        ))
    }
}

// MARK: - 计数观察者与 ID 生成器

private final class TextToolsExtCountingObserver:
    OperationCoordinatorObserver, @unchecked Sendable {
    let counter: ResourceCounter
    private let lock = NSLock()
    private var committed: [OperationTerminalSnapshot] = []

    init(counter: ResourceCounter) { self.counter = counter }

    func committedSnapshots() -> [OperationTerminalSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return committed
    }

    func committedStatuses() -> [OperationTerminalStatus] {
        committedSnapshots().map(\.status)
    }

    func operationDidStart(_ snapshot: OperationSnapshot) {
        counter.acquire(.task, identifier: snapshot.operationID.rawValue)
    }

    func operationDidCommitTerminal(_ snapshot: OperationTerminalSnapshot) {
        lock.lock()
        committed.append(snapshot)
        lock.unlock()
        counter.release(.task, identifier: snapshot.operationID.rawValue)
    }
}

private final class TextToolsExtOperationIDGenerator: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() throws -> OperationID {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return try OperationID("op-\(count)")
    }
}

/// 会话适配器强引用盒（生命周期断线后仍保留诊断引用至清理时释放）。
private final class TextToolsExtAdapterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TextToolsExternalSessionAdapter?

    func store(_ adapter: TextToolsExternalSessionAdapter) {
        lock.lock()
        stored = adapter
        lock.unlock()
    }

    func load() -> TextToolsExternalSessionAdapter? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func clear() {
        lock.lock()
        stored = nil
        lock.unlock()
    }
}

/// 会话序号生成盒（每次激活分配唯一定向 SessionID）。
private final class TextToolsExtSessionSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

// MARK: - 夹具容器

@MainActor
private struct TextToolsExtFixture {
    let catalog: PluginCatalog
    let lifecycle: ExternalPluginLifecycleCoordinator
    let router: ExternalCommandRouter
    let coordinator: OperationCoordinator
    let settingsStore: PluginSettingsStore
    let storage: TemporaryPluginStorage
    let counter: ResourceCounter
    let clock: VirtualClock
    let barrier: TaskBarrier
    let observer: TextToolsExtCountingObserver
    let adapterBox: TextToolsExtAdapterBox
    let pluginID: PluginID
    let settingsRoute: SettingsRoute
    let definition: CommandDefinition<TextToolsNormalizeInput, TextToolsNormalizeOutput>
}

// MARK: - 测试主体

@MainActor
final class TextToolsExternalEndToEndTests: XCTestCase {
    override class func tearDown() {
        TextToolsExternalProcessBuilder.removeSharedBuildDirectory()
        super.tearDown()
    }

    // MARK: 夹具构造与清理

    /// 真实串联：process 形态清单登记目录、设置存储、外部生命周期
    /// 协调器（真实子进程会话工厂）、外部命令路由与虚拟时钟协调器。
    private func makeFixture(effect: EffectKind = .pure) async throws -> TextToolsExtFixture {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter, identifier: "t21-ext")
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "text-tools-ext-e2e")

        // 清单装配：先经 ManifestValidator 全量校验，再强类型解码登记。
        let manifestIssues = ManifestValidator.validateManifest(
            TextToolsExternalManifestBuilder.manifestJSON(effect: effect)
        )
        XCTAssertTrue(manifestIssues.isEmpty, "T21 process 清单应通过校验：\(manifestIssues)")
        let manifest = try TextToolsExternalManifestBuilder.manifest(effect: effect)
        XCTAssertEqual(manifest.id.rawValue, TextToolsManifestBuilder.pluginIDRaw)

        let catalog = PluginCatalog()
        try catalog.register(manifest)

        // 设置存储：以清单贡献注册路由（默认值只经快照显式应用）。
        let settingsStore = PluginSettingsStore(
            storageDirectory: storage.rootDirectoryURL
        )
        guard let contribution = manifest.contributions.settings.first else {
            throw PluginError.invalidState("T21 清单缺少设置贡献")
        }
        try await settingsStore.register(
            pluginID: manifest.id, contribution: contribution
        )
        let settingsRoute = try SettingsRoute(TextToolsManifestBuilder.settingsRouteRaw)

        // 真实子进程二进制（共享构建一次，复制进本测试临时存储）。
        let binaryURL = try await TextToolsExternalProcessBuilder.copyBinary(to: storage)

        // 反向配置/能力桥接：settings 读写 T13 存储（归属核验）；
        // capability.request 为门闩专用处理器——先登记到达、挂起于
        // 屏障，放行后以 cancelled 交付（确定性同步"已见取消、终态
        // 未提交"窗口）。
        let settingsBridge = ExternalSettingsInboundBridge(
            pluginID: manifest.id,
            store: settingsStore,
            routeOwner: { [settingsStore] route in
                await settingsStore.pluginID(for: route)
            },
            capabilityHandler: { _ in
                barrier.arrive(at: TextToolsExternalGate.cancelledHoldingPhase)
                try await barrier.arriveAndWait(
                    at: TextToolsExternalGate.cancelledHoldingPhase
                )
                throw PluginError.cancelled(
                    "宿主门闩放行，交付取消终态", operationID: nil
                )
            }
        )

        let observer = TextToolsExtCountingObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: TextToolsExtVirtualClock(clock: clock),
            observer: observer
        )
        let idGenerator = TextToolsExtOperationIDGenerator()
        let adapterBox = TextToolsExtAdapterBox()
        let sessionSequence = TextToolsExtSessionSequence()
        let workingDirectory = storage.rootDirectoryURL
        let lifecycle = ExternalPluginLifecycleCoordinator(
            catalog: catalog,
            operations: coordinator,
            makeSession: { _ in
                let sessionID = try SessionID(
                    "session-text-tools-ext-\(sessionSequence.next())"
                )
                let adapter = try await TextToolsExternalProcessBuilder.launchSession(
                    binaryURL: binaryURL,
                    workingDirectoryURL: workingDirectory,
                    sessionID: sessionID,
                    barrier: barrier,
                    clock: clock,
                    counter: counter
                )
                adapterBox.store(adapter)
                return adapter
            },
            settingsInbound: settingsBridge,
            deactivateGracePeriodMs: 200
        )
        let router = ExternalCommandRouter(
            catalog: catalog,
            lifecycle: lifecycle,
            coordinator: coordinator,
            makeOperationID: { try idGenerator.next() }
        )
        let definition = try TextToolsExternalPluginModule().commandDefinition

        try lifecycle.enable(pluginID: manifest.id)

        return TextToolsExtFixture(
            catalog: catalog,
            lifecycle: lifecycle,
            router: router,
            coordinator: coordinator,
            settingsStore: settingsStore,
            storage: storage,
            counter: counter,
            clock: clock,
            barrier: barrier,
            observer: observer,
            adapterBox: adapterBox,
            pluginID: manifest.id,
            settingsRoute: settingsRoute,
            definition: definition
        )
    }

    /// 进程消亡断言：kill(pid, 0) == -1 且 errno == ESRCH。
    private func assertProcessGone(
        _ pid: Int32, file: StaticString = #filePath, line: UInt = #line
    ) {
        let alive = kill(pid, 0)
        let savedErrno = errno
        XCTAssertEqual(alive, -1, "子进程应已彻底消亡 (pid \(pid))", file: file, line: line)
        XCTAssertEqual(
            savedErrno, ESRCH, "杀确认应为 ESRCH，实际 errno=\(savedErrno)",
            file: file, line: line
        )
    }

    /// 统一清理：优雅停用（幂等）→ 适配器终止兜底 → 进程消亡核验 →
    /// 清理临时存储 → ResourceCounter 归零。
    private func cleanup(_ fixture: TextToolsExtFixture) async throws {
        if let adapter = fixture.adapterBox.load() {
            do {
                _ = try await fixture.lifecycle.deactivate(
                    pluginID: fixture.pluginID, reason: .disabled
                )
            } catch {
                // 断线后协调器已落回 dormant 等态：由适配器终止兜底。
            }
            await adapter.terminate(gracePeriodMs: 200)
            if let pid = await adapter.processIdentifierValue() {
                assertProcessGone(pid)
            }
            fixture.adapterBox.clear()
        }
        fixture.barrier.releaseAll()
        fixture.storage.cleanup()
        try fixture.counter.assertNoLeaks()
    }

    /// 经真实子进程与 T20 路由执行一次文本整理并等待终态。
    private func runNormalize(
        _ fixture: TextToolsExtFixture,
        _ input: TextToolsNormalizeInput
    ) async throws -> TextToolsNormalizeOutput {
        let call = try await fixture.router.start(
            fixture.definition,
            input: input,
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        return try await call.result()
    }

    private func assertScalarsEqual(
        _ expected: String, _ actual: String, _ label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(
            Array(actual.unicodeScalars), Array(expected.unicodeScalars),
            "\(label)：标量序列不一致", file: file, line: line
        )
    }

    private func assertNormalize(
        _ fixture: TextToolsExtFixture,
        input: TextToolsNormalizeInput,
        expectedText: String,
        expectedChanged: Bool,
        label: String
    ) async throws {
        let output = try await runNormalize(fixture, input)
        XCTAssertEqual(output.text, expectedText, label)
        assertScalarsEqual(expectedText, output.text, label)
        XCTAssertEqual(output.changed, expectedChanged, label)
    }

    // MARK: - 测试 1：握手 + 执行 + 配置覆盖 + Unicode/换行

    func testRealChildHandshakeExecuteSettingsAndUnicode() async throws {
        let fixture = try await makeFixture()

        // 默认值（revision 0 未写入任何值，快照显式应用 Schema 默认）：
        // 未传显式参数时 trimLines=true 生效、CRLF 混排统一为 LF。
        let before = try await fixture.settingsStore.snapshot(as: fixture.settingsRoute)
        XCTAssertEqual(before.revision, 0)
        XCTAssertEqual(before.values["trimLines"], JSONValue.bool(true))
        XCTAssertEqual(before.values["collapseBlankLines"], JSONValue.bool(false))
        XCTAssertEqual(before.values["newline"], JSONValue.string("lf"))

        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(text: "  a\r\n\r\n\r\n  b  \n"),
            expectedText: "a\n\n\nb\n", expectedChanged: true,
            label: "未传显式参数时真实子进程应用设置默认值（反向 settings.snapshot）"
        )
        let afterRead = try await fixture.settingsStore.snapshot(as: fixture.settingsRoute)
        XCTAssertEqual(afterRead.revision, 0, "命令执行不得回写设置")

        // 握手事实：同一通道只握手一次，摘要与清单交叉一致。
        let adapter = try XCTUnwrap(fixture.adapterBox.load())
        let summary = await adapter.handshakeSummaryValuePublic()
        XCTAssertEqual(summary?.pluginID, fixture.pluginID)
        XCTAssertEqual(summary?.pluginVersion.description, "1.0.0")
        XCTAssertEqual(summary?.protocolVersion, .v1)
        XCTAssertTrue(summary?.declaredFeatures.contains("typedCommands") == true)
        XCTAssertEqual(
            fixture.lifecycle.snapshot(for: fixture.pluginID)?.phase, .active
        )
        XCTAssertEqual(
            fixture.lifecycle.snapshot(for: fixture.pluginID)?.generation?.sequence, 1
        )
        if let pid = await adapter.processIdentifierValue() {
            XCTAssertEqual(kill(pid, 0), 0, "真实子进程应存活 (pid \(pid))")
        } else {
            XCTFail("真实子进程缺少 PID")
        }

        // 更新设置：关闭裁剪、启用空行折叠、换行改 CRLF（经宿主存储）。
        let newRevision = try await fixture.settingsStore.update(
            expectedRevision: 0,
            values: .object([
                "trimLines": .bool(false),
                "collapseBlankLines": .bool(true),
                "newline": .string("crlf")
            ]),
            for: fixture.settingsRoute
        )
        XCTAssertEqual(newRevision, 1)

        // 不传显式参数：改后设置值经反向 RPC 实时生效。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(text: "  a\n\n\n  b  \n"),
            expectedText: "  a\r\n\r\n  b  \r\n", expectedChanged: true,
            label: "更新设置后未传显式参数取设置值（子进程反向读取）"
        )

        // 全显式参数：逐项优先于已更新的设置值。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "  a\n\n\n  b  \n", trimLines: true,
                collapseBlankLines: false, newline: .lf
            ),
            expectedText: "a\n\n\nb\n", expectedChanged: true,
            label: "显式参数优先于设置值"
        )

        // 部分显式：只覆盖 newline，其余两项仍取设置值。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(text: "  a\n\n\n  b  \n", newline: .lf),
            expectedText: "  a\n\n  b  \n", expectedChanged: true,
            label: "部分显式参数覆盖其余取设置值"
        )

        // Unicode/换行参数化（真实子进程执行、标量级断言）。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "a\r\nb\rc\n", trimLines: false, collapseBlankLines: false,
                newline: .lf
            ),
            expectedText: "a\nb\nc\n", expectedChanged: true,
            label: "CRLF/CR/LF 混排统一为 LF"
        )
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "e\u{0301}  \r\n", trimLines: true, collapseBlankLines: false,
                newline: .lf
            ),
            expectedText: "e\u{0301}\n", expectedChanged: true,
            label: "组合字符 e+U+0301 保留并裁剪尾随空格"
        )
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: " 👨‍👩‍👧‍👦 \t\n", trimLines: true, collapseBlankLines: false,
                newline: .lf
            ),
            expectedText: "👨‍👩‍👧‍👦\n", expectedChanged: true,
            label: "Emoji ZWJ 序列完整保留"
        )
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "\u{00A0}a\u{00A0}\n", trimLines: true,
                collapseBlankLines: false, newline: .lf
            ),
            expectedText: "\u{00A0}a\u{00A0}\n", expectedChanged: false,
            label: "非 ASCII 空白（NBSP）不裁剪"
        )
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "你好\n🙂", trimLines: true, collapseBlankLines: true,
                newline: .lf
            ),
            expectedText: "你好\n🙂", expectedChanged: false,
            label: "幂等输入 changed 为 false"
        )

        let afterAll = try await fixture.settingsStore.snapshot(as: fixture.settingsRoute)
        XCTAssertEqual(afterAll.revision, 1, "命令执行不得回写设置")

        try await cleanup(fixture)
    }

    // MARK: - 测试 2：task.cancel（accepted 非终态）+ rpc.cancel

    func testRealChildTaskCancelAndRPCCancel() async throws {
        let fixture = try await makeFixture()
        let prefix = TextToolsExternalGate.blockedTextPrefix

        // 按需激活并真实执行一次普通命令（会话就绪基线）。
        _ = try await runNormalize(
            fixture,
            TextToolsNormalizeInput(text: " warm \n", trimLines: true)
        )
        let adapter = try XCTUnwrap(fixture.adapterBox.load())

        // ── 场景 A：task.cancel ──
        let callA = try await fixture.router.start(
            fixture.definition,
            input: TextToolsNormalizeInput(text: "\(prefix)task-cancel"),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        try await fixture.barrier.waitForArrivals(1, at: TextToolsExternalGate.enteredPhase)
        let extCallA = try XCTUnwrap(
            callA as? ExternalOperationCall<TextToolsNormalizeOutput>
        )
        XCTAssertFalse(extCallA.isTerminal, "子进程挂起于门闩时不应终态")
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 1)

        // call.cancel() 返回 accepted：只代表取消信号已受理，不是终态。
        let ack = try await callA.cancel()
        XCTAssertEqual(ack, .accepted)

        // 子进程见到取消后经反向能力往返挂于宿主门闩：此刻仍非终态
        // （确定性窗口：能力门闩未放行，真实回包不可能先于此到达）。
        try await fixture.barrier.waitForArrivals(
            1, at: TextToolsExternalGate.cancelledHoldingPhase
        )
        XCTAssertFalse(extCallA.isTerminal, "取消确认（accepted）不是终态")
        XCTAssertNotNil(extCallA.cancellationAcknowledgedAtMilliseconds)
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 1)

        // 放行门闩：子进程以 cancelled 交付，协调器唯一提交终态。
        fixture.barrier.release(phase: TextToolsExternalGate.cancelledHoldingPhase)
        do {
            _ = try await callA.result()
            XCTFail("task.cancel 后不应成功交付")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled, "取消终态应为 cancelled：\(error)")
        } catch {
            XCTFail("应抛 PluginError，实际：\(error)")
        }
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 0)
        XCTAssertTrue(
            fixture.observer.committedStatuses().contains(.cancelled),
            "协调器应提交 cancelled 终态（实际：\(fixture.observer.committedStatuses())）"
        )

        // ── 场景 B：rpc.cancel（传输层按请求 ID 取消在途分发）──
        let callB = try await fixture.router.start(
            fixture.definition,
            input: TextToolsNormalizeInput(text: "\(prefix)rpc-cancel"),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        try await fixture.barrier.waitForArrivals(2, at: TextToolsExternalGate.enteredPhase)
        let extCallB = try XCTUnwrap(
            callB as? ExternalOperationCall<TextToolsNormalizeOutput>
        )
        XCTAssertFalse(extCallB.isTerminal)
        let blockedRequestIDOpt = await adapter.lastCommandRequestIDValue()
        let blockedRequestID = try XCTUnwrap(blockedRequestIDOpt)

        let rpcOutcome = try await adapter.cancelRPC(
            blockedRequestID, reason: "t21-rpc-cancel"
        )
        XCTAssertEqual(rpcOutcome, .cancelled, "rpc.cancel 应命中子进程在途分发")

        do {
            _ = try await callB.result()
            XCTFail("rpc.cancel 后不应成功交付")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled, "rpc.cancel 终态应为 cancelled：\(error)")
        } catch {
            XCTFail("应抛 PluginError，实际：\(error)")
        }
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 0)

        // 子进程在两笔取消后仍存活且会话可用（取消不杀进程）。
        let runningAfterCancels = await adapter.isChildRunning()
        XCTAssertTrue(runningAfterCancels)
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(text: " alive \r\n", trimLines: true),
            expectedText: "alive\n", expectedChanged: true,
            label: "取消后真实子进程仍可执行"
        )

        try await cleanup(fixture)
    }

    // MARK: - 测试 3：优雅停用 + 进程消亡 + stdout 纯净 + 无泄漏

    func testRealChildGracefulDeactivateExitAndStdoutPurity() async throws {
        let fixture = try await makeFixture()

        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(text: "  hi\t\r\n", trimLines: true),
            expectedText: "hi\n", expectedChanged: true,
            label: "停用前真实执行一次"
        )
        let adapter = try XCTUnwrap(fixture.adapterBox.load())
        let pidOpt = await adapter.processIdentifierValue()
        let pid = try XCTUnwrap(pidOpt)
        XCTAssertEqual(kill(pid, 0), 0, "停用前子进程存活 (pid \(pid))")

        // 健康检查经真实子进程 plugin.health。
        let health = await fixture.lifecycle.healthCheck(pluginID: fixture.pluginID)
        XCTAssertEqual(health?.state, .active)
        XCTAssertEqual(health?.activeOperations, 0)

        // 优雅停用：plugin.deactivate + terminate（EOF）回收进程。
        let summary = try await fixture.lifecycle.deactivate(
            pluginID: fixture.pluginID, reason: .disabled
        )
        XCTAssertEqual(summary?.released, true)
        XCTAssertTrue(summary?.residuals.isEmpty == true)

        // 子进程干净退出：exit code 0 且彻底消亡（无孤儿/僵尸）。
        let exitStatus = await adapter.waitForExitStatus()
        XCTAssertEqual(exitStatus, 0, "优雅停用后子进程应以 0 退出")
        let recordedExitStatus = await adapter.exitStatusValuePublic()
        XCTAssertEqual(recordedExitStatus, 0)
        let runningAfterDeactivate = await adapter.isChildRunning()
        XCTAssertFalse(runningAfterDeactivate)
        assertProcessGone(pid)

        // stderr 捕获正常：进程入口诊断日志走 stderr 独立管道。
        let stderrText = await adapter.stderrTextValue()
        XCTAssertTrue(
            stderrText.contains("external plugin process entry started"),
            "stderr 应捕获子进程启动诊断，实际：\(stderrText.prefix(300))"
        )

        // stdout 全程零非 RPC 帧污染：全部到达字节恰好构成合法
        // Content-Length 帧序列（读取器在帧边界干净收尾）。
        let recorded = await adapter.recordedStdoutData()
        XCTAssertFalse(recorded.isEmpty, "应有真实 RPC 帧流")
        var reader = ContentLengthFrameReader()
        try reader.append(recorded)
        var frameCount = 0
        while let frame = try reader.nextFrame() {
            _ = try JSONRPCMessage.parse(Array(frame))
            frameCount += 1
        }
        try reader.finishAtEOF()
        // 至少包含：initialize 响应、activate 响应、settings 反向请求、
        // command.execute 响应、health 响应、deactivate 响应。
        XCTAssertGreaterThanOrEqual(frameCount, 6, "帧数异常：\(frameCount)")

        XCTAssertEqual(fixture.coordinator.activeOperationCount, 0)

        try await cleanup(fixture)
        XCTAssertTrue(fixture.storage.isCleanedUp)
        XCTAssertEqual(fixture.counter.totalActiveCount, 0)
    }

    // MARK: - 测试 4：SIGKILL 后按副作用裁决 + 无残留

    func testRealChildSigkillAdjudicationBySideEffect() async throws {
        // ── A：pure 命令在途被 SIGKILL → dependencyUnavailable ──
        let fixtureA = try await makeFixture(effect: .pure)
        try await runSigkillScenario(
            fixtureA,
            expectedKind: .dependencyUnavailable,
            expectedOutcome: .none,
            expectedRetry: .safe,
            label: "pure"
        )
        try await cleanup(fixtureA)

        // ── B：remoteMutation 清单变体在途被 SIGKILL →
        //    outcomeUnknown（宿主按清单副作用分类裁决，绝不自动重放；
        //    子进程本身为与原生示例同源的真实 normalize 处理器
        //    挂起于门闩，裁决依据是宿主侧分类而非子进程自报）。
        let fixtureB = try await makeFixture(effect: .remoteMutation)
        try await runSigkillScenario(
            fixtureB,
            expectedKind: .outcomeUnknown,
            expectedOutcome: .unknown,
            expectedRetry: .never,
            label: "remoteMutation"
        )
        try await cleanup(fixtureB)
    }

    /// SIGKILL 场景公共驱动：真实子进程挂起于门闩 → 突杀 → 裁决断言
    /// → 进程消亡核验（无残留、无孤儿）。
    private func runSigkillScenario(
        _ fixture: TextToolsExtFixture,
        expectedKind: PlatformErrorKind,
        expectedOutcome: SideEffectOutcome,
        expectedRetry: RetryAdvice,
        label: String
    ) async throws {
        let blockedText = "\(TextToolsExternalGate.blockedTextPrefix)sigkill-\(label)"
        let call = try await fixture.router.start(
            fixture.definition,
            input: TextToolsNormalizeInput(text: blockedText),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        try await fixture.barrier.waitForArrivals(
            1, at: TextToolsExternalGate.enteredPhase
        )
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 1, label)

        let adapter = try XCTUnwrap(fixture.adapterBox.load())
        let pidOpt = await adapter.processIdentifierValue()
        let pid = try XCTUnwrap(pidOpt)

        // 突杀真实子进程（不经 shell、不经宿主正常停用路径）。
        let killSent = await adapter.sendChildSignal(SIGKILL)
        XCTAssertTrue(killSent, "\(label)：SIGKILL 应送达")
        _ = await adapter.waitForExitStatus()
        assertProcessGone(pid)

        do {
            _ = try await call.result()
            XCTFail("\(label)：子进程被突杀后不应成功交付")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, expectedKind, "\(label)：裁决类别不符：\(error)")
            XCTAssertEqual(error.outcome, expectedOutcome, "\(label)：副作用事实不符")
            XCTAssertEqual(error.retry, expectedRetry, "\(label)：重试策略不符")
        } catch {
            XCTFail("\(label)：应抛 PluginError，实际：\(error)")
        }

        XCTAssertEqual(fixture.coordinator.activeOperationCount, 0, label)
        assertProcessGone(pid)
    }
}
