import Darwin
import ExtensionTransport
import Foundation
import PluginSDK

/// `--mcp` 转发器（与旧版 mcp.rs 对等）：自身不弹窗；
/// 工具调用先确保 GUI 在线（探活 server.json，缺失则以同二进制拉起
/// 独立 GUI 并轮询等待），再经 HTTP 桥转发审阅请求并原样回传响应体。
/// 父进程死亡看门狗与可选空闲回收在启动时装配。
enum MarkReviewMCP {
    /// 工具声明（名称/描述/schema 与旧版逐字一致；顺序稳定）。
    static let tools: [ExternalMCPTool] = [
        ExternalMCPTool(
            name: "review_markdown",
            description: "在 Mark Review 桌面应用中打开 Markdown 内容或 Markdown 文件（完整支持数学公式、Mermaid 与 PlantUML 渲染），供用户阅读、编辑，并选择「确认通过」或「提出修改」。",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "content": .object([
                        "type": .string("string"),
                        "description": .string("要渲染并审阅的 Markdown 内容。若已提供 file_path 则可省略。")
                    ]),
                    "file_path": .object([
                        "type": .string("string"),
                        "description": .string("要打开审阅的 Markdown 文件绝对路径。")
                    ]),
                    "title": .object([
                        "type": .string("string"),
                        "description": .string("可选，显示在审阅窗口标题栏的标题。")
                    ]),
                    "wait_for_review": .object([
                        "type": .string("boolean"),
                        "description": .string("为 true（默认）时阻塞等待用户点击「确认通过」或「提出修改」，并返回最终 Markdown 与审阅结论。"),
                        "default": .bool(true)
                    ])
                ])
            ])
        ),
        ExternalMCPTool(
            name: "open_markdown_file",
            description: "在 Mark Review 中打开本地 Markdown 文件，不等待审阅结论。",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "file_path": .object([
                        "type": .string("string"),
                        "description": .string("Markdown 文件的绝对路径。")
                    ]),
                    "title": .object([
                        "type": .string("string"),
                        "description": .string("可选，显示标题。")
                    ])
                ]),
                "required": .array([.string("file_path")])
            ])
        )
    ]

    /// 活动盒（空闲回收判定用，任意线程可触摸）：在途调用计数保护长等待不被误杀（M6）。
    private final class ActivityBox: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date()
        private var inFlight = 0

        func begin() {
            lock.lock()
            inFlight += 1
            last = Date()
            lock.unlock()
        }

        func end() {
            lock.lock()
            inFlight = max(0, inFlight - 1)
            last = Date()
            lock.unlock()
        }

        /// 无在途调用且空闲超过上限时才允许回收退出。
        func shouldIdleExit(limit: TimeInterval) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return inFlight == 0 && Date().timeIntervalSince(last) > limit
        }
    }

    /// 运行 MCP 转发器到 stdin EOF（调用方负责阻塞等待）。
    static func run() async {
        ExternalPluginMainModes.ignoreSIGPIPE()
        MarkReviewMCPRegistry.register()
        let activity = ActivityBox()
        ExternalPluginMCP.startParentWatchdog {
            MarkReviewMCPRegistry.unregister()
            Darwin.exit(0)
        }
        if let idleLimit = Self.idleTimeoutSeconds() {
            Task.detached {
                while true {
                    try? await Task.sleep(for: .seconds(5))
                    if activity.shouldIdleExit(limit: TimeInterval(idleLimit)) {
                        MarkReviewMCPRegistry.unregister()
                        Darwin.exit(0)
                    }
                }
            }
        }
        let dispatcher = ExternalMCPDispatcher(
            serverName: "mark-review",
            serverVersion: MarkReviewCatalog.version,
            tools: tools
        ) { name, arguments in
            activity.begin()
            defer { activity.end() }
            return try await Self.handleToolCall(name: name, arguments: arguments)
        }
        await ExternalPluginMCP.run(dispatcher: dispatcher)
        MarkReviewMCPRegistry.unregister()
    }

    /// 空闲回收秒数（环境变量 MARK_REVIEW_MCP_IDLE_SECS>0 时启用，缺省关闭，
    /// 与旧版一致——关掉可避免打扰长时间静默的活会话）。
    private static func idleTimeoutSeconds() -> Int? {
        guard let raw = ProcessInfo.processInfo.environment["MARK_REVIEW_MCP_IDLE_SECS"],
            let value = Int(raw), value > 0
        else { return nil }
        return value
    }

    /// 工具调用分发：先确保 GUI 在线，再按工具转发。
    /// 校验与错误文本与旧版逐字对等（抛 ExternalMCPToolError 映射 isError）。
    private static func handleToolCall(name: String, arguments: JSONValue) async throws -> String {
        // 先本地校验/未知工具判定再拉起 GUI：缺参调用不白拉起界面（m4）。
        switch name {
        case "review_markdown":
            let content = stringField(arguments, "content")
            let filePath = stringField(arguments, "file_path")
            let title = stringField(arguments, "title")
            let wait = boolField(arguments, "wait_for_review") ?? true
            if content == nil, filePath == nil {
                throw ExternalMCPToolError("必须提供 `content` 或 `file_path` 之一。")
            }
            let port = try await ensureGUIRunning()
            let request = MarkReviewReviewRequest(content: content, filePath: filePath, title: title, waitForReview: wait)
            return try await forward(port: port, request: request)
        case "open_markdown_file":
            guard let filePath = stringField(arguments, "file_path") else {
                throw ExternalMCPToolError("缺少必填参数 `file_path`。")
            }
            let port = try await ensureGUIRunning()
            let request = MarkReviewReviewRequest(
                content: nil,
                filePath: filePath,
                title: stringField(arguments, "title"),
                waitForReview: false
            )
            return try await forward(port: port, request: request)
        default:
            throw ExternalMCPToolError("未知工具：\(name)")
        }
    }

    /// 转发一次审阅请求并回传响应体；HTTP ≥400 与旧版一致映射。
    private static func forward(port: Int, request: MarkReviewReviewRequest) async throws -> String {
        let response: ReviewHTTPClient.Response
        do {
            response = try await ReviewHTTPClient.postReview(port: port, request: request)
        } catch {
            throw ExternalMCPToolError("请求失败：\(error.localizedDescription)")
        }
        if response.status >= 400 {
            throw ExternalMCPToolError("Mark Review 返回 HTTP \(response.status)：\(response.body)")
        }
        return response.body
    }

    /// 确保 GUI 在线并返回桥端口：先探活已有实例，
    /// 不在线则拉起同二进制 GUI（三流置空、独立常驻）并轮询等待（上限 12 秒）。
    private static func ensureGUIRunning() async throws -> Int {
        if let info = ReviewServerInfo.read(), MarkReviewMCPRegistry.isAlive(info.pid),
            await ReviewHTTPClient.health(port: info.port) {
            return info.port
        }
        guard let executablePath = Bundle.main.executablePath else {
            throw ExternalMCPToolError("无法定位当前可执行文件")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = []
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw ExternalMCPToolError("无法启动 Mark Review 界面：\(error.localizedDescription)")
        }
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if let info = ReviewServerInfo.read(), MarkReviewMCPRegistry.isAlive(info.pid),
                await ReviewHTTPClient.health(port: info.port, timeout: 1) {
                return info.port
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        throw ExternalMCPToolError("等待 Mark Review 界面启动超时")
    }

    private static func stringField(_ object: JSONValue, _ key: String) -> String? {
        guard case .object(let fields) = object, case .string(let value) = fields[key] else { return nil }
        return value
    }

    private static func boolField(_ object: JSONValue, _ key: String) -> Bool? {
        guard case .object(let fields) = object, case .bool(let value) = fields[key] else { return nil }
        return value
    }
}
