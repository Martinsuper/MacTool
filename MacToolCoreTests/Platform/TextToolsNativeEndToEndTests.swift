//
// TextToolsNativeEndToEndTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T15 文本整理原生示例端到端测试（docs/plugin-implementation-tasks.md
// T15；docs/plugin-development.md 第 5、6、10 节）：
// - 真实串联 PluginCatalog + PluginSettingsStore（TemporaryPluginStorage）
//   + PluginLifecycleManager + OperationCoordinator（VirtualClock 适配器）
//   + CommandRouter + ManagedPluginScope（ResourceCounter 观察者）；
// - 测试 1 参数化换行与 Unicode：LF/CRLF 混排、孤立 CR、组合音符、
//   Emoji ZWJ、首尾空格裁剪、连续空行折叠、changed == false 幂等；
// - 测试 2 设置默认值与显式参数覆盖：未传显式参数应用设置默认值且
//   设置 revision 不因读取变化；更新设置后显式参数仍优先；
// - 测试 3 按需激活、真实路由执行、执行中取消（TaskBarrier 与
//   call.cancel() 的 accepted / .cancelled）与停用干净回收；
// - 测试 4 无系统剪贴板副作用：本文件及 SamplePlugins/TextTools
//   示例均不导入 AppKit、不访问 NSPasteboard，纯计算离线执行；
//   清理临时目录后 ResourceCounter.assertNoLeaks() 归零。
// 时间推进全部使用 T07 TestKit VirtualClock / TaskBarrier，
// 严禁真实 Task.sleep 与轮询。//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 虚拟时钟适配

/// 虚拟时钟期限句柄包装（OperationDeadlineHandle 适配）。
private struct TextToolsVirtualDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// T07 VirtualClock 到 OperationClock 的适配器（读数为虚拟毫秒）。
private struct TextToolsVirtualOperationClock: OperationClock {
    let clock: VirtualClock

    var nowMilliseconds: Int64 { clock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        TextToolsVirtualDeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadlineMilliseconds,
            identifier: identifier,
            callback: fire
        ))
    }
}

// MARK: - 资源观察者

/// 操作协调器观察者：登记记 .task 资源，终态提交核销，记录终态快照。
private final class TextToolsCountingOperationObserver:
    OperationCoordinatorObserver, @unchecked Sendable {
    let counter: ResourceCounter

    private let lock = NSLock()
    private var committed: [OperationTerminalSnapshot] = []

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    func committedSnapshots() -> [OperationTerminalSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return committed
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

/// 作用域回收观察者：把令牌类别映射到 ResourceCounter 记账。
private final class TextToolsScopeObserver:
    ManagedScopeReclaimObserver, @unchecked Sendable {
    let counter: ResourceCounter

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    private func category(for kind: ScopeTokenKind) -> TrackedResourceCategory {
        switch kind {
        case .listener: return .subscription
        case .hotkey: return .hotkey
        case .window: return .window
        case .lease: return .lease
        case .task: return .task
        }
    }

    func scopeDidTrackToken(_ token: ScopeTrackedToken) async {
        counter.acquire(category(for: token.kind), identifier: token.identifier)
    }

    func scopeDidReleaseToken(_ token: ScopeTrackedToken) async {
        counter.release(category(for: token.kind), identifier: token.identifier)
    }

    func scopeDidResidualToken(_ token: ScopeTrackedToken) async {
        // 残留：记账保持不释放（即视为泄漏事实）。
    }

    func scopeDidSpawnTask(identifier: String?) async {
        counter.acquire(.task, identifier: identifier ?? "task")
    }

    func scopeDidFinishTask(identifier: String?, timedOut: Bool) async {
        if !timedOut {
            counter.release(.task, identifier: identifier ?? "task")
        }
    }
}

/// 操作 ID 生成器（锁保护计数，任意域可调用；宿主生成不接受插件伪造）。
private final class TextToolsOperationIDGenerator: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() throws -> OperationID {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return try OperationID("op-\(count)")
    }
}

/// 本代次实例记录器（MainActor）：验证按需激活时工厂的创建次数与本体观测。
@MainActor
private final class TextToolsInstanceRecorder {
    private(set) var createdCount = 0
    private(set) var latestPlugin: TextToolsNativeExamplePlugin?

    func record(plugin: TextToolsNativeExamplePlugin) {
        createdCount += 1
        latestPlugin = plugin
    }
}

// MARK: - 夹具容器

/// 组装完成的真实内核夹具（目录/设置/生命周期/协调器/路由全串联）。
@MainActor
private struct TextToolsEndToEndFixture {
    let catalog: PluginCatalog
    let manager: PluginLifecycleManager
    let coordinator: OperationCoordinator
    let router: CommandRouter
    let settingsStore: PluginSettingsStore
    let storage: TemporaryPluginStorage
    let counter: ResourceCounter
    let clock: VirtualClock
    let barrier: TaskBarrier
    let gate: TextToolsExecutionGate
    let recorder: TextToolsInstanceRecorder
    let observer: TextToolsCountingOperationObserver
    let pluginID: PluginID
    let settingsRoute: SettingsRoute
    let definition: CommandDefinition<TextToolsNormalizeInput, TextToolsNormalizeOutput>
}

// MARK: - 测试主体

@MainActor
final class TextToolsNativeEndToEndTests: XCTestCase {
    // MARK: 夹具构造与清理

    /// 真实串联：清单登记目录、设置贡献注册存储、工厂按需建实例、
    /// 虚拟时钟协调器与命令路由；夹具完成后插件处于 dormant（已启用未激活）。
    private func makeFixture() async throws -> TextToolsEndToEndFixture {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "text-tools-e2e")
        let gate = TextToolsExecutionGate(barrier: barrier)

        // 清单装配：先经 ManifestValidator 全量校验，再强类型解码登记。
        let manifestIssues = ManifestValidator.validateManifest(
            TextToolsManifestBuilder.manifestJSON()
        )
        XCTAssertTrue(manifestIssues.isEmpty, "T15 清单应通过校验：\(manifestIssues)")
        let manifest = try TextToolsManifestBuilder.manifest()
        XCTAssertEqual(manifest.id.rawValue, TextToolsManifestBuilder.pluginIDRaw)

        let catalog = PluginCatalog()
        try catalog.register(manifest)

        // 设置存储：以清单贡献注册路由（默认值只经快照显式应用）。
        let settingsStore = PluginSettingsStore(
            storageDirectory: storage.rootDirectoryURL
        )
        guard let contribution = manifest.contributions.settings.first else {
            throw PluginError.invalidState("T15 清单缺少设置贡献")
        }
        try await settingsStore.register(
            pluginID: manifest.id, contribution: contribution
        )
        let settingsRoute = try SettingsRoute(TextToolsManifestBuilder.settingsRouteRaw)

        let environment = PluginActivationEnvironment(
            settings: settingsStore,
            services: ServiceClientsDouble()
        )
        let sessionID = try SessionID("session-text-tools")
        let recorder = TextToolsInstanceRecorder()
        let manager = PluginLifecycleManager(
            sessionID: sessionID,
            catalog: catalog,
            environment: environment,
            makeInstance: { _ in
                // 每次激活尝试创建一个新模块与新本体；门闩跨代次共享。
                let module = try TextToolsPluginModule(gate: gate)
                let plugin = TextToolsNativeExamplePlugin(module: module)
                recorder.record(plugin: plugin)
                return NativePluginInstance(module: module, plugin: plugin)
            },
            scopeObserver: TextToolsScopeObserver(counter: counter)
        )
        let observer = TextToolsCountingOperationObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: TextToolsVirtualOperationClock(clock: clock),
            observer: observer
        )
        let idGenerator = TextToolsOperationIDGenerator()
        let router = CommandRouter(
            catalog: catalog,
            lifecycle: manager,
            coordinator: coordinator,
            sessionID: sessionID,
            settings: settingsStore,
            makeOperationID: { try idGenerator.next() }
        )
        let definition = try TextToolsPluginModule(gate: gate).commandDefinition

        // 启用意图：dormant（目录登记不创建实例，按需激活前计数为 0）。
        try await manager.enable(pluginID: manifest.id)
        XCTAssertEqual(recorder.createdCount, 0, "目录登记与启用不得创建运行实例")

        return TextToolsEndToEndFixture(
            catalog: catalog,
            manager: manager,
            coordinator: coordinator,
            router: router,
            settingsStore: settingsStore,
            storage: storage,
            counter: counter,
            clock: clock,
            barrier: barrier,
            gate: gate,
            recorder: recorder,
            observer: observer,
            pluginID: manifest.id,
            settingsRoute: settingsRoute,
            definition: definition
        )
    }

    /// 统一清理：撤防门闩、放行屏障、停用插件（幂等）、清理临时存储后断言零泄漏。
    private func cleanup(_ fixture: TextToolsEndToEndFixture) async throws {
        fixture.gate.disarm()
        fixture.barrier.releaseAll()
        _ = try await fixture.manager.deactivate(
            pluginID: fixture.pluginID, reason: .disabled
        )
        fixture.storage.cleanup()
        try fixture.counter.assertNoLeaks()
    }

    /// 经真实 CommandRouter 类型化入口执行一次文本整理并等待终态。
    private func runNormalize(
        _ fixture: TextToolsEndToEndFixture,
        _ input: TextToolsNormalizeInput
    ) async throws -> TextToolsNormalizeOutput {
        let call = try await fixture.router.start(
            fixture.definition,
            input: input,
            options: try CallOptions(requestedTotalBudgetMs: 5_000)
        )
        return try await call.result()
    }

    /// 断言标量序列完全一致（标量比较不受字素等价影响）。
    private func assertScalarsEqual(
        _ expected: String, _ actual: String, _ label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(
            Array(actual.unicodeScalars), Array(expected.unicodeScalars),
            "\(label)：标量序列不一致", file: file, line: line
        )
    }

    /// 执行并断言输出文本（值与标量）及 changed。
    private func assertNormalize(
        _ fixture: TextToolsEndToEndFixture,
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

    // MARK: - 测试 1：参数化换行与 Unicode 用例（真实路由）

    func testParameterizedNewlineAndUnicodeCasesViaRouter() async throws {
        let fixture = try await makeFixture()

        // LF / CRLF / 单独 CR 混排 -> LF：换行数与尾部换行保留。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "a\r\nb\rc\n", trimLines: false, collapseBlankLines: false,
                newline: .lf
            ),
            expectedText: "a\nb\nc\n", expectedChanged: true,
            label: "混排换行统一为 LF"
        )

        // 混排 -> CRLF：不产生 CR CR LF 二次转换。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "a\nb\r\nc", trimLines: false, collapseBlankLines: false,
                newline: .crlf
            ),
            expectedText: "a\r\nb\r\nc", expectedChanged: true,
            label: "混排换行统一为 CRLF"
        )

        // 组合字符 e + U+0301：标量不被规范化拆分，尾随空格被裁剪。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "e\u{0301}  \r\n", trimLines: true, collapseBlankLines: false,
                newline: .lf
            ),
            expectedText: "e\u{0301}\n", expectedChanged: true,
            label: "组合字符保留并裁剪尾随空格"
        )

        // CJK 多字节与首尾裁剪。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "  你好世界  \n", trimLines: true, collapseBlankLines: false,
                newline: .lf
            ),
            expectedText: "你好世界\n", expectedChanged: true,
            label: "CJK 行首尾裁剪"
        )

        // Emoji ZWJ 序列：两端 ASCII 空白裁剪后字素簇完整。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: " 👨‍👩‍👧‍👦 \t\n", trimLines: true, collapseBlankLines: false,
                newline: .lf
            ),
            expectedText: "👨‍👩‍👧‍👦\n", expectedChanged: true,
            label: "Emoji ZWJ 序列完整保留"
        )

        // 与开发规范 §5 相关的行首/行尾制表符与空格裁剪（行内空格保留）。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "\t  hello \t \n  world\t\n", trimLines: true,
                collapseBlankLines: false, newline: .lf
            ),
            expectedText: "hello\nworld\n", expectedChanged: true,
            label: "制表符与空格的逐行裁剪"
        )

        // 连续空行折叠为一个空行，尾部换行保留。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "a\n\n\n\nb\n", trimLines: true, collapseBlankLines: true,
                newline: .lf
            ),
            expectedText: "a\n\nb\n", expectedChanged: true,
            label: "连续空行折叠"
        )

        // 只有空白内容的行经裁剪变空行后参与折叠（裁剪先于折叠生效）。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "a\n \t\n\nb", trimLines: true, collapseBlankLines: true,
                newline: .lf
            ),
            expectedText: "a\n\nb", expectedChanged: true,
            label: "空白行裁剪后折叠"
        )

        // 单个空行不被折叠误删：changed == false 的幂等输入（LF）。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "你好\n🙂", trimLines: true, collapseBlankLines: true,
                newline: .lf
            ),
            expectedText: "你好\n🙂", expectedChanged: false,
            label: "幂等输入 changed 为 false（LF）"
        )

        // CRLF 幂等：目标 CRLF 且输入已规范时不报变化（标量比较）。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "a\r\nb\r\n", trimLines: true, collapseBlankLines: false,
                newline: .crlf
            ),
            expectedText: "a\r\nb\r\n", expectedChanged: false,
            label: "幂等输入 changed 为 false（CRLF）"
        )

        // LF -> CRLF 必须判为变化（防字素等价把 "\r\n" 与 "\n" 误判）。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "a\n", trimLines: true, collapseBlankLines: false,
                newline: .crlf
            ),
            expectedText: "a\r\n", expectedChanged: true,
            label: "LF 转 CRLF 判为变化"
        )

        // trimLines 关闭时行首尾空格原样保留。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "  a  \n b \n", trimLines: false, collapseBlankLines: false,
                newline: .lf
            ),
            expectedText: "  a  \n b \n", expectedChanged: false,
            label: "关闭裁剪时保留首尾空格"
        )

        // trimLines 只裁行首行尾：行内连续空格/制表符原样保留。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "a  b\t\tc\n", trimLines: true, collapseBlankLines: false,
                newline: .lf
            ),
            expectedText: "a  b\t\tc\n", expectedChanged: false,
            label: "行内空格保留（trimLines 只裁行首行尾）"
        )

        // 其他 Unicode 空白（NBSP U+00A0）不在 ASCII 裁剪范围内。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "\u{00A0}a\u{00A0}\n", trimLines: true,
                collapseBlankLines: false, newline: .lf
            ),
            expectedText: "\u{00A0}a\u{00A0}\n", expectedChanged: false,
            label: "非 ASCII 空白不裁剪"
        )

        // 空文本合法且未变化。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(text: ""),
            expectedText: "", expectedChanged: false,
            label: "空文本"
        )

        try await cleanup(fixture)
    }

    // MARK: - 测试 2：设置默认值与显式参数覆盖

    func testSettingsDefaultsAndExplicitOverrides() async throws {
        let fixture = try await makeFixture()

        // 未传显式参数：应用设置默认值（trimLines true / collapseBlankLines
        // false / newline lf），且不产生隐式写入（revision 仍为 0）。
        let before = try await fixture.settingsStore.snapshot(
            as: fixture.settingsRoute
        )
        XCTAssertEqual(before.revision, 0)
        XCTAssertEqual(before.values["trimLines"], JSONValue.bool(true))
        XCTAssertEqual(before.values["collapseBlankLines"], JSONValue.bool(false))
        XCTAssertEqual(before.values["newline"], JSONValue.string("lf"))

        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(text: "  a\r\n\r\n\r\n  b  \n"),
            expectedText: "a\n\n\nb\n", expectedChanged: true,
            label: "未传显式参数时应用设置默认值"
        )
        let afterRead = try await fixture.settingsStore.snapshot(
            as: fixture.settingsRoute
        )
        XCTAssertEqual(afterRead.revision, 0, "读取快照不得隐式写入设置")

        // 更新设置：关闭裁剪、启用空行折叠、换行改 CRLF。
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

        // 不传显式参数：改后设置值生效（保留空格、折叠空行、输出 CRLF）。
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(text: "  a\n\n\n  b  \n"),
            expectedText: "  a\r\n\r\n  b  \r\n", expectedChanged: true,
            label: "更新设置后未传显式参数取设置值"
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
            input: TextToolsNormalizeInput(
                text: "  a\n\n\n  b  \n", newline: .lf
            ),
            expectedText: "  a\n\n  b  \n", expectedChanged: true,
            label: "部分显式参数覆盖其余取设置值"
        )

        let afterAll = try await fixture.settingsStore.snapshot(
            as: fixture.settingsRoute
        )
        XCTAssertEqual(afterAll.revision, 1, "命令执行不得回写设置")

        try await cleanup(fixture)
    }

    // MARK: - 测试 3：按需激活、执行中取消与停用清理

    func testOnDemandActivationCancelAndCleanDeactivation() async throws {
        let fixture = try await makeFixture()

        // 休眠状态：目录已登记且已启用，但实例尚未创建。
        XCTAssertEqual(fixture.manager.state(for: fixture.pluginID), .dormant)
        XCTAssertEqual(fixture.recorder.createdCount, 0)

        // 经 CommandRouter.start 按需激活并真实执行成功（门闩未布防）。
        let firstOutput = try await runNormalize(
            fixture,
            TextToolsNormalizeInput(
                text: " hello \r\n", trimLines: true, collapseBlankLines: false,
                newline: .lf
            )
        )
        XCTAssertEqual(firstOutput.text, "hello\n")
        XCTAssertTrue(firstOutput.changed)
        XCTAssertEqual(fixture.manager.state(for: fixture.pluginID), .active)
        XCTAssertEqual(fixture.manager.generation(for: fixture.pluginID)?.sequence, 1)
        XCTAssertEqual(fixture.recorder.createdCount, 1)
        XCTAssertEqual(fixture.recorder.latestPlugin?.activatedRuntimes.count, 1)

        // 布防门闩：长耗时操作在 Handler 内挂起于 TaskBarrier。
        fixture.gate.arm()
        let call = try await fixture.router.start(
            fixture.definition,
            input: TextToolsNormalizeInput(text: "cancel-me\r\n"),
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        try await fixture.barrier.waitForArrivals(1, at: fixture.gate.phase)
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 1)

        // 取消确认 accepted 不代表终态；result() 必须抛 .cancelled。
        let ack = try await call.cancel()
        XCTAssertEqual(ack, .accepted)
        do {
            _ = try await call.result()
            XCTFail("执行中取消后不应成功交付结果")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled, "取消终态应为 cancelled：\(error)")
        } catch {
            XCTFail("取消后应抛 PluginError，实际：\(error)")
        }
        XCTAssertEqual(fixture.coordinator.activeOperationCount, 0)
        XCTAssertTrue(
            fixture.observer.committedSnapshots().contains { $0.status == .cancelled },
            "协调器应提交 cancelled 终态"
        )
        fixture.gate.disarm()

        // 停用：插件记录停用原因一次，作用域回收报告干净。
        let record = try await fixture.manager.deactivate(
            pluginID: fixture.pluginID, reason: .disabled
        )
        XCTAssertEqual(record.state, .dormant)
        XCTAssertEqual(record.lastCloseReport?.isClean, true)
        XCTAssertGreaterThanOrEqual(record.lastCloseReport?.releasedCount ?? 0, 1)
        XCTAssertEqual(
            fixture.recorder.latestPlugin?.deactivationReasons, [.disabled],
            "停用应记录原因且仅一次"
        )
        XCTAssertEqual(
            fixture.recorder.latestPlugin?.trackedTokens.count, 0,
            "停用后本体不应再持有作用域令牌记账"
        )

        try await cleanup(fixture)
    }

    // MARK: - 测试 4：无系统剪贴板副作用与零泄漏

    func testNoSystemClipboardSideEffectsAndNoLeaks() async throws {
        // 独立领域计算：混合换行统一、组合字符与 ZWJ 原样保留，
        // 全过程不导入 AppKit、不读写系统剪贴板（见文件头注释）。
        let direct = TextToolsDomain.normalize(
            "e\u{0301} 👨‍👩‍👧‍👦 \r\n", trimLines: true,
            collapseBlankLines: false, newline: .lf
        )
        XCTAssertEqual(direct.text, "e\u{0301} 👨‍👩‍👧‍👦\n")
        assertScalarsEqual("e\u{0301} 👨‍👩‍👧‍👦\n", direct.text, "独立领域计算")
        XCTAssertTrue(direct.changed)

        let crlfChanged = TextToolsDomain.normalize(
            "a\r\n", trimLines: true, collapseBlankLines: false, newline: .lf
        )
        XCTAssertEqual(crlfChanged.text, "a\n")
        XCTAssertTrue(crlfChanged.changed, "CRLF 转 LF 必须判为变化")

        // 完整端到端再执行一次（真实路由离线纯计算）。
        let fixture = try await makeFixture()
        try await assertNormalize(
            fixture,
            input: TextToolsNormalizeInput(
                text: "  你好\r\n🙂  \r\n", trimLines: true,
                collapseBlankLines: false, newline: .lf
            ),
            expectedText: "你好\n🙂\n", expectedChanged: true,
            label: "端到端离线纯计算"
        )

        // 清理临时目录后归零（cleanup 内含 assertNoLeaks）。
        try await cleanup(fixture)
        XCTAssertTrue(fixture.storage.isCleanedUp)
        XCTAssertEqual(fixture.counter.totalActiveCount, 0)
    }
}
