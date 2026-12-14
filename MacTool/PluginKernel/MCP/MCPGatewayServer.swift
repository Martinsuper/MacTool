//
// MCPGatewayServer.swift
// MacTool 插件平台 · PluginKernel 模块 · MCP
//
// 统一 MCP 网关服务端（docs/unified-ts-plugin-platform-design.md 第 6 节）：
// - 监听本地 Unix Domain Socket（默认 <dataDir>/mcp.sock，0600 权限，
//   启动前清理遗留 socket 文件——仅拒绝目录路径，普通文件/旧 socket
//   一律先 unlink 再 bind）；
// - 传输为 Darwin POSIX socket + GCD DispatchSource 事件驱动（无
//   AppKit/SwiftUI），逐行处理 MCP 2024-11-05 JSON-RPC 2.0：
//   initialize/ping/tools/list/tools/call，通知（无 id）不回复；
// - tools/call 先校验目标工具 inputSchema（不符合以 -32602 拒绝、
//   不路由执行），通过后路由至注入的异步命令执行闭包，结果封装为
//   { content: [{ type: "text", text }], isError }；执行抛错映射为
//   isError 文本结果（不冒泡为协议错误）；
// - 单连接内顺序处理（与插件侧 stdio MCP 同语义），慢执行不阻塞
//   其他连接（每连接独立串行队列）。
//

import Darwin
import Foundation
import PluginSDK

/// 网关命令执行闭包：(插件, 命令, 参数) -> 结果 JSON。
public typealias MCPGatewayCommandExecutor =
    @Sendable (PluginID, CommandID, JSONValue) async throws -> JSONValue

/// 网关服务端错误：类别稳定，载荷仅无路径的类别信息。
public enum MCPGatewayServerError: Error, Sendable, Equatable, CustomStringConvertible {
    /// 已在运行，重复启动拒绝。
    case alreadyRunning
    /// socket 路径超过 sun_path 上限。
    case socketPathTooLong
    /// socket 路径被目录占用，拒绝清理。
    case socketPathOccupied
    /// 创建 socket 失败（载荷为 errno）。
    case socketFailed(errno: Int32)
    /// bind 失败（载荷为 errno）。
    case bindFailed(errno: Int32)
    /// listen 失败（载荷为 errno）。
    case listenFailed(errno: Int32)

    public var description: String {
        switch self {
        case .alreadyRunning:
            return "MCP 网关已在运行"
        case .socketPathTooLong:
            return "MCP 网关 socket 路径过长"
        case .socketPathOccupied:
            return "MCP 网关 socket 路径被目录占用"
        case .socketFailed(let errno):
            return "MCP 网关 socket 创建失败（errno \(errno)）"
        case .bindFailed(let errno):
            return "MCP 网关 socket bind 失败（errno \(errno)）"
        case .listenFailed(let errno):
            return "MCP 网关 socket listen 失败（errno \(errno)）"
        }
    }
}

/// 统一 MCP 网关服务端：Unix Socket 逐行 JSON-RPC。
public final class MCPGatewayServer: @unchecked Sendable {
    /// 默认 MCP 协议版本（客户端未请求时的回退值）。
    public static let defaultProtocolVersion = "2024-11-05"
    /// 单行上限（字节）；超限行整行丢弃直至下个换行。
    public static let maxLineBytes = 4 * 1024 * 1024

    /// 监听 socket 路径。
    public let socketPath: String
    /// 工具注册表（tools/list 与 tools/call 路由来源）。
    public let registry: MCPGatewayRegistry
    /// serverInfo.name。
    public let serverName: String
    /// serverInfo.version。
    public let serverVersion: String

    private let executor: MCPGatewayCommandExecutor
    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "com.mactool.mcp-gateway.accept")
    private var listenFD: Int32 = -1
    private var listenSource: DispatchSourceRead?
    private var connections: [Int32: ClientConnection] = [:]
    private var runningFlag = false

    /// 单连接状态：缓冲与丢弃标记仅在该连接串行队列上访问。
    private final class ClientConnection: @unchecked Sendable {
        let fd: Int32
        let queue: DispatchQueue
        var source: DispatchSourceRead?
        var buffer: [UInt8] = []
        var discarding = false

        init(fd: Int32, queue: DispatchQueue) {
            self.fd = fd
            self.queue = queue
        }
    }

    /// 回应暂存盒：从 GCD 事件处理向异步分发桥接收值（信号量同步）。
    private final class ResponseBox: @unchecked Sendable {
        var data: Data?
    }

    /// 以 socket 路径构造。
    public init(
        socketPath: String,
        registry: MCPGatewayRegistry,
        serverName: String = "MacTool",
        serverVersion: String = "1.0.0",
        executor: @escaping MCPGatewayCommandExecutor
    ) {
        self.socketPath = socketPath
        self.registry = registry
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.executor = executor
    }

    /// 以数据目录构造（socket 位于 <dataDir>/mcp.sock）。
    public convenience init(
        dataDirectory: URL,
        registry: MCPGatewayRegistry,
        serverName: String = "MacTool",
        serverVersion: String = "1.0.0",
        executor: @escaping MCPGatewayCommandExecutor
    ) {
        self.init(
            socketPath: Self.socketPath(dataDirectory: dataDirectory),
            registry: registry,
            serverName: serverName,
            serverVersion: serverVersion,
            executor: executor
        )
    }

    /// 数据目录下的默认网关 socket 路径。
    public static func socketPath(dataDirectory: URL) -> String {
        dataDirectory.appendingPathComponent("mcp.sock").path
    }

    deinit {
        stop()
    }

    /// 是否正在监听。
    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return runningFlag
    }

    // MARK: 生命周期

    /// 启动监听：清理遗留 socket 文件 → bind → chmod 0600 → listen →
    /// 装配接受源。任一步失败均结构化抛错且不留下半成品监听。
    public func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !runningFlag else {
            throw MCPGatewayServerError.alreadyRunning
        }
        try Self.ensureParentDirectory(of: socketPath)
        try Self.cleanStaleSocket(at: socketPath)

        var address = try Self.unixAddress(path: socketPath)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MCPGatewayServerError.socketFailed(errno: Darwin.errno)
        }
        Self.makeNonBlocking(fd)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                Darwin.bind(fd, rebound, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let errorNumber = Darwin.errno
            Darwin.close(fd)
            throw MCPGatewayServerError.bindFailed(errno: errorNumber)
        }
        if Darwin.chmod(socketPath, 0o600) != 0 {
            let errorNumber = Darwin.errno
            Darwin.close(fd)
            Darwin.unlink(socketPath)
            throw MCPGatewayServerError.bindFailed(errno: errorNumber)
        }
        guard Darwin.listen(fd, 32) == 0 else {
            let errorNumber = Darwin.errno
            Darwin.close(fd)
            Darwin.unlink(socketPath)
            throw MCPGatewayServerError.listenFailed(errno: errorNumber)
        }
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPending()
        }
        listenSource = source
        runningFlag = true
        source.resume()
    }

    /// 停止监听（幂等）：取消接受源与全部连接源并删除 socket 文件。
    public func stop() {
        lock.lock()
        guard runningFlag else {
            lock.unlock()
            return
        }
        runningFlag = false
        let source = listenSource
        let fd = listenFD
        let active = Array(connections.values)
        listenSource = nil
        listenFD = -1
        connections = [:]
        lock.unlock()

        source?.cancel()
        if fd >= 0 {
            Darwin.close(fd)
        }
        for connection in active {
            connection.source?.cancel()
        }
        _ = Darwin.unlink(socketPath)
    }

    // MARK: 连接处理（GCD 事件队列）

    private func acceptPending() {
        lock.lock()
        let listener = listenFD
        lock.unlock()
        guard listener >= 0 else { return }
        while true {
            var clientAddress = sockaddr_un()
            var length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddress) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                    Darwin.accept(listener, rebound, &length)
                }
            }
            guard clientFD >= 0 else {
                // 非阻塞监听：EAGAIN 表示当前无新连接，其余错误本轮放弃。
                return
            }
            Self.makeNonBlocking(clientFD)
            let connection = ClientConnection(
                fd: clientFD,
                queue: DispatchQueue(label: "com.mactool.mcp-gateway.client")
            )
            lock.lock()
            connections[clientFD] = connection
            lock.unlock()
            let source = DispatchSource.makeReadSource(
                fileDescriptor: clientFD, queue: connection.queue
            )
            connection.source = source
            source.setEventHandler { [weak self] in
                self?.readAvailable(connection)
            }
            source.setCancelHandler {
                Darwin.close(clientFD)
            }
            source.resume()
        }
    }

    /// 读取该连接全部可读字节入缓冲，再逐行顺序处理并回写响应行。
    /// 注意 EOF（对端半关闭）可能与最后一批数据在同一轮读中到达：
    /// 必须先处理完已缓冲行（并冲刷无换行残余行）再关闭连接，否则
    /// 快速发送后半关闭的客户端请求会被整批丢弃。
    private func readAvailable(_ connection: ClientConnection) {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var sawEndOfFile = false
        var sawReadError = false
        while true {
            let count = chunk.withUnsafeMutableBufferPointer { buffer in
                Darwin.read(connection.fd, buffer.baseAddress, buffer.count)
            }
            if count > 0 {
                connection.buffer.append(contentsOf: chunk[..<count])
                continue
            }
            if count == 0 {
                sawEndOfFile = true
                break
            }
            let errorNumber = Darwin.errno
            if errorNumber == EAGAIN || errorNumber == EWOULDBLOCK {
                break
            }
            sawReadError = true
            break
        }
        if sawEndOfFile, !connection.buffer.isEmpty, !connection.discarding {
            connection.buffer.append(10)
        }
        processLines(connection)
        if sawEndOfFile || sawReadError {
            closeConnection(connection)
        }
    }

    private func processLines(_ connection: ClientConnection) {
        while let newlineIndex = connection.buffer.firstIndex(of: 10) {
            var line = connection.buffer[..<newlineIndex]
            connection.buffer.removeFirst(newlineIndex + 1)
            if line.last == 13 {
                line = line.dropLast()
            }
            if connection.discarding {
                connection.discarding = false
                continue
            }
            guard line.count <= Self.maxLineBytes,
                let response = processLineBlocking([UInt8](line))
            else {
                continue
            }
            guard Self.writeAll(connection.fd, response) else {
                closeConnection(connection)
                return
            }
        }
        if connection.buffer.count > Self.maxLineBytes {
            connection.buffer.removeAll(keepingCapacity: true)
            connection.discarding = true
        }
    }

    /// 在连接串行队列上同步等待一次异步分发（保持连接内顺序）。
    private func processLineBlocking(_ line: [UInt8]) -> Data? {
        let box = ResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task { [weak self] in
            box.data = await self?.handleLine(line)
            semaphore.signal()
        }
        semaphore.wait()
        return box.data
    }

    private func closeConnection(_ connection: ClientConnection) {
        lock.lock()
        connections[connection.fd] = nil
        lock.unlock()
        connection.source?.cancel()
    }

    /// 全量写出（非阻塞 socket 在 EAGAIN 时短暂重试）；失败返回 false。
    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        var offset = data.startIndex
        var attempts = 0
        while offset < data.endIndex {
            let written = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                return Darwin.write(fd, base.advanced(by: offset), data.endIndex - offset)
            }
            if written > 0 {
                offset += written
                attempts = 0
                continue
            }
            if written < 0, Darwin.errno == EINTR {
                continue
            }
            if written < 0, Darwin.errno == EAGAIN || Darwin.errno == EWOULDBLOCK {
                attempts += 1
                guard attempts <= 1_000 else { return false }
                Darwin.usleep(1_000)
                continue
            }
            return false
        }
        return true
    }

    // MARK: 纯分发（可独立测试）

    /// 处理一行请求字节：解析 → 分发 → 编码为响应行（通知返回 nil）。
    public func handleLine(_ line: [UInt8]) async -> Data? {
        var trimmed = line[...]
        while let first = trimmed.first, first == 32 || first == 9 || first == 13 {
            trimmed = trimmed.dropFirst()
        }
        while let last = trimmed.last, last == 32 || last == 9 || last == 13 {
            trimmed = trimmed.dropLast()
        }
        guard !trimmed.isEmpty else { return nil }
        let bounds = JSONDecodeBounds(maxBytes: Self.maxLineBytes)
        guard let message = try? StrictJSON.parse([UInt8](trimmed), bounds: bounds) else {
            let error = Self.envelope(
                id: .null,
                errorCode: -32700,
                message: "Parse error"
            )
            return Data((StrictJSON.encodeString(error) + "\n").utf8)
        }
        guard let response = await handle(message) else { return nil }
        return Data((StrictJSON.encodeString(response) + "\n").utf8)
    }

    /// 处理一条 JSON-RPC 消息；通知（无 id）返回 nil。
    public func handle(_ message: JSONValue) async -> JSONValue? {
        guard case .object(let object) = message else {
            return Self.envelope(id: .null, errorCode: -32600, message: "Invalid Request")
        }
        guard let id = object["id"] else {
            return nil
        }
        let method = Self.stringField(object["method"]) ?? ""
        switch method {
        case "initialize":
            let requested = Self.stringField(object["params"]?["protocolVersion"])
            return Self.envelope(id: id, result: .object([
                "protocolVersion": .string(requested ?? Self.defaultProtocolVersion),
                "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object([
                    "name": .string(serverName),
                    "version": .string(serverVersion)
                ])
            ]))
        case "ping":
            return Self.envelope(id: id, result: .object([:]))
        case "tools/list":
            let entries = registry.listTools().map { entry in
                JSONValue.object([
                    "name": .string(entry.name),
                    "description": .string(entry.description),
                    "inputSchema": entry.inputSchema.jsonRepresentation
                ])
            }
            return Self.envelope(id: id, result: .object(["tools": .array(entries)]))
        case "tools/call":
            return await handleToolCall(id: id, params: object["params"])
        default:
            return Self.envelope(
                id: id, errorCode: -32601, message: "未找到方法：\(method)"
            )
        }
    }

    private func handleToolCall(id: JSONValue, params: JSONValue?) async -> JSONValue {
        guard let name = Self.stringField(params?["name"]), !name.isEmpty else {
            return Self.envelope(id: id, errorCode: -32602, message: "tools/call 缺少工具名 name")
        }
        guard let entry = registry.entry(forTool: name) else {
            return Self.envelope(id: id, errorCode: -32602, message: "工具不存在：\(name)")
        }
        let arguments = params?["arguments"] ?? .object([:])
        do {
            try registry.validateInput(arguments, against: entry)
        } catch {
            return Self.envelope(id: id, errorCode: -32602, message: "\(error)")
        }
        do {
            let output = try await executor(entry.pluginID, entry.commandID, arguments)
            let text: String
            if case .string(let string) = output {
                text = string
            } else {
                text = StrictJSON.encodeString(output)
            }
            return Self.envelope(id: id, result: .object([
                "content": .array([.object([
                    "type": .string("text"),
                    "text": .string(text)
                ])]),
                "isError": .bool(false)
            ]))
        } catch {
            let text = (error as? LocalizedError)?.errorDescription
                ?? String(describing: error)
            return Self.envelope(id: id, result: .object([
                "content": .array([.object([
                    "type": .string("text"),
                    "text": .string(text)
                ])]),
                "isError": .bool(true)
            ]))
        }
    }

    private static func envelope(id: JSONValue, result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    private static func envelope(
        id: JSONValue, errorCode: Int64, message: String
    ) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .number(.int(errorCode)),
                "message": .string(message)
            ])
        ])
    }

    private static func stringField(_ value: JSONValue?) -> String? {
        if case .string(let string)? = value {
            return string
        }
        return nil
    }

    // MARK: 路径与 socket 辅助

    private static func ensureParentDirectory(of socketPath: String) throws {
        let parent = (socketPath as NSString).deletingLastPathComponent
        guard !parent.isEmpty else { return }
        try FileManager.default.createDirectory(
            atPath: parent, withIntermediateDirectories: true
        )
    }

    /// 清理遗留 socket 文件：目录占用显式拒绝，其余既存文件先 unlink。
    private static func cleanStaleSocket(at socketPath: String) throws {
        var info = stat()
        guard Darwin.lstat(socketPath, &info) == 0 else { return }
        if (info.st_mode & S_IFMT) == S_IFDIR {
            throw MCPGatewayServerError.socketPathOccupied
        }
        _ = Darwin.unlink(socketPath)
    }

    private static func unixAddress(path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < pathCapacity else {
            throw MCPGatewayServerError.socketPathTooLong
        }
        withUnsafeMutableBytes(of: &address) { raw in
            let pathOffset = raw.count - pathCapacity
            for (index, byte) in bytes.enumerated() {
                raw[pathOffset + index] = byte
            }
            raw[pathOffset + bytes.count] = 0
        }
        return address
    }

    private static func makeNonBlocking(_ fd: Int32) {
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let descriptorFlags = Darwin.fcntl(fd, F_GETFD, 0)
        if descriptorFlags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFD, descriptorFlags | FD_CLOEXEC)
        }
    }
}
