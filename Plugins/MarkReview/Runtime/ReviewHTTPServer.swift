import Foundation
import Network
import PluginSDK

/// 解析完成的 HTTP 请求（累积器产出，process 消费）。
private struct ReviewHTTPRequest {
    var method: String
    var path: String
    var body: Data
    var headers: [String: String]
}

/// 本地 HTTP 桥（与旧版 bridge.rs 的 start_http_server 对等）：
/// 仅绑定 127.0.0.1 随机端口，端口与 PID 写 ~/.mark-review/server.json。
/// 路由只有 GET /api/health 与 POST /api/review，错误文案与旧版逐字一致。
final class ReviewHTTPServer: @unchecked Sendable {
    /// 单连接请求累积器（在 listener 队列上串行使用）。
    private final class RequestAccumulator: @unchecked Sendable {
        /// 头上限（字节）：超出视为超限请求。
        static let maxHeaderBytes = 64 * 1024
        /// 体上限（字节）：与 MCP wireBounds 的 64MiB 对齐。
        static let maxContentLength = 64 * 1024 * 1024

        var data = Data()
        var headerParsed = false
        var method = ""
        var path = ""
        var contentLength = 0
        var headerBytes = 0
        var headers: [String: String] = [:]
        var badContentLength = false
        var idleWork: DispatchWorkItem?

        /// 头部完整且正文齐备时返回请求；请求行不可解析或 Content-Length 非法
        /// 时返回空方法（process 统一回 400）；超限返回 __OVERSIZED__ 哨兵（回 413）。
        func completeRequest() -> ReviewHTTPRequest? {
            if data.count > Self.maxHeaderBytes + Self.maxContentLength {
                return ReviewHTTPRequest(method: "__OVERSIZED__", path: "", body: Data(), headers: [:])
            }
            if !headerParsed {
                guard let headerEnd = Self.findHeaderEnd(data) else {
                    // 头迟迟不完整且已超头上限：按超限处置（slowloris 面）。
                    if data.count > Self.maxHeaderBytes {
                        return ReviewHTTPRequest(method: "__OVERSIZED__", path: "", body: Data(), headers: [:])
                    }
                    return nil
                }
                if headerEnd > Self.maxHeaderBytes {
                    return ReviewHTTPRequest(method: "__OVERSIZED__", path: "", body: Data(), headers: [:])
                }
                let headerText = String(data: data.prefix(headerEnd), encoding: .utf8) ?? ""
                let lines = headerText.components(separatedBy: "\r\n")
                guard let first = lines.first else { return nil }
                let parts = first.split(separator: " ").map(String.init)
                if parts.count < 2 {
                    method = ""
                    path = ""
                } else {
                    method = parts[0]
                    path = parts[1]
                }
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[name] = value
                    if name == "content-length" {
                        // 负数/巨值/不可解析一律非法：不得进入长度算术（防溢出 trap，B1）。
                        let parsed = Int(value) ?? -1
                        if parsed < 0 || parsed > Self.maxContentLength {
                            badContentLength = true
                            contentLength = 0
                        } else {
                            contentLength = parsed
                        }
                    }
                }
                headerParsed = true
                // 头部总字节数（含终止空行）即 headerEnd + 4。
                headerBytes = headerEnd + 4
                if badContentLength || method.isEmpty {
                    return ReviewHTTPRequest(method: method, path: path, body: Data(), headers: headers)
                }
            }
            // 头与正文可能分包到达：已解析头时只等正文齐备（URLSession 分段发送）。
            guard data.count >= headerBytes + contentLength else { return nil }
            let body = data.subdata(in: headerBytes..<(headerBytes + contentLength))
            return ReviewHTTPRequest(method: method, path: path, body: body, headers: headers)
        }

        private static func findHeaderEnd(_ data: Data) -> Int? {
            let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
            return data.range(of: terminator)?.lowerBound
        }
    }

    /// 处理任务盒（连接状态回调跨线程取消正在等待的处理）。
    private final class ProcessingTaskBox: @unchecked Sendable {
        var task: Task<Void, Never>?
    }

    private let manager: ReviewWindowManager
    private let queue = DispatchQueue(label: "com.mactool.feature.markreview.http")
    private let lock = NSLock()
    private var listener: NWListener?
    private var _port: NWEndpoint.Port?
    /// 内部端点令牌（写入 server.json 0600；内部路由须持令牌，公开面不校验）。
    private let token = UUID().uuidString
    /// 活跃连接（stop 时统一取消；lock 保护）。
    private var activeConnections: [NWConnection] = []

    /// 实际监听端口（listener ready 后写入 server.json 时赋值）。
    var port: Int? {
        lock.lock()
        defer { lock.unlock() }
        return _port.map { Int($0.rawValue) }
    }

    init(manager: ReviewWindowManager) {
        self.manager = manager
    }

    /// 启动监听（127.0.0.1 随机端口）；ready 后写 server.json。
    func start() {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            FileHandle.standardError.write(Data("Failed to start mark-review local HTTP bridge: \(error)\n".utf8))
            return
        }
        lock.lock()
        self.listener = listener
        lock.unlock()
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let actualPort = listener.port {
                    self.lock.lock()
                    self._port = actualPort
                    self.lock.unlock()
                    self.writeServerInfo(port: Int(actualPort.rawValue))
                }
            case .failed(let error):
                FileHandle.standardError.write(Data("mark-review HTTP bridge failed: \(error)\n".utf8))
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
    }

    /// 停止监听并移除 server.json；活跃连接一并取消（防停桥后连接泄漏）。
    func stop() {
        lock.lock()
        let current = listener
        let connections = activeConnections
        listener = nil
        _port = nil
        activeConnections.removeAll()
        lock.unlock()
        current?.cancel()
        connections.forEach { $0.cancel() }
        try? FileManager.default.removeItem(at: MarkReviewPaths.serverInfoURL)
    }

    /// 连接收尾：从活跃表摘除并取消。
    private func finishConnection(_ connection: NWConnection) {
        lock.lock()
        activeConnections.removeAll { $0 === connection }
        lock.unlock()
        connection.cancel()
    }

    private func writeServerInfo(port: Int) {
        struct ServerInfo: Codable {
            var port: Int
            var pid: Int32
            var token: String
        }
        guard let data = try? JSONEncoder().encode(ServerInfo(port: port, pid: Darwin.getpid(), token: token)) else { return }
        try? FileManager.default.createDirectory(at: MarkReviewPaths.markReviewDirectory, withIntermediateDirectories: true)
        try? data.write(to: MarkReviewPaths.serverInfoURL, options: .atomic)
        // 令牌文件对同机其他用户不可读。
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: MarkReviewPaths.serverInfoURL.path
        )
    }

    // MARK: - 连接处理

    private func handle(_ connection: NWConnection) {
        lock.lock()
        activeConnections.append(connection)
        lock.unlock()
        connection.start(queue: queue)
        let accumulator = RequestAccumulator()
        let taskBox = ProcessingTaskBox()
        // 空闲超时（30s 无新字节即断开）：防慢速滴灌把连接与累积器永久驻留。
        func scheduleIdleReset() {
            accumulator.idleWork?.cancel()
            let work = DispatchWorkItem { [weak connection] in
                connection?.cancel()
            }
            accumulator.idleWork = work
            queue.asyncAfter(deadline: .now() + 30, execute: work)
        }
        scheduleIdleReset()
        // 客户端断开/连接失败时取消正在等待的处理（M3 的 HTTP 侧联动）。
        connection.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed:
                taskBox.task?.cancel()
            default:
                break
            }
        }
        func receiveNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1024 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else {
                    connection.cancel()
                    return
                }
                if let data, !data.isEmpty {
                    accumulator.data.append(data)
                    scheduleIdleReset()
                }
                if error != nil {
                    self.finishConnection(connection)
                    return
                }
                if let request = accumulator.completeRequest() {
                    accumulator.idleWork?.cancel()
                    taskBox.task = Task { @MainActor in
                        let response = await self.process(
                            method: request.method,
                            path: request.path,
                            body: request.body,
                            headers: request.headers
                        )
                        self.send(response: response, on: connection)
                    }
                    return
                }
                if isComplete {
                    self.finishConnection(connection)
                    return
                }
                receiveNext()
            }
        }
        receiveNext()
    }

    private func send(response: (status: Int, reason: String, body: String), on connection: NWConnection) {
        let text = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
            + "Content-Type: application/json\r\n"
            + "Content-Length: \(response.body.utf8.count)\r\n"
            + "Connection: close\r\n\r\n"
            + response.body
        connection.send(content: Data(text.utf8), completion: .contentProcessed { [weak self] _ in
            self?.finishConnection(connection)
        })
    }

    // MARK: - 请求处理（与旧版 handle_http_connection 对等）

    @MainActor
    private func process(method: String, path: String, body: Data, headers: [String: String]) async -> (status: Int, reason: String, body: String) {
        if method == "__OVERSIZED__" {
            return Self.errorResponse(status: 413, reason: "Payload Too Large", message: "请求体过大")
        }
        if method.isEmpty {
            return Self.errorResponse(status: 400, reason: "Bad Request", message: "请求格式错误")
        }
        if method == "GET", path == "/api/health" {
            return (200, "OK", "{\"ok\":true}")
        }
        if method == "POST", path == "/api/review" {
            return await processReview(body: body)
        }
        // 内部端点（从模式转发专用）：先校验 server.json 令牌头（m9）。
        let internalPaths: Set<String> = ["/api/status", "/api/open", "/api/open-inbox", "/api/focus"]
        if internalPaths.contains(path), headers["x-markreview-token"] != token {
            return Self.errorResponse(status: 401, reason: "Unauthorized", message: "未授权")
        }
        if method == "GET", path == "/api/status" {
            let data = (try? JSONEncoder().encode(manager.statusSnapshot())) ?? Data("{}".utf8)
            return (200, "OK", String(data: data, encoding: .utf8) ?? "{}")
        }
        if method == "POST", path == "/api/open" {
            return await processOpen(body: body)
        }
        if method == "POST", path == "/api/open-inbox" {
            manager.openInbox()
            return (200, "OK", "{\"opened\":true}")
        }
        if method == "POST", path == "/api/focus" {
            struct FocusRequest: Decodable { var label: String }
            if let request = try? JSONDecoder().decode(FocusRequest.self, from: body) {
                manager.focusWindow(label: request.label)
            }
            return (200, "OK", "{\"focused\":true}")
        }
        return Self.errorResponse(status: 404, reason: "Not Found", message: "接口不存在")
    }

    @MainActor
    private func processReview(body: Data) async -> (status: Int, reason: String, body: String) {
        let request: MarkReviewReviewRequest
        do {
            request = try JSONDecoder().decode(MarkReviewReviewRequest.self, from: body)
        } catch {
            return Self.errorResponse(status: 400, reason: "Bad Request", message: "JSON 解析失败：\(error.localizedDescription)")
        }
        let content: String
        do {
            content = try Self.resolvedContent(request)
        } catch {
            return Self.errorResponse(status: 400, reason: "Bad Request", message: error.localizedDescription)
        }
        let document = MarkReviewDocument(
            content: content,
            filePath: request.filePath,
            title: request.title,
            requestId: nil
        )
        do {
            let outcome = try await manager.present(document: document, waitForReview: request.waitForReview)
            if request.waitForReview, let result = outcome.result {
                let data = (try? JSONEncoder().encode(result)) ?? Data("{}".utf8)
                return (200, "OK", String(data: data, encoding: .utf8) ?? "{}")
            }
            return (200, "OK", "{\"status\":\"opened\"}")
        } catch ReviewBridgeError.channelClosed {
            return Self.errorResponse(status: 500, reason: "Internal Server Error", message: "审阅通道已关闭")
        } catch {
            return Self.errorResponse(status: 500, reason: "Internal Server Error", message: error.localizedDescription)
        }
    }

    /// 打开一篇文档并回 label（从模式转发入口；校验口径与 /api/review 一致）。
    @MainActor
    private func processOpen(body: Data) async -> (status: Int, reason: String, body: String) {
        let request: MarkReviewReviewRequest
        do {
            request = try JSONDecoder().decode(MarkReviewReviewRequest.self, from: body)
        } catch {
            return Self.errorResponse(status: 400, reason: "Bad Request", message: "JSON 解析失败：\(error.localizedDescription)")
        }
        let content: String
        do {
            content = try Self.resolvedContent(request)
        } catch {
            return Self.errorResponse(status: 400, reason: "Bad Request", message: error.localizedDescription)
        }
        let document = MarkReviewDocument(
            content: content,
            filePath: request.filePath,
            title: request.title,
            requestId: nil
        )
        do {
            let outcome = try await manager.present(document: document, waitForReview: false)
            let responseBody = StrictJSON.encodeString(.object([
                "label": .string(outcome.label),
                "opened": .bool(true)
            ]))
            return (200, "OK", responseBody)
        } catch ReviewBridgeError.channelClosed {
            return Self.errorResponse(status: 500, reason: "Internal Server Error", message: "审阅通道已关闭")
        } catch {
            return Self.errorResponse(status: 500, reason: "Internal Server Error", message: error.localizedDescription)
        }
    }

    /// 内容解析：content 优先，其次读文件；错误消息与旧版逐字一致。
    private static func resolvedContent(_ request: MarkReviewReviewRequest) throws -> String {
        if let content = request.content {
            return content
        }
        if let filePath = request.filePath {
            do {
                return try String(contentsOfFile: filePath, encoding: .utf8)
            } catch {
                throw MarkReviewBridgeFailure(message: "无法读取文件 \(filePath)：\(error.localizedDescription)")
            }
        }
        throw MarkReviewBridgeFailure(message: "必须提供 content 或 file_path 之一")
    }

    private static func errorResponse(status: Int, reason: String, message: String) -> (status: Int, reason: String, body: String) {
        let body = StrictJSON.encodeString(.object(["error": .string(message)]))
        return (status, reason, body)
    }
}
