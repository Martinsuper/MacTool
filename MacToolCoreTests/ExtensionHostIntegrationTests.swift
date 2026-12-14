//
// ExtensionHostIntegrationTests.swift
// MacToolCoreTests（宿主集成测试面）
//
// W2 T2.1 端到端实测：隔离临时 platformDirectory + 真实 Node 与
// Runtime/ExtensionHost/dist/host.mjs + 内存剪贴板替身，覆盖
// extensionHost 插件安装→bootstrap→激活→命令执行→能力路由（KV/剪贴板）、
// 未声明能力严格拒绝、真实 MCP 网关 Unix Socket 调用、开发热重载与优雅停机。
//

import Darwin
import ExtensionTransport
import Foundation
@testable import MacTool
import PlatformServices
import PluginKernel
import PluginSDK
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
