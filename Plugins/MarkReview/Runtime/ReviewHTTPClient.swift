import Foundation

/// server.json 的读取器（port/pid）：MCP 转发器、CLI 转发与从模式解析共用。
enum ReviewServerInfo {
    /// 当前桥的监听端口、进程与令牌（文件缺失/损坏返回 nil；旧文件无令牌字段时为 nil）。
    static func read() -> (port: Int, pid: Int32, token: String?)? {
        struct ServerInfo: Codable {
            var port: Int
            var pid: Int32
            var token: String?
        }
        guard let data = try? Data(contentsOf: MarkReviewPaths.serverInfoURL),
            let info = try? JSONDecoder().decode(ServerInfo.self, from: data)
        else { return nil }
        return (info.port, info.pid, info.token)
    }
}

/// 回环 HTTP 桥客户端（与 ReviewHTTPServer 的路由对等）。
enum ReviewHTTPClient {
    /// 一次 HTTP 响应的状态码与正文文本。
    struct Response {
        var status: Int
        var body: String
    }

    /// 健康探查（任意失败返回 false）。
    static func health(port: Int, timeout: TimeInterval = 2) async -> Bool {
        guard let url = endpoint(port: port, path: "/api/health") else { return false }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        guard let (_, response) = try? await URLSession.shared.data(for: request),
            let http = response as? HTTPURLResponse
        else { return false }
        return http.statusCode == 200
    }

    /// 提交一次审阅请求并等待响应正文（等待模式使用长超时）。
    static func postReview(port: Int, request: MarkReviewReviewRequest) async throws -> Response {
        try await postJSON(
            port: port,
            path: "/api/review",
            body: request,
            timeout: request.waitForReview ? 86_400 : 30
        )
    }

    /// 打开一篇文档并取回其窗口标签（从模式转发用，失败抛错）。
    static func postOpen(port: Int, request: MarkReviewReviewRequest) async throws -> (label: String, opened: Bool) {
        let response = try await postJSON(port: port, path: "/api/open", body: request, timeout: 30, headers: tokenHeaders())
        guard response.status == 200,
            let data = response.body.data(using: .utf8),
            let decoded = try? JSONDecoder().decode(OpenResponse.self, from: data)
        else {
            throw MarkReviewBridgeFailure(message: "Mark Review 返回 HTTP \(response.status)：\(response.body)")
        }
        return (decoded.label, decoded.opened)
    }

    /// 查询主实例状态（从模式转发用）。
    static func getStatus(port: Int) async throws -> MarkReviewStatus {
        guard let url = endpoint(port: port, path: "/api/status") else {
            throw MarkReviewBridgeFailure(message: "桥地址无效")
        }
        var request = URLRequest(url: url, timeoutInterval: 10)
        for (name, value) in tokenHeaders() {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw MarkReviewBridgeFailure(message: "状态查询失败：HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        return try JSONDecoder().decode(MarkReviewStatus.self, from: data)
    }

    /// 请求主实例打开评审列表窗。
    static func postOpenInbox(port: Int) async throws {
        _ = try await postJSON(port: port, path: "/api/open-inbox", body: EmptyBody(), timeout: 10, headers: tokenHeaders())
    }

    /// 请求主实例聚焦指定窗口。
    static func postFocus(port: Int, label: String) async throws {
        _ = try await postJSON(port: port, path: "/api/focus", body: FocusBody(label: label), timeout: 10, headers: tokenHeaders())
    }

    // MARK: - 内部

    private struct OpenResponse: Decodable {
        var label: String
        var opened: Bool
    }

    private struct EmptyBody: Encodable {}

    private struct FocusBody: Encodable {
        var label: String
    }

    private static func endpoint(port: Int, path: String) -> URL? {
        URL(string: "http://127.0.0.1:\(port)\(path)")
    }

    /// 内部端点令牌头（从 server.json 读当前所有者令牌；缺失则不带）。
    private static func tokenHeaders() -> [String: String] {
        guard let token = ReviewServerInfo.read()?.token, !token.isEmpty else { return [:] }
        return ["x-markreview-token": token]
    }

    private static func postJSON<B: Encodable>(port: Int, path: String, body: B, timeout: TimeInterval, headers: [String: String] = [:]) async throws -> Response {
        guard let url = endpoint(port: port, path: path) else {
            throw MarkReviewBridgeFailure(message: "桥地址无效")
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return Response(status: status, body: String(data: data, encoding: .utf8) ?? "")
    }
}
