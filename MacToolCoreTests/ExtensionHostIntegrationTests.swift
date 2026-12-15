//
// ExtensionHostIntegrationTests.swift
// MacToolCoreTests（宿主集成测试面）
//
// W2 T2.1 端到端实测：隔离临时 platformDirectory + 真实 Node 与
// Runtime/ExtensionHost/dist/host.mjs + 内存剪贴板替身，覆盖
// extensionHost 插件安装→bootstrap→激活→命令执行→能力路由（KV/剪贴板）、
// 未声明能力严格拒绝、真实 MCP 网关 Unix Socket 调用、开发热重载与优雅停机。
//

import AppKit
import Darwin
import ExtensionTransport
import Foundation
@testable import MacTool
import PlatformServices
import PluginKernel
import PluginSDK
import PluginUI
import XCTest

/// 极简 Unix Socket 行客户端：发送一行 JSON、读取一行响应（5 秒超时）。
private final class EHUnixSocketLineClient: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    private let fd: Int32
    private var buffer: [UInt8] = []

    init(socketPath: String) throws {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < pathCapacity else {
            throw Failure(message: "socket 路径过长")
        }
        withUnsafeMutableBytes(of: &address) { raw in
            let pathOffset = raw.count - pathCapacity
            for (index, byte) in bytes.enumerated() {
                raw[pathOffset + index] = byte
            }
            raw[pathOffset + bytes.count] = 0
        }
        let socketFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else {
            throw Failure(message: "socket 创建失败 errno \(Darwin.errno)")
        }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(
            socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                Darwin.connect(socketFD, rebound, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let errorNumber = Darwin.errno
            Darwin.close(socketFD)
            throw Failure(message: "connect 失败 errno \(errorNumber)")
        }
        fd = socketFD
    }

    func send(_ value: JSONValue) throws {
        let data = Data((StrictJSON.encodeString(value) + "\n").utf8)
        var offset = data.startIndex
        while offset < data.endIndex {
            let written = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                return Darwin.write(fd, base.advanced(by: offset), data.endIndex - offset)
            }
            guard written > 0 else {
                throw Failure(message: "write 失败 errno \(Darwin.errno)")
            }
            offset += written
        }
    }

    func receive() throws -> JSONValue {
        while let newlineIndex = buffer.firstIndex(of: 10) {
            let line = Array(buffer[..<newlineIndex])
            buffer.removeFirst(newlineIndex + 1)
            return try StrictJSON.parse(line)
        }
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = chunk.withUnsafeMutableBufferPointer { pointer in
                Darwin.read(fd, pointer.baseAddress, pointer.count)
            }
            guard count > 0 else {
                throw Failure(message: "read 结束/失败 errno \(Darwin.errno)")
            }
            buffer.append(contentsOf: chunk[..<count])
            if let newlineIndex = buffer.firstIndex(of: 10) {
                let line = Array(buffer[..<newlineIndex])
                buffer.removeFirst(newlineIndex + 1)
                return try StrictJSON.parse(line)
            }
        }
    }

    func close() {
        Darwin.close(fd)
    }
}

/// 管理页处理替身：单条停用记录，enable 后条目翻为启用意图（供 Presenter
/// 未加载/已加载两态对比，零真实存储与进程）。
private final class EHManagementFakeHandler: PluginManagementPageHandling,
    @unchecked Sendable {
    private let lock = NSLock()
    private var storedEnabledIntent = false
    private let targetPluginID: PluginID

    init(pluginID: PluginID) {
        targetPluginID = pluginID
    }

    func loadEntries() async throws -> [PluginManagementEntry] {
        let version = try SemanticVersion(parsing: "1.0.0")
        let enabledIntent = lock.withLock { storedEnabledIntent }
        return [PluginManagementEntry(
            pluginID: targetPluginID, displayName: "Fresh Enable",
            hasManagementRecord: true, activeVersion: version,
            enabledIntent: enabledIntent, isActivated: false,
            grantedCapabilities: [], healthLabel: .healthy, trustLabel: .unknown,
            hasRetainedData: false, updateAvailable: false
        )]
    }

    func enable(pluginID: PluginID) async throws {
        lock.withLock { storedEnabledIntent = true }
    }

    func disable(pluginID: PluginID) async throws {
        lock.withLock { storedEnabledIntent = false }
    }

    func activate(pluginID: PluginID) async throws {}

    func update(pluginID: PluginID) async throws {}

    func uninstall(
        pluginID: PluginID, disposition: PluginManagementUninstallDisposition
    ) async throws {}

    func restoreRetainedData(pluginID: PluginID) async throws {}

    func installPlaceholder() async throws {}
}

@MainActor
final class ExtensionHostIntegrationTests: XCTestCase {
    private let pluginID = try! PluginID("com.example.echo-host")
    private var echoCommandID: CommandID { try! CommandID("com.example.echo-host.echo") }
    private var probeCommandID: CommandID { try! CommandID("com.example.echo-host.probe-denied") }
    private var versionCommandID: CommandID { try! CommandID("com.example.echo-host.version") }

    private struct Fixture {
        let platform: ProductionPluginPlatform
        let tempRoot: URL
        let socketDirectory: URL
        let socketPath: String
        let clipboard: InMemoryClipboardPasteboard
    }

    // MARK: 夹具装配

    /// 安装真实 extensionHost 插件包并 bootstrap 激活（每用例隔离临时根）。
    private func makeFixture(startMCP: Bool) async throws -> Fixture {
        guard let nodeURL = NodeRuntimeLocator.locate() else {
            throw XCTSkip("本机无可用 Node.js，跳过 Extension Host 端到端实测")
        }
        guard let scriptURL = ExtensionHostScriptLocator.locate() else {
            throw XCTSkip("未找到 Runtime/ExtensionHost/dist/host.mjs，请先 npm run build")
        }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-eh-it-\(UUID().uuidString)", isDirectory: true)
        let baseDirectory = tempRoot.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        // sun_path 上限 104 字节：MCP socket 使用短路径（/tmp 下）。
        let socketDirectory = URL(fileURLWithPath: "/tmp/mactool-eh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: true)
        let socketPath = socketDirectory.appendingPathComponent("mcp.sock").path
        let clipboard = InMemoryClipboardPasteboard()
        let platform = try XCTUnwrap(ProductionPluginPlatform.makeIfAvailable(
            baseDirectory: baseDirectory,
            hostScriptPath: scriptURL.path,
            nodeExecutableURL: nodeURL,
            mcpSocketPath: socketPath,
            clipboardAdapter: clipboard,
            startBackgroundServices: startMCP,
            presentsPanels: false
        ))
        let source = tempRoot.appendingPathComponent("source", isDirectory: true)
        try writePackage(at: source, entryVersion: 1)
        try await platform.makePluginManagementPageHandler().installPackage(from: source) { _ in true }
        _ = try platform.managementStore.setEnabledIntent(true, for: pluginID)
        let report = await platform.host.bootstrap()
        XCTAssertEqual(report.activatedPluginIDs, [pluginID], "bootstrap 应激活 extensionHost 插件")
        platform.extensionHostComposition.refreshCommandPalette()
        return Fixture(
            platform: platform, tempRoot: tempRoot,
            socketDirectory: socketDirectory, socketPath: socketPath, clipboard: clipboard
        )
    }

    private func shutdown(_ fixture: Fixture) async {
        await fixture.platform.shutdown()
        try? FileManager.default.removeItem(at: fixture.tempRoot)
        try? FileManager.default.removeItem(at: fixture.socketDirectory)
    }

    private func invoke(
        _ fixture: Fixture, commandID: CommandID, input: JSONValue
    ) async throws -> JSONValue {
        try await fixture.platform.host.invokeCommand(
            commandID: commandID, input: input,
            options: CallOptions(requestedTotalBudgetMs: 30_000)
        )
    }

    // MARK: 用例 1：KV + 剪贴板端到端

    func testExtensionHostPluginExecutesKVAndClipboardThroughCapabilityRouter() async throws {
        let fixture = try await makeFixture(startMCP: false)
        do {
            let output = try await invoke(
                fixture, commandID: echoCommandID, input: .object(["text": .string("hello-host")])
            )
            XCTAssertEqual(output["text"], .string("hello-host"))
            XCTAssertEqual(output["stored"], .string("hello-host"), "storage.kv.set/get 应往返")
            XCTAssertEqual(fixture.clipboard.currentText, "hello-host", "clipboard.write 应落内存剪贴板替身")
            let kvFile = fixture.platform.extensionHostComposition.capabilitySuite.kvStorage.fileURL(for: pluginID)
            let kvText = try String(contentsOf: kvFile, encoding: .utf8)
            XCTAssertTrue(kvText.contains("hello-host"), "KV 应落盘 platformDirectory/kv：\(kvFile.path)")
            XCTAssertNotNil(
                fixture.platform.extensionHostComposition.webViewRoots[pluginID.rawValue],
                "extensionHost 插件 webviewRoot 应注册进统一根表"
            )
        } catch {
            await shutdown(fixture)
            throw error
        }
        await shutdown(fixture)
    }

    // MARK: 用例 2：未声明能力严格拒绝

    func testUndeclaredCapabilityIsStrictlyDenied() async throws {
        let fixture = try await makeFixture(startMCP: false)
        do {
            let output = try await invoke(fixture, commandID: probeCommandID, input: .object([:]))
            XCTAssertEqual(output["denied"], .bool(true), "未声明能力 secrets.get 应被拒绝")
            XCTAssertEqual(output["kind"], .string("permissionDenied"))
        } catch {
            await shutdown(fixture)
            throw error
        }
        await shutdown(fixture)
    }

    // MARK: 用例 3：MCP 网关真实 Socket

    func testMCPGatewayOverUnixSocketExecutesTSPluginCommand() async throws {
        let fixture = try await makeFixture(startMCP: true)
        do {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: fixture.socketPath),
                "MCP 网关应在 startBackgroundServices 后监听临时 socket"
            )
            let client = try EHUnixSocketLineClient(socketPath: fixture.socketPath)
            defer { client.close() }
            // 同步 socket 收发必须在后台线程执行：测试运行于 MainActor，
            // tools/call 的执行需占用主线程，同步阻塞读会与其死锁。
            func send(_ value: JSONValue) async throws {
                try await Task.detached { try client.send(value) }.value
            }
            func receive() async throws -> JSONValue {
                try await Task.detached { try client.receive() }.value
            }
            try await send(.object([
                "jsonrpc": .string("2.0"), "id": .number(.int(1)),
                "method": .string("initialize"),
                "params": .object(["protocolVersion": .string("2024-11-05")])
            ]))
            let initResponse = try await receive()
            XCTAssertEqual(initResponse["result"]?["protocolVersion"], .string("2024-11-05"))
            try await send(.object([
                "jsonrpc": .string("2.0"), "id": .number(.int(2)), "method": .string("tools/list")
            ]))
            let listResponse = try await receive()
            guard case .array(let entries)? = listResponse["result"]?["tools"] else {
                return XCTFail("tools/list 应回数组：\(listResponse)")
            }
            XCTAssertTrue(
                entries.compactMap { $0["name"] }.contains(.string("echo_host_echo")),
                "tools/list 应包含 echo_host_echo：\(entries)"
            )
            try await send(.object([
                "jsonrpc": .string("2.0"), "id": .number(.int(3)),
                "method": .string("tools/call"),
                "params": .object([
                    "name": .string("echo_host_echo"),
                    "arguments": .object(["text": .string("via-mcp")])
                ])
            ]))
            let callResponse = try await receive()
            XCTAssertEqual(callResponse["result"]?["isError"], .bool(false))
            let text = callResponse["result"]?["content"]?[0]?["text"]
            guard case .string(let payload)? = text else {
                return XCTFail("tools/call 应回文本内容：\(callResponse)")
            }
            XCTAssertTrue(payload.contains("via-mcp"), "MCP 调用应真正执行 TS 插件命令：\(payload)")
            client.close()
        } catch {
            await shutdown(fixture)
            throw error
        }
        await shutdown(fixture)
    }

    // MARK: 用例 4：热重载 + 优雅停机

    func testHotReloadPicksUpRewrittenEntryAndShutdownLeavesNoSocketOrProcess() async throws {
        let fixture = try await makeFixture(startMCP: true)
        do {
            let before = try await invoke(fixture, commandID: versionCommandID, input: .object([:]))
            XCTAssertEqual(before["version"], .number(.int(1)))
            let installedEntry = PluginPlatformPackageLayout.packageDirectory(
                platformDirectory: fixture.platform.platformDirectory,
                pluginID: pluginID, version: try SemanticVersion(parsing: "1.0.0")
            ).appendingPathComponent("dist/index.mjs")
            try Data(entrySource(version: 2).utf8).write(to: installedEntry)
            try await fixture.platform.extensionHostComposition.reloadExtensionHostPlugin(pluginID: pluginID)
            let after = try await invoke(fixture, commandID: versionCommandID, input: .object([:]))
            XCTAssertEqual(after["version"], .number(.int(2)), "reload 后应返回新版本输出")
            let echo = try await invoke(
                fixture, commandID: echoCommandID, input: .object(["text": .string("after-reload")])
            )
            XCTAssertEqual(echo["text"], .string("after-reload"))
            await fixture.platform.shutdown()
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: fixture.socketPath),
                "停机后 MCP socket 文件应清除"
            )
            let supervisor = fixture.platform.extensionHostComposition.supervisor
            let connected = await supervisor.hasActiveConnection
            let tokens = await supervisor.registeredTokenCount
            XCTAssertFalse(connected, "停机后共享 Extension Host 连接应断开（无残留进程）")
            XCTAssertEqual(tokens, 0)
        } catch {
            await shutdown(fixture)
            throw error
        }
        await shutdown(fixture)
    }

    // MARK: 用例 5：ShortcutDescriptor 纯解析

    func testShortcutDescriptorParsesModifiersKeysAndRejectsInvalid() {
        XCTAssertEqual(
            ShortcutDescriptor.parse("Option+Command+P"),
            ShortcutDescriptor(keyCode: 35, modifiers: [.option, .command])
        )
        XCTAssertEqual(
            ShortcutDescriptor.parse("Option+Shift+P"),
            ShortcutDescriptor(keyCode: 35, modifiers: [.option, .shift])
        )
        XCTAssertEqual(
            ShortcutDescriptor.parse("Control+Option+Space"),
            ShortcutDescriptor(keyCode: 49, modifiers: [.control, .option])
        )
        XCTAssertEqual(
            ShortcutDescriptor.parse("Command+1"),
            ShortcutDescriptor(keyCode: 18, modifiers: [.command])
        )
        XCTAssertEqual(
            ShortcutDescriptor.parse("Shift+Return"),
            ShortcutDescriptor(keyCode: 36, modifiers: [.shift])
        )
        XCTAssertEqual(
            ShortcutDescriptor.parse("Control+Escape"),
            ShortcutDescriptor(keyCode: 53, modifiers: [.control])
        )
        // 大小写与空白不敏感；别名与符号等价。
        XCTAssertEqual(
            ShortcutDescriptor.parse(" option + command + p "),
            ShortcutDescriptor.parse("Option+Command+P")
        )
        XCTAssertEqual(
            ShortcutDescriptor.parse("Cmd+Opt+K"),
            ShortcutDescriptor(keyCode: 40, modifiers: [.command, .option])
        )
        // 非法形态一律拒绝：空串、尾随加号、无按键、双按键、未知片段。
        for invalid in ["", "Option+", "Option+Command", "Option+Command+P+Q", "Option+Banana", "Command++P"] {
            XCTAssertNil(ShortcutDescriptor.parse(invalid), "应拒绝：\(invalid)")
        }
    }

    // MARK: 用例 6：热键注册表汇总、冲突先到保留与按键匹配

    func testHotkeyRegistrySummarizesEnabledPluginsFirstWinsAndMatchesKeys() throws {
        let manifestA = try contributionManifest(
            id: "com.example.hot-a", name: "热键甲",
            commandIDs: ["com.example.hot-a.search", "com.example.hot-a.space"],
            hotkeyJSON: [
                hotkeyJSON(command: "com.example.hot-a.search", shortcut: "Option+Command+P"),
                hotkeyJSON(command: "com.example.hot-a.space", shortcut: "Control+Option+Space")
            ]
        )
        let manifestB = try contributionManifest(
            id: "com.example.hot-b", name: "热键乙",
            commandIDs: ["com.example.hot-b.search", "com.example.hot-b.two"],
            hotkeyJSON: [
                hotkeyJSON(command: "com.example.hot-b.search", shortcut: "Option+Command+P"),
                hotkeyJSON(command: "com.example.hot-b.two", shortcut: "Option+Shift+2")
            ]
        )
        // 目录按 PluginID 排序发布，甲先到：重复的 Option+Command+P 甲保留、乙记冲突。
        let catalog = try PluginCatalog(manifests: [manifestB, manifestA])
        let idA = try PluginID("com.example.hot-a")
        let idB = try PluginID("com.example.hot-b")
        let registry = ExtensionHostHotkeyRegistry(allowsMonitors: false)
        registry.refresh(catalog: catalog, enabledPluginIDs: [idA, idB])

        XCTAssertEqual(registry.bindings.count, 3, "冲突后绑定应为 3 条：\(registry.bindings)")
        XCTAssertEqual(registry.conflicts.count, 1)
        XCTAssertEqual(registry.conflicts.first?.kept.pluginID, idA)
        XCTAssertEqual(registry.conflicts.first?.rejected.pluginID, idB)
        XCTAssertEqual(
            registry.matchingBinding(keyCode: 35, modifiers: [.option, .command])?.commandID.rawValue,
            "com.example.hot-a.search"
        )
        // 环境修饰位（CapsLock）归一后仍命中同一绑定。
        XCTAssertEqual(
            registry.matchingBinding(keyCode: 35, modifiers: [.option, .command, .capsLock])?.commandID.rawValue,
            "com.example.hot-a.search"
        )
        XCTAssertEqual(
            registry.matchingBinding(keyCode: 49, modifiers: [.control, .option])?.commandID.rawValue,
            "com.example.hot-a.space"
        )
        XCTAssertEqual(
            registry.matchingBinding(keyCode: 19, modifiers: [.option, .shift])?.commandID.rawValue,
            "com.example.hot-b.two"
        )
        XCTAssertNil(registry.matchingBinding(keyCode: 35, modifiers: [.command]))
        XCTAssertNil(registry.matchingBinding(keyCode: 0, modifiers: [.option, .command]))
        // 测试模式不挂载系统监听，停机移除亦幂等无操作。
        XCTAssertFalse(registry.isMonitorsInstalled)
        registry.removeAllMonitors()

        // 启用过滤：仅启用乙时冲突消失，Option+Command+P 改由乙持有。
        registry.refresh(catalog: catalog, enabledPluginIDs: [idB])
        XCTAssertEqual(registry.bindings.count, 2)
        XCTAssertTrue(registry.conflicts.isEmpty)
        XCTAssertEqual(
            registry.matchingBinding(keyCode: 35, modifiers: [.option, .command])?.commandID.rawValue,
            "com.example.hot-b.search"
        )
    }

    func testHotkeyRegistrySkipsInvalidShortcuts() throws {
        let manifest = try contributionManifest(
            id: "com.example.hot-c", name: "热键丙",
            commandIDs: ["com.example.hot-c.bad", "com.example.hot-c.good"],
            hotkeyJSON: [
                hotkeyJSON(command: "com.example.hot-c.bad", shortcut: "Fancy+P"),
                hotkeyJSON(command: "com.example.hot-c.good", shortcut: "Command+K")
            ]
        )
        let registry = ExtensionHostHotkeyRegistry(allowsMonitors: false)
        registry.refresh(manifests: [manifest])
        XCTAssertEqual(registry.bindings.map(\.commandID.rawValue), ["com.example.hot-c.good"])
        XCTAssertEqual(registry.invalidShortcuts.count, 1)
        XCTAssertEqual(registry.invalidShortcuts.first?.rawShortcut, "Fancy+P")
        XCTAssertEqual(
            registry.invalidShortcuts.first?.pluginID.rawValue, "com.example.hot-c"
        )
    }

    // MARK: 用例 7：WebView 清单继承、自定义 windowID 多窗口与同 ID 复用

    func testWebViewOpenInheritsManifestDefaultsAndReusesCustomWindowIDs() async throws {
        let webPluginID = try PluginID("com.example.webview-host")
        let manifest = try contributionManifest(
            id: webPluginID.rawValue, name: "WebView 宿主",
            commandIDs: ["com.example.webview-host.open", "com.example.webview-host.search"],
            hotkeyJSON: [
                hotkeyJSON(command: "com.example.webview-host.search", shortcut: "Option+Command+J")
            ],
            viewJSON: [.object([
                "id": .string("main"),
                "title": .string("清单主窗口"),
                "command": .string("com.example.webview-host.open"),
                "kind": .string("webview"),
                "entry": .string("pages/main.html"),
                "window": .object([
                    "style": .string("floatingPanel"),
                    "width": .number(.int(880)),
                    "height": .number(.int(640)),
                    "pinnable": .bool(true)
                ])
            ])]
        )
        let (composition, store, tempRoot) = try makeHeadlessComposition(manifest: manifest)
        do {
            // 装配默认注入捆绑 Node 路径；命令面板刷新同步热键注册表（测试不挂监听）。
            XCTAssertEqual(
                composition.bundledNodePath,
                Bundle.main.resourceURL?.appendingPathComponent("runtime/node").path
            )
            try store.upsert(ManagedPluginRecord(
                pluginID: webPluginID,
                activeVersion: try SemanticVersion(parsing: "1.0.0"),
                enabledIntent: true,
                grantedCapabilities: [],
                configurationMetadata: .object([:]),
                updatedAtMilliseconds: 1
            ))
            composition.refreshCommandPalette()
            XCTAssertEqual(
                composition.hotkeyRegistry.matchingBinding(
                    keyCode: 38, modifiers: [.option, .command]
                )?.commandID.rawValue,
                "com.example.webview-host.search"
            )
            XCTAssertFalse(composition.hotkeyRegistry.isMonitorsInstalled)

            let responder = composition.uiResponder
            // 仅传 viewID：title/entry/width/height/style/pinnable 全部由清单继承。
            let opened = try await responder.handle(
                capability: StandardCapabilityID.uiWebviewOpen,
                input: .object(["viewID": .string("main")]),
                callerPluginID: webPluginID
            )
            XCTAssertEqual(opened["windowID"], .string("com.example.webview-host/main"))
            let mainWindowID = "com.example.webview-host/main"
            let mainController = try XCTUnwrap(responder.webViewControllers[mainWindowID])
            XCTAssertEqual(mainController.spec.title, "清单主窗口")
            XCTAssertEqual(mainController.spec.entry, "pages/main.html")
            XCTAssertEqual(mainController.spec.width, 880)
            XCTAssertEqual(mainController.spec.height, 640)
            XCTAssertEqual(mainController.spec.style, .floatingPanel)
            XCTAssertTrue(mainController.spec.pinnable)

            // 显式字段覆盖清单缺省，其余字段仍继承。
            _ = try await responder.handle(
                capability: StandardCapabilityID.uiWebviewOpen,
                input: .object([
                    "viewID": .string("main"), "title": .string("覆盖标题"),
                    "width": .number(.int(1000)), "windowID": .string("win-override")
                ]),
                callerPluginID: webPluginID
            )
            let overrideController = try XCTUnwrap(responder.webViewControllers["win-override"])
            XCTAssertEqual(overrideController.spec.title, "覆盖标题")
            XCTAssertEqual(overrideController.spec.width, 1000)
            XCTAssertEqual(overrideController.spec.height, 640)
            XCTAssertEqual(overrideController.spec.entry, "pages/main.html")

            // 自定义 windowID 多窗口共存（review-1/review-2 互不干扰）。
            for windowID in ["review-1", "review-2"] {
                let openedReview = try await responder.handle(
                    capability: StandardCapabilityID.uiWebviewOpen,
                    input: .object([
                        "viewID": .string("main"), "windowID": .string(windowID)
                    ]),
                    callerPluginID: webPluginID
                )
                XCTAssertEqual(openedReview["windowID"], .string(windowID))
            }
            XCTAssertEqual(responder.webViewControllers.count, 4)
            let firstReview1 = try XCTUnwrap(responder.webViewControllers["review-1"])
            let review2 = try XCTUnwrap(responder.webViewControllers["review-2"])
            XCTAssertTrue(firstReview1 !== review2)

            // 同 windowID 再次打开：复用同一控制器、更新标题，不重复建窗。
            let reopened = try await responder.handle(
                capability: StandardCapabilityID.uiWebviewOpen,
                input: .object([
                    "viewID": .string("main"), "windowID": .string("review-1"),
                    "title": .string("新标题再打开"), "entry": .string("pages/other.html")
                ]),
                callerPluginID: webPluginID
            )
            XCTAssertEqual(reopened["windowID"], .string("review-1"))
            XCTAssertEqual(responder.webViewControllers.count, 4, "同 windowID 不应新建窗口")
            XCTAssertTrue(responder.webViewControllers["review-1"] === firstReview1)
            XCTAssertEqual(firstReview1.managedWindow.title, "新标题再打开")
        } catch {
            await composition.shutdown()
            try? FileManager.default.removeItem(at: tempRoot)
            throw error
        }
        await composition.shutdown()
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: 用例 8：WebView invoke 结构化错误信封与未知命令

    /// 命令执行器抛 PluginError 时回 `__mactoolBridgeError` 可读信封（不回
    /// 反射串）；未知命令同样回信封而非 nil。
    func testWebViewInvokeEncodesStructuredBridgeError() async throws {
        let webPluginID = try PluginID("com.example.webview-bridge")
        let manifest = try contributionManifest(
            id: webPluginID.rawValue, name: "WebView 桥接",
            commandIDs: ["com.example.webview-bridge.open"]
        )
        let (composition, _, tempRoot) = try makeHeadlessComposition(manifest: manifest)
        do {
            composition.commandExecutor = { _, _, _ in
                throw PluginError.businessFailure("口令库未解锁")
            }
            let responder = composition.uiResponder
            let unknown = await responder.invokeFromWebView(
                host: composition, pluginID: webPluginID,
                commandID: "com.example.webview-bridge.missing", argsJSON: nil
            )
            let unknownText = try XCTUnwrap(unknown)
            XCTAssertTrue(
                unknownText.contains("\"__mactoolBridgeError\""),
                "未知命令应回结构化错误信封：\(unknownText)"
            )
            let failed = await responder.invokeFromWebView(
                host: composition, pluginID: webPluginID,
                commandID: "com.example.webview-bridge.open", argsJSON: nil
            )
            let failedText = try XCTUnwrap(failed)
            XCTAssertTrue(
                failedText.contains("\"__mactoolBridgeError\":\"口令库未解锁\""),
                "业务错误应回可读文案信封：\(failedText)"
            )
            XCTAssertFalse(failedText.contains("PluginError("), "不应回反射错误串：\(failedText)")
        } catch {
            await composition.shutdown()
            try? FileManager.default.removeItem(at: tempRoot)
            throw error
        }
        await composition.shutdown()
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: 用例 9：Presenter 未加载时启用拒绝、加载后启用成功

    /// 新鲜停用记录：load 前 enable 因空条目不可用返回 false 且类别
    /// invalidState；load 后 enable 成功且刷新后条目启用意图为真。
    func testManagementPresenterEnableWorksAfterLoadOnFreshRecord() async throws {
        let targetID = try PluginID("com.example.fresh-enable")
        let presenter = PluginManagementPagePresenter(
            handler: EHManagementFakeHandler(pluginID: targetID)
        )
        let beforeLoad = await presenter.enable(pluginID: targetID)
        XCTAssertFalse(beforeLoad, "未加载条目时启用应被可用性门禁拒绝")
        XCTAssertEqual(presenter.actionErrorCategory, .invalidState)
        await presenter.load()
        XCTAssertEqual(
            presenter.entries.first(where: { $0.pluginID == targetID })?.enabledIntent, false
        )
        let afterLoad = await presenter.enable(pluginID: targetID)
        XCTAssertTrue(afterLoad, "加载后启用应成功")
        XCTAssertEqual(
            presenter.entries.first(where: { $0.pluginID == targetID })?.enabledIntent, true,
            "启用成功并自动刷新后条目应可见且启用意图为真"
        )
    }

    // MARK: 用例 10：NodeRuntimeLocator 内置路径优先

    func testNodeRuntimeLocatorPrefersBundledPathOverEnvironmentAndHomebrew() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-node-locator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        func executableFile(_ name: String) throws -> URL {
            let url = tempRoot.appendingPathComponent(name)
            try Data("fake-node".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: url.path
            )
            return url
        }
        let bundled = try executableFile("node-bundled")
        let fromEnv = try executableFile("node-env")
        let environment = [NodeRuntimeLocator.environmentVariableName: fromEnv.path]

        // 候选顺序：内置 > 环境变量 > Homebrew well-known。
        XCTAssertEqual(
            NodeRuntimeLocator.candidatePaths(bundledPath: bundled.path, environment: environment).first,
            bundled.path
        )
        XCTAssertEqual(
            NodeRuntimeLocator.candidatePaths(bundledPath: nil, environment: environment).first,
            fromEnv.path
        )
        // 定位结果优先内置可执行文件（普通文件且执行位为真）。
        XCTAssertEqual(
            NodeRuntimeLocator.locate(bundledPath: bundled.path, environment: environment)?.path,
            bundled.path
        )
        // 装配缺省捆绑路径口径：Bundle.main 的 Resources/runtime/node。
        XCTAssertEqual(
            ExtensionHostComposition.defaultBundledNodePath(),
            Bundle.main.resourceURL?.appendingPathComponent("runtime/node").path
        )
    }

    // MARK: 热键/视图测试夹具

    private func hotkeyJSON(command: String, shortcut: String) -> JSONValue {
        .object(["command": .string(command), "defaultShortcut": .string(shortcut)])
    }

    /// 构造含指定 commands/hotkeys/views 贡献的最小合法清单（extensionHost 形态）。
    private func contributionManifest(
        id: String, name: String, commandIDs: [String],
        hotkeyJSON: [JSONValue] = [], viewJSON: [JSONValue] = []
    ) throws -> PluginManifest {
        let json: JSONValue = .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(id),
            "name": .string(name),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("extensionHost"),
                "entry": .string("dist/index.mjs"),
                "webviewRoot": .string("dist/web")
            ]),
            "platform": .object([
                "os": .string("macos"), "minimumVersion": .string("14.0")
            ]),
            "activation": .array(commandIDs.prefix(1).map { .string("onCommand:\($0)") }),
            "capabilities": .array([
                .object(["id": .string("ui.webview.open"), "purpose": .string("打开托管窗口")]),
                .object(["id": .string("ui.hud"), "purpose": .string("展示提示")])
            ]),
            "contributions": .object([
                "commands": .array(commandIDs.map { commandJSON($0, $0) }),
                "hotkeys": .array(hotkeyJSON),
                "views": .array(viewJSON)
            ])
        ])
        return try PluginManifest(json: json)
    }

    /// 无头装配（presentsPanels=false：建窗登记但不 orderFront），隔离临时平台目录。
    private func makeHeadlessComposition(
        manifest: PluginManifest
    ) throws -> (composition: ExtensionHostComposition, store: PluginManagementStore, tempRoot: URL) {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-eh-webview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let catalog = try PluginCatalog(manifests: [manifest])
        let store = PluginManagementStore(directory: tempRoot, clock: SystemMonotonicOperationClock())
        let coordinator = OperationCoordinator(clock: SystemMonotonicOperationClock())
        let composition = try ExtensionHostComposition(
            catalog: catalog,
            platformDirectory: tempRoot,
            managementStore: store,
            operations: coordinator,
            sessionID: try SessionID("session-webview-inherit"),
            options: ExtensionHostComposition.Options(presentsPanels: false)
        )
        return (composition, store, tempRoot)
    }

    // MARK: 插件包夹具

    /// 插件入口源码（纯 ESM，经共享 Extension Host 的 api 面调用能力）。
    private func entrySource(version: Int) -> String {
        """
        export default {
          commands: {
            "com.example.echo-host.echo": async (input, ctx, api) => {
              const text = (input && input.text) || "hello-host";
              await api.storage.kv.set("last", text);
              const got = await api.storage.kv.get("last");
              await api.clipboard.write({ text: text });
              return { text: text, stored: got ? got.value : null, version: __VERSION__ };
            },
            "com.example.echo-host.probe-denied": async (input, ctx, api) => {
              try {
                await api.secrets.get("api-key");
                return { denied: false, version: __VERSION__ };
              } catch (err) {
                const kind = (err && err.data && err.data.kind) || "unknown";
                return { denied: true, kind: kind, version: __VERSION__ };
              }
            },
            "com.example.echo-host.version": async () => ({ version: __VERSION__ })
          }
        };
        """.replacingOccurrences(of: "__VERSION__", with: "\(version)")
    }

    private func commandJSON(_ id: String, _ title: String) -> JSONValue {
        .object([
            "id": .string(id), "title": .string(title),
            "inputSchema": .object(["type": .string("object")]),
            "outputSchema": .object(["type": .string("object")]),
            "effect": .string("localMutation")
        ])
    }

    private func manifestJSON() -> JSONValue {
        .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(pluginID.rawValue),
            "name": .string("Echo Host"),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("extensionHost"),
                "entry": .string("dist/index.mjs"),
                "webviewRoot": .string("dist/web")
            ]),
            "platform": .object([
                "os": .string("macos"), "minimumVersion": .string("14.0")
            ]),
            "activation": .array([.string("onCommand:com.example.echo-host.echo")]),
            "capabilities": .array([
                .object(["id": .string("storage.kv.get"), "purpose": .string("读取 KV")]),
                .object(["id": .string("storage.kv.set"), "purpose": .string("写入 KV")]),
                .object(["id": .string("clipboard.write"), "purpose": .string("写入剪贴板")])
            ]),
            "contributions": .object([
                "commands": .array([
                    commandJSON("com.example.echo-host.echo", "回显"),
                    commandJSON("com.example.echo-host.probe-denied", "探测未声明能力"),
                    commandJSON("com.example.echo-host.version", "版本")
                ]),
                "mcpTools": .array([.object([
                    "name": .string("echo_host_echo"),
                    "description": .string("回显文本并落 KV 与剪贴板"),
                    "command": .string("com.example.echo-host.echo"),
                    "inputSchema": .object([
                        "type": .string("object"),
                        "required": .array([.string("text")]),
                        "properties": .object([
                            "text": .object(["type": .string("string")])
                        ])
                    ])
                ])])
            ])
        ])
    }

    /// 写出完整插件包（manifest + integrity + dist/index.mjs + dist/web/index.html）。
    private func writePackage(at directory: URL, entryVersion: Int) throws {
        let entryURL = directory.appendingPathComponent("dist/index.mjs")
        let webURL = directory.appendingPathComponent("dist/web/index.html")
        let manifestURL = directory.appendingPathComponent("manifest.json")
        try FileManager.default.createDirectory(at: entryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: webURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(entrySource(version: entryVersion).utf8).write(to: entryURL)
        try Data("<html><body>echo-host</body></html>".utf8).write(to: webURL)
        let manifest = try PluginManifest(json: manifestJSON())
        let manifestBytes = Data(StrictJSON.encode(manifest.jsonRepresentation))
        try manifestBytes.write(to: manifestURL)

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
            "pluginID": .string(pluginID.rawValue),
            "packageVersion": .string("1.0.0"),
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
