//
// ExternalPluginMCP.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ProcessEntry
//
// 插件 MCP stdio 标准入口（非宿主协议面）：插件只声明工具与调用回调，
// 分发与传输由 SDK 统一实现，替代各插件手写 JSON-RPC 循环
// （此前 PassVault 走 Rust pwb + C launcher 分流，Swift 新插件无现成路径）。
// 语义对齐 MCP 2024-11-05 的 initialize/ping/tools 子集：
// - initialize 回显客户端请求的 protocolVersion（缺省回退默认值）；
// - 通知（无 id）不回包；无法解析的行由主循环跳过；
// - 未知方法回 JSON-RPC 错误 -32601；
// - 工具 handler 抛错映射为 isError 文本结果（不冒泡为协议错误）；
// - tools/call 缺省 arguments 视为空对象。
// 主循环顺序处理消息（与既有转发器实现一致：长耗时工具调用期间
// 后续消息排队，客户端不得依赖并发响应）。
//

import Darwin
import Foundation
import PluginSDK

// MARK: - 工具声明与错误

/// 一项 MCP 工具声明（名称、说明与输入 schema 原样透传给客户端）。
public struct ExternalMCPTool: Sendable {
    /// 工具名。
    public let name: String
    /// 工具说明。
    public let description: String
    /// 输入 JSON Schema（JSONValue 原样输出）。
    public let inputSchema: JSONValue

    /// 公开构造。
    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

/// 工具 handler 的结构化错误：message 原样成为 isError 文本。
public struct ExternalMCPToolError: Error, LocalizedError, Sendable {
    /// 面向客户端的错误文本。
    public let message: String

    /// 公开构造。
    public init(_ message: String) {
        self.message = message
    }

    /// 协议错误描述（分发器据此取文本）。
    public var errorDescription: String? { message }
}

/// 工具调用回调：参数为工具名与 arguments（缺省空对象），
/// 返回文本结果；抛错由分发器映射为 isError 结果。
public typealias ExternalMCPToolHandler =
    @Sendable (_ name: String, _ arguments: JSONValue) async throws -> String

// MARK: - 纯分发器

/// MCP 消息分发器（纯逻辑，无 IO）：输入单条 JSON-RPC 消息，
/// 输出应答 JSONValue；通知返回 nil。可独立单元测试。
public struct ExternalMCPDispatcher: Sendable {
    /// serverInfo.name。
    public let serverName: String
    /// serverInfo.version。
    public let serverVersion: String
    /// 客户端未给出 protocolVersion 时回退的协定版本。
    public let defaultProtocolVersion: String
    /// 声明工具集（tools/list 按此顺序输出）。
    public let tools: [ExternalMCPTool]

    private let handler: ExternalMCPToolHandler

    /// 公开构造。
    public init(
        serverName: String,
        serverVersion: String,
        defaultProtocolVersion: String = "2024-11-05",
        tools: [ExternalMCPTool],
        handler: @escaping ExternalMCPToolHandler
    ) {
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.defaultProtocolVersion = defaultProtocolVersion
        self.tools = tools
        self.handler = handler
    }

    /// 处理一条消息；无 id（通知）或非对象消息返回 nil。
    public func handle(_ message: JSONValue) async -> JSONValue? {
        guard case .object(let object) = message,
            let id = object["id"]
        else { return nil }
        let method: String
        if case .string(let rawMethod) = object["method"] {
            method = rawMethod
        } else {
            method = ""
        }
        let params: [String: JSONValue]
        if case .object(let rawParams) = object["params"] {
            params = rawParams
        } else {
            params = [:]
        }

        switch method {
        case "initialize":
            let requested: String
            if case .string(let version) = params["protocolVersion"] {
                requested = version
            } else {
                requested = defaultProtocolVersion
            }
            return Self.envelope(id: id, result: .object([
                "protocolVersion": .string(requested),
                "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object([
                    "name": .string(serverName),
                    "version": .string(serverVersion)
                ])
            ]))
        case "ping":
            return Self.envelope(id: id, result: .object([:]))
        case "tools/list":
            let entries = tools.map { tool in
                JSONValue.object([
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "inputSchema": tool.inputSchema
                ])
            }
            return Self.envelope(id: id, result: .object(["tools": .array(entries)]))
        case "tools/call":
            return await handleToolCall(id: id, params: params)
        default:
            return Self.envelope(errorID: id, code: -32601, message: "未找到方法：\(method)")
        }
    }

    private func handleToolCall(id: JSONValue, params: [String: JSONValue]) async -> JSONValue {
        let name: String
        if case .string(let rawName) = params["name"] {
            name = rawName
        } else {
            name = ""
        }
        let arguments = params["arguments"] ?? .object([:])
        do {
            let text = try await handler(name, arguments)
            return Self.envelope(id: id, result: .object([
                "content": .array([.object([
                    "type": .string("text"),
                    "text": .string(text)
                ])])
            ]))
        } catch {
            let text = (error as? ExternalMCPToolError)?.message
                ?? (error as? LocalizedError)?.errorDescription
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

    private static func envelope(errorID: JSONValue, code: Int64, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": errorID,
            "error": .object([
                "code": .number(.int(code)),
                "message": .string(message)
            ])
        ])
    }
}

// MARK: - stdio 主循环与父进程看门狗

/// 插件 MCP stdio 入口：逐行读 stdin、顺序分发、逐行写 stdout，
/// 直到输入 EOF。stdout 只允许 MCP 消息（诊断必须走 stderr）。
public enum ExternalPluginMCP {
    /// MCP 线缆默认解析上限：大文档往返不受 StrictJSON 默认 1MiB 限制。
    public static let wireBounds = JSONDecodeBounds(
        maxBytes: 64 * 1024 * 1024,
        maxDepth: 64,
        maxStringLength: 16 * 1024 * 1024,
        maxContainerElements: 65_536
    )

    /// 运行 stdio 主循环到 EOF。
    /// - Parameters:
    ///   - dispatcher: 纯消息分发器。
    ///   - input/output: 标准输入/输出句柄（测试可注入管道）。
    public static func run(
        dispatcher: ExternalMCPDispatcher,
        input: FileHandle = .standardInput,
        output: FileHandle = .standardOutput
    ) async {
        // 逐字节行读（实测 AsyncStream+DispatchIO 在信号量阻塞的主线程结构下
        // 要等流结束才交付分段，故不采用分块方案）；行累积超过
        // wireBounds.maxBytes 即丢弃当前行直至下个换行，防无边界胀大内存
        // （上限与解析上限一致，超限行本会被 StrictJSON 拒绝）。
        var lineBytes: [UInt8] = []
        var discarding = false
        do {
            for try await byte in input.bytes {
                if byte == 0x0A {
                    if discarding {
                        discarding = false
                    } else {
                        await processLine(lineBytes, dispatcher: dispatcher, output: output)
                        lineBytes.removeAll(keepingCapacity: true)
                    }
                } else if !discarding {
                    if lineBytes.count >= wireBounds.maxBytes {
                        lineBytes.removeAll(keepingCapacity: true)
                        discarding = true
                    } else {
                        lineBytes.append(byte)
                    }
                }
            }
        } catch {
            return
        }
        // EOF 时的残余无换行行（与行迭代器语义一致，也处理一次）。
        guard !discarding, !lineBytes.isEmpty else { return }
        await processLine(lineBytes, dispatcher: dispatcher, output: output)
    }

    private static func processLine(
        _ bytes: [UInt8],
        dispatcher: ExternalMCPDispatcher,
        output: FileHandle
    ) async {
        guard let text = String(bytes: bytes, encoding: .utf8) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let message = try? StrictJSON.parse(trimmed, bounds: wireBounds) else { return }
        guard let response = await dispatcher.handle(message) else { return }
        let line = StrictJSON.encodeString(response) + "\n"
        _ = try? output.write(contentsOf: Data(line.utf8))
    }

    /// 父进程看门狗：以给定间隔轮询 ppid，发现父进程被替换（回到
    /// init/回收进程）时回调一次后停止轮询。回调内应做自身注销并退出，
    /// 避免客户端整体退出后 MCP 进程成为孤儿常驻。
    public static func startParentWatchdog(
        intervalSecs: UInt32 = 5,
        onParentReplaced: @escaping @Sendable () -> Void
    ) {
        let initialParent = Darwin.getppid()
        Task.detached {
            while true {
                try? await Task.sleep(for: .seconds(max(1, Int64(intervalSecs))))
                if Task.isCancelled { return }
                if Darwin.getppid() != initialParent {
                    onParentReplaced()
                    return
                }
            }
        }
    }
}
