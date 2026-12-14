//
// MCPGatewayTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// 统一 MCP 网关单测（W1 Track F，docs/unified-ts-plugin-platform-design.md 第 6 节）：
// - MCPGatewayRegistry：多插件工具汇总（仅启用插件）、工具名冲突先到
//   保留且完整记录诊断、resolveTool 三元组、inputSchema 校验；
// - MCPGatewayServer：纯分发 initialize/ping/tools/list/tools/call
//   （含通知无回复、未知工具/模式与参数校验错误码、执行抛错映射
//   isError），及真实 Unix Socket 往返（0600 权限、遗留文件清理）。
//

import Darwin
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身与辅助

/// 执行记录盒：跨异步闭包安全累积 (pluginID|commandID)。
private final class MCPCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func append(_ entry: String) {
        lock.lock()
        recorded.append(entry)
        lock.unlock()
    }

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private struct MCPTestEchoError: Error, LocalizedError {
    var errorDescription: String? { "echo 执行失败（测试）" }
}

/// 极简 Unix Socket 行客户端：发送一行 JSON、读取一行响应（5 秒超时）。
private final class UnixSocketLineClient: @unchecked Sendable {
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

final class MCPGatewayTests: XCTestCase {
    // MARK: 清单工厂

    private func textObjectSchema() -> JSONValue {
        .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("text")]),
            "properties": .object([
                "text": .object([
                    "type": .string("string"),
                    "maxLength": .number(.int(100000))
                ])
            ])
        ])
    }

    /// 构造含指定 MCP 工具的 inProcess 清单（工具名, 命令后缀, 说明）。
    private func makeManifest(
        pluginID: String,
        tools: [(name: String, suffix: String, description: String)]
    ) throws -> PluginManifest {
        let schema = textObjectSchema()
        let commands: [JSONValue] = tools.map { tool in
            .object([
                "id": .string("\(pluginID).\(tool.suffix)"),
                "title": .string(tool.description),
                "inputSchema": schema,
                "outputSchema": schema
            ])
        }
        let mcpTools: [JSONValue] = tools.map { tool in
            .object([
                "name": .string(tool.name),
                "description": .string(tool.description),
                "command": .string("\(pluginID).\(tool.suffix)"),
                "inputSchema": schema
            ])
        }
        return try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(pluginID),
            "name": .string(pluginID),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("inProcess"),
                "module": .string("TestModule"),
                "entrySymbol": .string("mactool_test_entry")
            ]),
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array([.string("onStartup")]),
            "contributions": .object([
                "commands": .array(commands),
                "mcpTools": .array(mcpTools)
            ])
        ]), path: .root)
    }

    /// alpha/beta 两插件（含同名 shared_tool）+ gamma 插件的目录与注册表。
    private func makeRegistry(
        enabledIDs: Set<String>
    ) throws -> (catalog: PluginCatalog, registry: MCPGatewayRegistry) {
        let catalog = PluginCatalog()
        try catalog.register(makeManifest(pluginID: "com.example.alpha", tools: [
            (name: "alpha_echo", suffix: "echo", description: "Alpha 回显"),
            (name: "shared_tool", suffix: "shared", description: "Alpha 共享工具")
        ]))
        try catalog.register(makeManifest(pluginID: "com.example.beta", tools: [
            (name: "beta_echo", suffix: "echo", description: "Beta 回显"),
            (name: "shared_tool", suffix: "shared", description: "Beta 共享工具")
        ]))
        try catalog.register(makeManifest(pluginID: "com.example.gamma", tools: [
            (name: "gamma_echo", suffix: "echo", description: "Gamma 回显")
        ]))
        let registry = MCPGatewayRegistry(catalog: catalog) { enabledIDs.contains($0.rawValue) }
        return (catalog: catalog, registry: registry)
    }

    private func makeEchoExecutor(
        recorder: MCPCallRecorder
    ) -> MCPGatewayCommandExecutor {
        { pluginID, commandID, input in
            recorder.append("\(pluginID.rawValue)|\(commandID.rawValue)")
            guard case .object(let object) = input,
                case .string(let text)? = object["text"] else {
                throw MCPTestEchoError()
            }
            if text == "boom" {
                throw MCPTestEchoError()
            }
            return .string(text)
        }
    }

    /// 分发并要求有响应（XCTUnwrap 的 autoclosure 不支持 await，故拆两步）。
    private func handleOrFail(
        _ server: MCPGatewayServer, _ message: JSONValue,
        file: StaticString = #filePath, line: UInt = #line
    ) async -> JSONValue {
        guard let response = await server.handle(message) else {
            XCTFail("期望非通知响应，实际无回复", file: file, line: line)
            return .null
        }
        return response
    }

    private func makeServer(
        registry: MCPGatewayRegistry, recorder: MCPCallRecorder
    ) -> MCPGatewayServer {
        MCPGatewayServer(
            socketPath: "/tmp/mactool-gateway-tests-unused/mcp.sock",
            registry: registry,
            executor: makeEchoExecutor(recorder: recorder)
        )
    }

    // MARK: 注册表

    func testListToolsAggregatesEnabledPluginsOnly() throws {
        let (_, registry) = try makeRegistry(enabledIDs: ["com.example.alpha", "com.example.beta"])

        let tools = registry.listTools()

        // 目录按 PluginID 排序、插件内保持声明顺序；gamma 未启用不出现；
        // 跨插件同名 shared_tool 仅保留先到的 alpha 一条。
        XCTAssertEqual(tools.map(\.name), ["alpha_echo", "shared_tool", "beta_echo"])
        XCTAssertEqual(tools.map(\.pluginID.rawValue), [
            "com.example.alpha", "com.example.alpha", "com.example.beta"
        ])
        XCTAssertEqual(tools.first?.description, "Alpha 回显")
    }

    func testToolNameConflictFirstWinsAndIsRecorded() throws {
        let (_, registry) = try makeRegistry(enabledIDs: ["com.example.alpha", "com.example.beta"])

        XCTAssertEqual(registry.conflicts.count, 1)
        let conflict = try XCTUnwrap(registry.conflicts.first)
        XCTAssertEqual(conflict.toolName, "shared_tool")
        XCTAssertEqual(conflict.keptPluginID.rawValue, "com.example.alpha")
        XCTAssertEqual(conflict.keptCommandID.rawValue, "com.example.alpha.shared")
        XCTAssertEqual(conflict.conflictingPluginID.rawValue, "com.example.beta")
        XCTAssertEqual(conflict.conflictingCommandID.rawValue, "com.example.beta.shared")
        // resolve 同样指向先到条目，绝不静默覆盖到后到插件。
        XCTAssertEqual(registry.resolveTool(name: "shared_tool")?.pluginID.rawValue, "com.example.alpha")
    }

    func testDisabledPluginProducesNoConflict() throws {
        let (_, registry) = try makeRegistry(enabledIDs: ["com.example.beta"])

        XCTAssertEqual(registry.listTools().map(\.name), ["beta_echo", "shared_tool"])
        XCTAssertTrue(registry.conflicts.isEmpty)
        XCTAssertEqual(registry.resolveTool(name: "shared_tool")?.pluginID.rawValue, "com.example.beta")
    }

    func testResolveToolReturnsPluginCommandAndSchema() throws {
        let (_, registry) = try makeRegistry(enabledIDs: ["com.example.alpha"])

        let resolved = try XCTUnwrap(registry.resolveTool(name: "alpha_echo"))
        XCTAssertEqual(resolved.pluginID.rawValue, "com.example.alpha")
        XCTAssertEqual(resolved.commandID.rawValue, "com.example.alpha.echo")
        XCTAssertEqual(resolved.inputSchema.jsonRepresentation, textObjectSchema())
        XCTAssertNil(registry.resolveTool(name: "no_such_tool"))
        XCTAssertNil(registry.resolveTool(name: "beta_echo"), "未启用插件工具不可解析")
    }

    func testValidateInputAgainstInputSchema() throws {
        let (_, registry) = try makeRegistry(enabledIDs: ["com.example.alpha"])

        XCTAssertNoThrow(try registry.validateInput(.object(["text": .string("hi")]), forTool: "alpha_echo"))

        // 缺少必填 text。
        XCTAssertThrowsError(try registry.validateInput(.object([:]), forTool: "alpha_echo")) { error in
            guard let gatewayError = error as? MCPGatewayError,
                case .inputValidationFailed(let toolName, _) = gatewayError else {
                return XCTFail("应为 inputValidationFailed，实际：\(error)")
            }
            XCTAssertEqual(toolName, "alpha_echo")
        }
        // text 类型错误。
        XCTAssertThrowsError(
            try registry.validateInput(.object(["text": .number(.int(3))]), forTool: "alpha_echo")
        ) { error in
            XCTAssertTrue(
                (error as? MCPGatewayError) != nil
                    && "\(error)".contains("alpha_echo"),
                "类型错误应报告工具名：\(error)"
            )
        }
        // 额外属性（additionalProperties: false）。
        XCTAssertThrowsError(
            try registry.validateInput(
                .object(["text": .string("hi"), "extra": .bool(true)]), forTool: "alpha_echo"
            )
        )
        // 工具不存在。
        XCTAssertThrowsError(try registry.validateInput(.object([:]), forTool: "no_such_tool")) { error in
            XCTAssertEqual(error as? MCPGatewayError, .toolNotFound("no_such_tool"))
        }
    }

    // MARK: 纯分发

    func testDispatcherInitializePingToolsListAndCall() async throws {
        let (_, registry) = try makeRegistry(enabledIDs: ["com.example.alpha", "com.example.beta"])
        let recorder = MCPCallRecorder()
        let server = makeServer(registry: registry, recorder: recorder)

        let initialize = await handleOrFail(server, .object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(1)),
            "method": .string("initialize"),
            "params": .object(["protocolVersion": .string("2024-11-05")])
        ]))
        let initializeResult = try XCTUnwrap(initialize["result"])
        XCTAssertEqual(initializeResult["protocolVersion"], .string("2024-11-05"))
        XCTAssertEqual(initializeResult["serverInfo"]?["name"], .string("MacTool"))

        let ping = await handleOrFail(server, .object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(2)),
            "method": .string("ping")
        ]))
        XCTAssertEqual(ping["result"], .object([:]))

        let list = await handleOrFail(server, .object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(3)),
            "method": .string("tools/list")
        ]))
        let listedTools = try XCTUnwrap(list["result"]?["tools"])
        guard case .array(let entries) = listedTools else {
            return XCTFail("tools/list 应返回数组：\(list)")
        }
        XCTAssertEqual(entries.compactMap { $0["name"] }, [
            .string("alpha_echo"), .string("shared_tool"), .string("beta_echo")
        ])

        let call = await handleOrFail(server, .object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(4)),
            "method": .string("tools/call"),
            "params": .object([
                "name": .string("alpha_echo"),
                "arguments": .object(["text": .string("hello gateway")])
            ])
        ]))
        let callResult = try XCTUnwrap(call["result"])
        XCTAssertEqual(callResult["isError"], .bool(false))
        XCTAssertEqual(callResult["content"]?[0]?["type"], .string("text"))
        XCTAssertEqual(callResult["content"]?[0]?["text"], .string("hello gateway"))
        XCTAssertEqual(recorder.calls, ["com.example.alpha|com.example.alpha.echo"])
    }

    func testDispatcherErrorsAndNotifications() async throws {
        let (_, registry) = try makeRegistry(enabledIDs: ["com.example.alpha"])
        let recorder = MCPCallRecorder()
        let server = makeServer(registry: registry, recorder: recorder)

        // 通知（无 id）不回包。
        let notification = await server.handle(.object([
            "jsonrpc": .string("2.0"),
            "method": .string("notifications/initialized")
        ]))
        XCTAssertNil(notification)

        // 未知方法 → -32601。
        let unknownMethod = await handleOrFail(server, .object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(10)),
            "method": .string("resources/list")
        ]))
        XCTAssertEqual(unknownMethod["error"]?["code"], .number(.int(-32601)))

        // 未知工具 → -32602，且不路由执行。
        let unknownTool = await handleOrFail(server, .object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(11)),
            "method": .string("tools/call"),
            "params": .object([
                "name": .string("no_such_tool"),
                "arguments": .object(["text": .string("x")])
            ])
        ]))
        XCTAssertEqual(unknownTool["error"]?["code"], .number(.int(-32602)))
        XCTAssertTrue(recorder.calls.isEmpty)

        // 参数不符合 inputSchema → -32602，且不路由执行。
        let invalidArguments = await handleOrFail(server, .object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(12)),
            "method": .string("tools/call"),
            "params": .object([
                "name": .string("alpha_echo"),
                "arguments": .object([:])
            ])
        ]))
        XCTAssertEqual(invalidArguments["error"]?["code"], .number(.int(-32602)))
        XCTAssertTrue(recorder.calls.isEmpty, "校验失败绝不路由执行")

        // 执行抛错 → isError 文本结果（不冒泡为协议错误）。
        let boom = await handleOrFail(server, .object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(13)),
            "method": .string("tools/call"),
            "params": .object([
                "name": .string("alpha_echo"),
                "arguments": .object(["text": .string("boom")])
            ])
        ]))
        XCTAssertEqual(boom["result"]?["isError"], .bool(true))
        XCTAssertEqual(
            boom["result"]?["content"]?[0]?["text"],
            .string("echo 执行失败（测试）")
        )
        XCTAssertEqual(recorder.calls, ["com.example.alpha|com.example.alpha.echo"])
    }

    // MARK: 真实 Unix Socket

    func testServerUnixSocketRoundTripPermissionsAndStaleCleanup() throws {
        let (_, registry) = try makeRegistry(enabledIDs: ["com.example.alpha", "com.example.beta"])
        let recorder = MCPCallRecorder()
        // sun_path 上限 104 字节：使用短临时路径（/tmp 下）。
        let directoryPath = "/tmp/mactool-gw-\(UUID().uuidString.prefix(8))"
        let socketPath = "\(directoryPath)/mcp.sock"
        let directoryURL = URL(fileURLWithPath: directoryPath)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        // 预置遗留普通文件模拟崩溃残留：启动应安全清理后成功 bind。
        try Data("stale".utf8).write(to: URL(fileURLWithPath: socketPath))

        let server = MCPGatewayServer(
            socketPath: socketPath,
            registry: registry,
            executor: makeEchoExecutor(recorder: recorder)
        )
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: directoryURL)
        }
        try server.start()
        XCTAssertTrue(server.isRunning)
        XCTAssertThrowsError(try server.start(), "重复启动应拒绝") { error in
            XCTAssertEqual(error as? MCPGatewayServerError, .alreadyRunning)
        }

        let permissions = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: socketPath)[.posixPermissions] as? Int
        )
        XCTAssertEqual(permissions & 0o777, 0o600, "socket 文件权限须为 0600")

        let client = try UnixSocketLineClient(socketPath: socketPath)
        defer { client.close() }

        try client.send(.object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(1)),
            "method": .string("initialize"),
            "params": .object(["protocolVersion": .string("2024-11-05")])
        ]))
        XCTAssertEqual(try client.receive()["result"]?["protocolVersion"], .string("2024-11-05"))

        // 通知不回包：下一条响应应为紧接着的 tools/list（id 2）。
        try client.send(.object([
            "jsonrpc": .string("2.0"),
            "method": .string("notifications/initialized")
        ]))
        try client.send(.object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(2)),
            "method": .string("tools/list")
        ]))
        let listResponse = try client.receive()
        XCTAssertEqual(listResponse["id"], .number(.int(2)))
        guard case .array(let entries)? = listResponse["result"]?["tools"] else {
            return XCTFail("tools/list 应回数组：\(listResponse)")
        }
        XCTAssertEqual(entries.compactMap { $0["name"] }, [
            .string("alpha_echo"), .string("shared_tool"), .string("beta_echo")
        ])

        try client.send(.object([
            "jsonrpc": .string("2.0"),
            "id": .number(.int(3)),
            "method": .string("tools/call"),
            "params": .object([
                "name": .string("alpha_echo"),
                "arguments": .object(["text": .string("socket hello")])
            ])
        ]))
        let callResponse = try client.receive()
        XCTAssertEqual(callResponse["id"], .number(.int(3)))
        XCTAssertEqual(callResponse["result"]?["isError"], .bool(false))
        XCTAssertEqual(callResponse["result"]?["content"]?[0]?["text"], .string("socket hello"))
        XCTAssertEqual(recorder.calls, ["com.example.alpha|com.example.alpha.echo"])

        client.close()
        server.stop()
        XCTAssertFalse(server.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath), "停止应删除 socket 文件")
    }
}
