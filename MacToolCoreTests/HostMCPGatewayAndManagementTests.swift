//
// HostMCPGatewayAndManagementTests.swift
// MacToolCoreTests（宿主集成测试面）
//
// W4 Track 1 实测：
// - StandardCapabilityID.all 全部 28 项标准能力的中文 capabilityTitle；
// - HostMCPGatewaySnapshot 对已启用/停用插件的工具聚合、同名冲突诊断、
//   默认 vs 自定义 socket 的接入命令与合法 JSON 配置，以及真实
//   mcpServer.start()/stop() 状态切换（纯值快照与平台捕获双路径）；
// - ProductionPluginManagementPageHandler 对 extensionHost 插件包的
//   条目映射（TS 标记/运行模式/MCP 工具名）与 install/enable/
//   activate/disable/uninstall 成功后的 onStateChanged 回调实发。
//

import ExtensionTransport
import Foundation
@testable import MacTool
import PlatformServices
import PluginKernel
import PluginSDK
import PluginUI
import XCTest

/// 状态变更计数器（线程安全）：验证 onStateChanged 回调实际触发次数。
private final class GatewayStateChangeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCount = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedCount
    }

    func increment() {
        lock.lock()
        storedCount += 1
        lock.unlock()
    }
}

/// 诊断替身：丢弃全部组装诊断事件。
private struct GatewayTestDiagnostics: PluginPlatformDiagnosticsSink {
    func record(_ event: PluginPlatformDiagnosticEvent) {}
}

/// 命令处理器替身：原样回显输入。
private struct GatewayStubHandler: CommandHandler {
    func execute(_ input: JSONValue, context: any OperationContext) async throws -> JSONValue {
        input
    }
}

/// 原生插件替身模块：把清单首条命令绑定到回显处理器。
@MainActor
private final class GatewayStubModule: PluginModule, NativePlugin {
    let command: CommandDefinition<JSONValue, JSONValue>

    init(manifest: PluginManifest) throws {
        guard let declared = manifest.contributions.commands.first else {
            throw PluginError.invalidState("测试清单缺少命令声明")
        }
        command = CommandDefinition(
            id: declared.id,
            inputSchema: declared.inputSchema,
            outputSchema: declared.outputSchema,
            effect: .pure
        )
    }

    func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(command, handler: GatewayStubHandler())
    }

    func activate(context: any PluginContext) async throws {}

    func deactivate(reason: DeactivationReason) async {}
}

/// 管理处理器夹具：隔离临时根 + 真实目录/存储/激活器/宿主（内置原生插件
/// 以内置清单注入，handler 经环境注入捕获状态变更回调）。
@MainActor
private final class GatewayHandlerFixture {
    let root: URL
    let catalog: PluginCatalog
    let store: PluginManagementStore
    let clock = SystemMonotonicOperationClock()
    let activator: ProductionPluginActivator
    let host: PluginPlatformHost
    let module: GatewayStubModule
    let updates: PluginUpdateTransaction
    let counter = GatewayStateChangeCounter()

    init(manifest: PluginManifest, enabled: Bool) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-gateway-handler-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = PluginManagementStore(directory: root, clock: clock)
        _ = try store.save(records: [ManagedPluginRecord(
            pluginID: manifest.id,
            activeVersion: manifest.version,
            enabledIntent: enabled,
            grantedCapabilities: [],
            configurationMetadata: .object([:]),
            updatedAtMilliseconds: 0
        )])
        catalog = PluginCatalog()
        module = try GatewayStubModule(manifest: manifest)
        let module = self.module
        activator = try ProductionPluginActivator(
            catalog: catalog, platformDirectory: root, operationClock: clock,
            managementStore: store,
            makeNativeInstance: { _ in NativePluginInstance(module: module, plugin: module) }
        )
        updates = PluginUpdateTransaction(
            catalog: catalog, managementStore: store,
            journal: UpdateRecoveryJournal(directory: root, clock: clock), clock: clock
        )
        host = PluginPlatformHost(
            platformDirectory: root, catalog: catalog, managementStore: store,
            dependencyResolver: DependencyResolver(catalog: catalog),
            packageVerifier: ProductionPluginPackageVerifier(
                hostArchitecture: ProductionHostArchitecture.value
            ),
            verificationMode: .development, activator: activator,
            diagnostics: GatewayTestDiagnostics(),
            clock: ProductionPluginPlatformClock(monotonicClock: clock),
            builtInManifests: [manifest]
        )
        let host = self.host
        activator.activateThroughHost = { try await host.activatePlugin(pluginID: $0) }
        activator.workflowNodeExecutor = HostWorkflowNodeExecutor(host: host, catalog: catalog)
    }

    /// 组装带计数回调的管理处理器（授权恒放行）。
    func makeHandler() -> ProductionPluginManagementPageHandler {
        let counter = self.counter
        return ProductionPluginManagementPageHandler(
            catalog: catalog, managementStore: store, activator: activator, host: host,
            diagnosticsCenter: PluginDiagnosticsCenter(), platformDirectory: root, clock: clock,
            updateTransaction: updates,
            environment: PluginManagementEnvironment(
                authorize: { _, _ in true },
                onStateChanged: { counter.increment() }
            )
        )
    }

    func cleanup() async {
        _ = await host.shutdown(deadlineMilliseconds: 1_000)
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
final class HostMCPGatewayAndManagementTests: XCTestCase {
    // MARK: 能力中文标题

    /// 28 项标准能力全部有非空中文标题（不回显 rawValue），遗留 5 项同样。
    func testAllStandardCapabilitiesHaveChineseTitles() throws {
        XCTAssertEqual(StandardCapabilityID.all.count, 28)
        for capabilityID in StandardCapabilityID.all {
            let title = capabilityTitle(capabilityID)
            XCTAssertFalse(title.isEmpty, "能力 \(capabilityID.rawValue) 标题为空")
            XCTAssertNotEqual(title, capabilityID.rawValue)
        }
        for raw in ["input.listen", "input.post", "screen.capture",
                    "applications.enumerate", "applications.activate"] {
            let title = capabilityTitle(try CapabilityID(raw))
            XCTAssertFalse(title.isEmpty)
            XCTAssertNotEqual(title, raw)
        }
    }

    // MARK: 快照纯值（默认 vs 自定义 socket）

    /// 默认 socket：参数仅 mcp；自定义 socket：显式 --socket；
    /// 两路 Claude 命令格式与 JSON 配置均严格可解析（含路径空格引用）。
    func testSnapshotSocketArgumentsClaudeCommandAndJSONConfig() throws {
        let defaultPath = "/tmp/mactool-default/mcp.sock"
        let cliPath = "/opt/mactool/bin/mactool-plugin"
        let defaultSnapshot = HostMCPGatewaySnapshot(
            isRunning: true, socketPath: defaultPath, defaultSocketPath: defaultPath,
            tools: [], conflicts: [], cliExecutablePath: cliPath
        )
        XCTAssertEqual(defaultSnapshot.mcpArguments, ["mcp"])
        XCTAssertEqual(
            defaultSnapshot.claudeCodeCommand,
            "claude mcp add mactool -- /opt/mactool/bin/mactool-plugin mcp"
        )
        let defaultConfig = try clientConfig(of: defaultSnapshot)
        XCTAssertEqual(defaultConfig.command, cliPath)
        XCTAssertEqual(defaultConfig.args, ["mcp"])

        let customSnapshot = HostMCPGatewaySnapshot(
            isRunning: false, socketPath: "/tmp/mactool-custom.sock",
            defaultSocketPath: defaultPath,
            tools: [], conflicts: [], cliExecutablePath: "/opt/My Tools/mactool-plugin"
        )
        XCTAssertEqual(
            customSnapshot.mcpArguments,
            ["mcp", "--socket", "/tmp/mactool-custom.sock"]
        )
        XCTAssertTrue(customSnapshot.claudeCodeCommand.hasPrefix("claude mcp add mactool -- "))
        XCTAssertTrue(customSnapshot.claudeCodeCommand.contains("'/opt/My Tools/mactool-plugin'"))
        XCTAssertTrue(customSnapshot.claudeCodeCommand.contains("--socket /tmp/mactool-custom.sock"))
        let customConfig = try clientConfig(of: customSnapshot)
        XCTAssertEqual(customConfig.command, "/opt/My Tools/mactool-plugin")
        XCTAssertEqual(customConfig.args, ["mcp", "--socket", "/tmp/mactool-custom.sock"])
    }

    // MARK: 快照平台捕获（聚合/冲突/启停）

    /// 平台捕获：仅启用插件工具聚合（停用插件 excluded）、同名冲突先到保留、
    /// 显示名补充、自定义 socket 参数，以及真实 start/stop 状态切换。
    func testSnapshotCaptureAggregatesEnabledToolsConflictsAndStartStop() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-gateway-capture-\(UUID().uuidString)", isDirectory: true)
        let baseDirectory = tempRoot.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        // sun_path 上限 104 字节：自定义 socket 使用短路径。
        let socketDirectory = URL(
            fileURLWithPath: "/tmp/mactool-gw-\(UUID().uuidString.prefix(8))", isDirectory: true
        )
        try FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: true)
        let socketPath = socketDirectory.appendingPathComponent("mcp.sock").path
        let platform = try XCTUnwrap(ProductionPluginPlatform.makeIfAvailable(
            baseDirectory: baseDirectory,
            mcpSocketPath: socketPath,
            presentsPanels: false
        ))
        do {
            let manifestA = try mcpManifest(
                id: "com.example.mcp-a", name: "Alpha MCP",
                tools: [
                    (name: "alpha_tool", suffix: "alpha", description: "Alpha 工具"),
                    (name: "shared_tool", suffix: "shared", description: "共享工具甲")
                ]
            )
            let manifestB = try mcpManifest(
                id: "com.example.mcp-b", name: "Beta MCP",
                tools: [
                    (name: "beta_tool", suffix: "beta", description: "Beta 工具"),
                    (name: "shared_tool", suffix: "shared", description: "共享工具乙")
                ]
            )
            let manifestC = try mcpManifest(
                id: "com.example.mcp-c", name: "Gamma MCP",
                tools: [
                    (name: "disabled_tool", suffix: "disabled", description: "停用工具"),
                    (name: "shared_tool", suffix: "shared", description: "共享工具丙")
                ]
            )
            for manifest in [manifestA, manifestB, manifestC] {
                try platform.catalog.register(manifest)
            }
            try seedRecord(platform: platform, manifest: manifestA, enabled: true)
            try seedRecord(platform: platform, manifest: manifestB, enabled: true)
            try seedRecord(platform: platform, manifest: manifestC, enabled: false)

            let snapshot = HostMCPGatewaySnapshot.capture(
                platform: platform, cliExecutablePath: "/opt/mactool-plugin"
            )
            XCTAssertFalse(snapshot.isRunning)
            XCTAssertEqual(snapshot.socketPath, socketPath)
            XCTAssertEqual(
                snapshot.defaultSocketPath,
                MCPGatewayServer.socketPath(dataDirectory: platform.platformDirectory)
            )
            XCTAssertNotEqual(snapshot.socketPath, snapshot.defaultSocketPath)
            XCTAssertEqual(snapshot.cliExecutablePath, "/opt/mactool-plugin")
            XCTAssertEqual(snapshot.mcpArguments, ["mcp", "--socket", socketPath])
            XCTAssertEqual(snapshot.tools.map(\.name), ["alpha_tool", "shared_tool", "beta_tool"])
            XCTAssertEqual(snapshot.tools.first?.pluginName, "Alpha MCP")
            XCTAssertEqual(
                snapshot.tools.first { $0.name == "shared_tool" }?.pluginID.rawValue,
                "com.example.mcp-a"
            )
            XCTAssertEqual(
                snapshot.tools.first { $0.name == "shared_tool" }?.commandID.rawValue,
                "com.example.mcp-a.shared"
            )
            XCTAssertFalse(snapshot.tools.contains { $0.name == "disabled_tool" })
            XCTAssertEqual(snapshot.conflicts.count, 1)
            XCTAssertEqual(snapshot.conflicts.first?.toolName, "shared_tool")
            XCTAssertEqual(snapshot.conflicts.first?.keptPluginID.rawValue, "com.example.mcp-a")
            XCTAssertEqual(
                snapshot.conflicts.first?.conflictingPluginID.rawValue, "com.example.mcp-b"
            )

            // 真实启停切换：start 后捕获为运行中，stop 后回已停止。
            let server = platform.extensionHostComposition.mcpServer
            try server.start()
            XCTAssertTrue(
                HostMCPGatewaySnapshot.capture(platform: platform).isRunning
            )
            server.stop()
            XCTAssertFalse(
                HostMCPGatewaySnapshot.capture(platform: platform).isRunning
            )
        } catch {
            await platform.shutdown()
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: socketDirectory)
            throw error
        }
        await platform.shutdown()
        try? FileManager.default.removeItem(at: tempRoot)
        try? FileManager.default.removeItem(at: socketDirectory)
    }

    /// 平台捕获（默认 socket）：socketPath 与 defaultSocketPath 相等时参数仅 mcp。
    func testSnapshotCaptureDefaultSocketOmitsSocketArgument() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-gateway-default-\(UUID().uuidString)", isDirectory: true)
        let baseDirectory = tempRoot.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let platform = try XCTUnwrap(ProductionPluginPlatform.makeIfAvailable(
            baseDirectory: baseDirectory, presentsPanels: false
        ))
        do {
            let snapshot = HostMCPGatewaySnapshot.capture(
                platform: platform, cliExecutablePath: "mactool-plugin"
            )
            XCTAssertEqual(snapshot.socketPath, snapshot.defaultSocketPath)
            XCTAssertEqual(snapshot.mcpArguments, ["mcp"])
            XCTAssertEqual(
                snapshot.claudeCodeCommand,
                "claude mcp add mactool -- mactool-plugin mcp"
            )
            XCTAssertTrue(snapshot.tools.isEmpty)
            XCTAssertTrue(snapshot.conflicts.isEmpty)
            let config = try clientConfig(of: snapshot)
            XCTAssertEqual(config.command, "mactool-plugin")
            XCTAssertEqual(config.args, ["mcp"])
        } catch {
            await platform.shutdown()
            try? FileManager.default.removeItem(at: tempRoot)
            throw error
        }
        await platform.shutdown()
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: 管理处理器（extensionHost 条目 + 安装回调）

    /// 安装 extensionHost 包后 loadEntries 映射 TS 标记/运行模式/MCP 工具名，
    /// 且 installPackage 成功实际触发 onStateChanged。
    func testManagementHandlerMapsExtensionHostEntryAndFiresInstallCallback() async throws {
        let fixture = try GatewayHandlerFixture(manifest: try nativeManifest(), enabled: false)
        do {
            let handler = fixture.makeHandler()
            let source = fixture.root.appendingPathComponent("source-ts", isDirectory: true)
            try writeExtensionPackage(at: source, manifest: try extensionHostManifest())
            try await handler.installPackage(from: source) { _ in true }
            XCTAssertEqual(fixture.counter.count, 1, "installPackage 成功应触发 onStateChanged")

            let entries = try await handler.loadEntries()
            let entry = try XCTUnwrap(
                entries.first { $0.pluginID.rawValue == "com.example.gateway-ts" }
            )
            XCTAssertTrue(entry.isExtensionHost)
            XCTAssertEqual(entry.executionModeLabel, "TypeScript (Extension Host)")
            XCTAssertEqual(entry.mcpToolNames, ["gateway_ts_echo", "gateway_ts_status"])
            XCTAssertTrue(entry.hasManagementRecord)

            let nativeEntry = try XCTUnwrap(
                entries.first { $0.pluginID.rawValue == "com.example.gateway-native" }
            )
            XCTAssertFalse(nativeEntry.isExtensionHost)
            XCTAssertEqual(nativeEntry.executionModeLabel, "进程内")
            XCTAssertTrue(nativeEntry.mcpToolNames.isEmpty)
        } catch {
            await fixture.cleanup()
            throw error
        }
        await fixture.cleanup()
    }

    // MARK: 管理处理器（启停/激活/卸载回调）

    /// enable/activate/disable/uninstall 成功后均实际触发 onStateChanged。
    func testManagementHandlerFiresCallbacksOnEnableActivateDisableUninstall() async throws {
        let fixture = try GatewayHandlerFixture(manifest: try nativeManifest(), enabled: false)
        do {
            let handler = fixture.makeHandler()
            let pluginID = try PluginID("com.example.gateway-native")
            _ = await fixture.host.bootstrap()
            XCTAssertEqual(fixture.counter.count, 0)

            try await handler.enable(pluginID: pluginID)
            XCTAssertEqual(fixture.counter.count, 1)
            let activated = await fixture.host.activatedPluginIDs()
            XCTAssertTrue(activated.contains(pluginID))

            try await handler.activate(pluginID: pluginID)
            XCTAssertEqual(fixture.counter.count, 2)

            try await handler.disable(pluginID: pluginID)
            XCTAssertEqual(fixture.counter.count, 3)

            try await handler.uninstall(pluginID: pluginID, disposition: .retainData)
            XCTAssertEqual(fixture.counter.count, 4)
            XCTAssertNil(try fixture.store.record(for: pluginID))
            XCTAssertNil(fixture.catalog.manifest(for: pluginID))
        } catch {
            await fixture.cleanup()
            throw error
        }
        await fixture.cleanup()
    }

    /// ProductionPluginPlatform.makePluginManagementPageHandler 状态变更后自动刷新
    /// 命令面板、热键注册表与 WebView 根目录，无需手工调用 refreshCommandPalette。
    func testProductionManagementHandlerAutoRefreshesExtensionHostState() async throws {
        guard let nodeURL = NodeRuntimeLocator.locate(),
              let scriptURL = ExtensionHostScriptLocator.locate() else {
            throw XCTSkip("本机无可用 Node.js 或 host.mjs，跳过自动刷新联调断言")
        }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-auto-refresh-\(UUID().uuidString)", isDirectory: true)
        let baseDirectory = tempRoot.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let platform = try XCTUnwrap(ProductionPluginPlatform.makeIfAvailable(
            baseDirectory: baseDirectory,
            hostScriptPath: scriptURL.path,
            nodeExecutableURL: nodeURL,
            presentsPanels: false
        ))
        do {
            let id = "com.example.auto-refresh"
            let manifest = try autoRefreshManifest(id: id)
            let source = tempRoot.appendingPathComponent("source", isDirectory: true)
            try writeExtensionPackage(at: source, manifest: manifest)
            let handler = platform.makePluginManagementPageHandler()
            try await handler.installPackage(from: source) { _ in true }
            XCTAssertTrue(platform.extensionHostComposition.commandPaletteModel.entries.isEmpty)

            try await handler.enable(pluginID: manifest.id)
            XCTAssertTrue(
                platform.extensionHostComposition.commandPaletteModel.entries.contains {
                    $0.commandID == "\(id).echo"
                }
            )
            let shortcut = try XCTUnwrap(ShortcutDescriptor.parse("Option+Command+T"))
            XCTAssertEqual(
                platform.extensionHostComposition.hotkeyRegistry.matchingBinding(
                    keyCode: shortcut.keyCode, modifiers: shortcut.modifiers
                )?.commandID.rawValue,
                "\(id).echo"
            )
            XCTAssertNotNil(platform.extensionHostComposition.webViewRoots[id])

            try await handler.disable(pluginID: manifest.id)
            XCTAssertFalse(
                platform.extensionHostComposition.commandPaletteModel.entries.contains {
                    $0.commandID == "\(id).echo"
                }
            )
            XCTAssertNil(
                platform.extensionHostComposition.hotkeyRegistry.matchingBinding(
                    keyCode: shortcut.keyCode, modifiers: shortcut.modifiers
                )
            )

            try await handler.uninstall(pluginID: manifest.id, disposition: .purgeData)
            XCTAssertNil(platform.extensionHostComposition.webViewRoots[id])
        } catch {
            await platform.shutdown()
            try? FileManager.default.removeItem(at: tempRoot)
            throw error
        }
        await platform.shutdown()
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: 夹具构造

    private func autoRefreshManifest(id: String) throws -> PluginManifest {
        try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(id), "name": .string("Auto Refresh TS"), "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("extensionHost"),
                "entry": .string("dist/index.mjs"),
                "webviewRoot": .string("dist/web")
            ]),
            "platform": .object(["os": .string("macos"), "minimumVersion": .string("14.0")]),
            "activation": .array([.string("onCommand:\(id).echo")]),
            "capabilities": .array([]),
            "contributions": .object([
                "commands": .array([commandJSON(id + ".echo", "自动刷新回显")]),
                "hotkeys": .array([
                    .object(["command": .string(id + ".echo"), "defaultShortcut": .string("Option+Command+T")])
                ]),
                "views": .array([
                    .object([
                        "id": .string("main"), "title": .string("主视图"),
                        "command": .string(id + ".echo"), "kind": .string("webview"),
                        "entry": .string("index.html")
                    ])
                ])
            ])
        ]))
    }

    /// 解析快照 clientConfigJSON 为 (command, args)，验证严格合法 JSON。
    private func clientConfig(
        of snapshot: HostMCPGatewaySnapshot
    ) throws -> (command: String, args: [String]) {
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(snapshot.clientConfigJSON.utf8)) as? [String: Any]
        )
        let servers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
        let mactool = try XCTUnwrap(servers["mactool"] as? [String: Any])
        let command = try XCTUnwrap(mactool["command"] as? String)
        let args = try XCTUnwrap(mactool["args"] as? [String])
        return (command: command, args: args)
    }

    /// 向平台管理存储播种插件记录（启用意图按入参）。
    private func seedRecord(
        platform: ProductionPluginPlatform, manifest: PluginManifest, enabled: Bool
    ) throws {
        let record = try ManagedPluginRecord(
            pluginID: manifest.id,
            activeVersion: manifest.version,
            enabledIntent: enabled,
            grantedCapabilities: [],
            configurationMetadata: .object([:]),
            updatedAtMilliseconds: 0
        )
        _ = try platform.managementStore.upsert(record)
    }

    /// 命令贡献 JSON（与既有测试夹具同形态）。
    private func commandJSON(_ id: String, _ title: String) -> JSONValue {
        .object([
            "id": .string(id), "title": .string(title),
            "inputSchema": .object(["type": .string("object")]),
            "outputSchema": .object(["type": .string("object")]),
            "effect": .string("localMutation")
        ])
    }

    /// 含 MCP 工具贡献的 extensionHost 清单（工具路由至同清单命令）。
    private func mcpManifest(
        id: String, name: String,
        tools: [(name: String, suffix: String, description: String)]
    ) throws -> PluginManifest {
        let commands = tools.map { commandJSON("\(id).\($0.suffix)", $0.name) }
        let mcpTools = tools.map { tool in
            JSONValue.object([
                "name": .string(tool.name),
                "description": .string(tool.description),
                "command": .string("\(id).\(tool.suffix)"),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "text": .object(["type": .string("string")])
                    ])
                ])
            ])
        }
        return try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(id), "name": .string(name), "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("extensionHost"),
                "entry": .string("dist/index.mjs"),
                "webviewRoot": .string("dist/web")
            ]),
            "platform": .object([
                "os": .string("macos"), "minimumVersion": .string("14.0")
            ]),
            "activation": .array(tools.prefix(1).map { .string("onCommand:\(id).\($0.suffix)") }),
            "capabilities": .array([
                .object(["id": .string("storage.kv.get"), "purpose": .string("读取 KV")])
            ]),
            "contributions": .object([
                "commands": .array(commands),
                "mcpTools": .array(mcpTools)
            ])
        ]))
    }

    /// 内置原生（inProcess）测试清单：单回显命令、无能力声明（启用免授权弹窗）。
    private func nativeManifest() throws -> PluginManifest {
        let id = "com.example.gateway-native"
        return try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(id), "name": .string("Gateway Native"), "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("inProcess"),
                "module": .string("GatewayStub"), "entrySymbol": .string("GatewayStub")
            ]),
            "contributions": .object([
                "commands": .array([commandJSON(id + ".echo", "回显")])
            ])
        ]))
    }

    /// extensionHost 测试清单：两命令 + 两 MCP 工具（供安装映射断言）。
    private func extensionHostManifest() throws -> PluginManifest {
        let id = "com.example.gateway-ts"
        return try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(id), "name": .string("Gateway TS"), "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("extensionHost"),
                "entry": .string("dist/index.mjs"),
                "webviewRoot": .string("dist/web")
            ]),
            "platform": .object([
                "os": .string("macos"), "minimumVersion": .string("14.0")
            ]),
            "activation": .array([.string("onCommand:com.example.gateway-ts.echo")]),
            "capabilities": .array([
                .object(["id": .string("storage.kv.get"), "purpose": .string("读取 KV")]),
                .object(["id": .string("storage.kv.set"), "purpose": .string("写入 KV")])
            ]),
            "contributions": .object([
                "commands": .array([
                    commandJSON(id + ".echo", "回显"),
                    commandJSON(id + ".status", "状态")
                ]),
                "mcpTools": .array([
                    .object([
                        "name": .string("gateway_ts_echo"),
                        "description": .string("回显文本"),
                        "command": .string(id + ".echo"),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "text": .object(["type": .string("string")])
                            ])
                        ])
                    ]),
                    .object([
                        "name": .string("gateway_ts_status"),
                        "description": .string("查询状态"),
                        "command": .string(id + ".status"),
                        "inputSchema": .object(["type": .string("object")])
                    ])
                ])
            ])
        ]))
    }

    /// 写出完整 extensionHost 插件包（manifest + integrity + 入口与网页）。
    private func writeExtensionPackage(at directory: URL, manifest: PluginManifest) throws {
        let entryURL = directory.appendingPathComponent("dist/index.mjs")
        let webURL = directory.appendingPathComponent("dist/web/index.html")
        let manifestURL = directory.appendingPathComponent("manifest.json")
        try FileManager.default.createDirectory(
            at: entryURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: webURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("export default { commands: {} };\n".utf8).write(to: entryURL)
        try Data("<html><body>gateway-ts</body></html>".utf8).write(to: webURL)
        try Data(StrictJSON.encode(manifest.jsonRepresentation)).write(to: manifestURL)

        func fileEntry(_ relativePath: String, _ url: URL) throws -> JSONValue {
            let bytes = try Data(contentsOf: url)
            return .object([
                "relativePath": .string(relativePath),
                "byteCount": .number(.int(Int64(bytes.count))),
                "sha256Hex": .string(ResourceObjectStore.sha256Hex(bytes)),
                "kind": .string("regularFile")
            ])
        }
        let integrity: JSONValue = .object([
            "pluginID": .string(manifest.id.rawValue),
            "packageVersion": .string(manifest.version.description),
            "declaredArchitectures": .array([.string("noarch")]),
            "files": .array([
                try fileEntry("manifest.json", manifestURL),
                try fileEntry("dist/index.mjs", entryURL),
                try fileEntry("dist/web/index.html", webURL)
            ])
        ])
        try Data(StrictJSON.encode(integrity))
            .write(to: directory.appendingPathComponent("integrity.json"))
    }
}
