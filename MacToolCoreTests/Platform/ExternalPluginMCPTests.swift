//
// ExternalPluginMCPTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// SDK MCP 标准入口测试（docs/mark-review-native-plugin-design.md §4.1/§4.2）：
// - 分发器纯逻辑：initialize 回显/缺省版本、ping、tools/list、
//   tools/call 成功与 handler 抛错（isError）、未知方法 -32601、
//   通知（无 id）不回包、arguments 缺省空对象；
// - MainModes 三态：未请求不输出、已输出清单字节、构造失败不输出。
// 全程无真实进程/管道。
//

import ExtensionTransport
import Foundation
import PluginSDK
import XCTest

final class ExternalPluginMCPTests: XCTestCase {
    // MARK: - 夹具

    private func makeDispatcher(
        handler: @escaping ExternalMCPToolHandler = { name, arguments in
            guard name == "echo" else {
                throw ExternalMCPToolError("未知工具：\(name)")
            }
            if case .object(let object) = arguments, case .string(let text) = object["text"] {
                return text
            }
            return "ok"
        }
    ) -> ExternalMCPDispatcher {
        ExternalMCPDispatcher(
            serverName: "test-srv",
            serverVersion: "9.9",
            tools: [
                ExternalMCPTool(
                    name: "echo",
                    description: "回显文本",
                    inputSchema: .object(["type": .string("object")])
                ),
                ExternalMCPTool(
                    name: "ping2",
                    description: "第二工具",
                    inputSchema: .object(["type": .string("object")])
                )
            ],
            handler: handler
        )
    }

    private func object(_ value: JSONValue) -> [String: JSONValue] {
        guard case .object(let object) = value else {
            XCTFail("期望 object，实际 \(value)")
            return [:]
        }
        return object
    }

    private func stringValue(_ value: JSONValue?) -> String? {
        guard case .string(let text) = value else { return nil }
        return text
    }

    private func request(method: String, id: JSONValue = .number(.int(1)), params: JSONValue? = nil) -> JSONValue {
        var message: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": id, "method": .string(method)]
        if let params { message["params"] = params }
        return .object(message)
    }

    // MARK: - initialize / ping

    func testInitializeEchoesRequestedProtocolVersion() async {
        let response = await makeDispatcher().handle(
            request(method: "initialize", params: .object([
                "protocolVersion": .string("2025-06-18"),
                "capabilities": .object([:]),
                "clientInfo": .object(["name": .string("probe")])
            ]))
        )
        let result = object(response!["result"]!)
        XCTAssertEqual(stringValue(result["protocolVersion"]), "2025-06-18")
        let serverInfo = object(result["serverInfo"]!)
        XCTAssertEqual(stringValue(serverInfo["name"]), "test-srv")
        XCTAssertEqual(stringValue(serverInfo["version"]), "9.9")
    }

    func testInitializeDefaultsProtocolVersion() async {
        let response = await makeDispatcher().handle(request(method: "initialize"))
        let result = object(response!["result"]!)
        XCTAssertEqual(stringValue(result["protocolVersion"]), "2024-11-05")
    }

    func testPingReturnsEmptyResult() async {
        let response = await makeDispatcher().handle(request(method: "ping"))
        XCTAssertEqual(response!["result"], .object([:]))
        XCTAssertEqual(response!["id"], .number(.int(1)))
    }

    // MARK: - tools/list 与 tools/call

    func testToolsListPreservesOrderAndSchema() async {
        let response = await makeDispatcher().handle(request(method: "tools/list"))
        let result = object(response!["result"]!)
        guard case .array(let tools) = result["tools"] else {
            XCTFail("tools 应为数组")
            return
        }
        XCTAssertEqual(tools.count, 2)
        XCTAssertEqual(stringValue(object(tools[0])["name"]), "echo")
        XCTAssertEqual(stringValue(object(tools[1])["name"]), "ping2")
        XCTAssertEqual(stringValue(object(object(tools[0])["inputSchema"]!)["type"]), "object")
    }

    func testToolsCallSuccessReturnsTextContent() async {
        let response = await makeDispatcher().handle(
            request(method: "tools/call", params: .object([
                "name": .string("echo"),
                "arguments": .object(["text": .string("你好")])
            ]))
        )
        let result = object(response!["result"]!)
        guard case .array(let content) = result["content"], let first = content.first else {
            XCTFail("content 应为非空数组")
            return
        }
        XCTAssertEqual(stringValue(object(first)["text"]), "你好")
        XCTAssertNil(result["isError"])
    }

    func testToolsCallHandlerThrowMapsToIsError() async {
        let response = await makeDispatcher().handle(
            request(method: "tools/call", params: .object([
                "name": .string("nope"),
                "arguments": .object([:])
            ]))
        )
        let result = object(response!["result"]!)
        XCTAssertEqual(result["isError"], .bool(true))
        guard case .array(let content) = result["content"], let first = content.first else {
            XCTFail("content 应为非空数组")
            return
        }
        XCTAssertEqual(stringValue(object(first)["text"]), "未知工具：nope")
    }

    func testToolsCallMissingArgumentsDefaultsToEmptyObject() async {
        let dispatcher = makeDispatcher(handler: { _, arguments in
            arguments == .object([:]) ? "empty" : "other"
        })
        let response = await dispatcher.handle(
            request(method: "tools/call", params: .object(["name": .string("echo")]))
        )
        let result = object(response!["result"]!)
        guard case .array(let content) = result["content"], let first = content.first else {
            XCTFail("content 应为非空数组")
            return
        }
        XCTAssertEqual(stringValue(object(first)["text"]), "empty")
    }

    // MARK: - 未知方法与通知

    func testUnknownMethodReturnsJSONRPCError() async {
        let response = await makeDispatcher().handle(request(method: "resources/list"))
        let error = object(response!["error"]!)
        XCTAssertEqual(error["code"], .number(.int(-32601)))
        XCTAssertEqual(stringValue(error["message"]), "未找到方法：resources/list")
        XCTAssertEqual(response!["id"], .number(.int(1)))
    }

    func testNotificationReturnsNil() async {
        let notification: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string("notifications/initialized")
        ])
        let response = await makeDispatcher().handle(notification)
        XCTAssertNil(response)
    }

    // MARK: - print-manifest 三态

    func testPrintManifestNotRequestedDoesNotWrite() {
        var written = Data()
        let outcome = ExternalPluginMainModes.printManifestIfRequested(
            arguments: ["prog"],
            makeManifest: { try Self.makeManifest() },
            write: { written = $0 }
        )
        XCTAssertEqual(outcome, .notRequested)
        XCTAssertTrue(written.isEmpty)
    }

    func testPrintManifestPrintedWritesManifestJSON() throws {
        var written = Data()
        let outcome = ExternalPluginMainModes.printManifestIfRequested(
            arguments: ["prog", "--print-manifest"],
            makeManifest: { try Self.makeManifest() },
            write: { written = $0 }
        )
        XCTAssertEqual(outcome, .printed)
        let parsed = try StrictJSON.parse(written)
        XCTAssertEqual(stringValue(object(parsed)["id"]), "com.example.mcp")
    }

    func testPrintManifestFailedWhenMakerThrows() {
        var written = Data()
        let outcome = ExternalPluginMainModes.printManifestIfRequested(
            arguments: ["prog", "--print-manifest"],
            makeManifest: { throw PluginError.invalidState("构造失败") },
            write: { written = $0 }
        )
        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(written.isEmpty)
    }

    // MARK: - 清单夹具

    private static func makeManifest() throws -> PluginManifest {
        let schema: JSONValue = .object(["type": .string("object")])
        return try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string("com.example.mcp"),
            "name": .string("MCP 测试插件"),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("process"),
                "protocolVersion": .number(.int(1)),
                "entrypoints": .object([
                    "macos-arm64": .string("Example.app/Contents/MacOS/Example"),
                    "macos-x86_64": .string("Example.app/Contents/MacOS/Example")
                ])
            ]),
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array([.string("onCommand:com.example.mcp.ping")]),
            "contributions": .object([
                "commands": .array([.object([
                    "id": .string("com.example.mcp.ping"),
                    "title": .string("Ping"),
                    "inputSchema": schema,
                    "outputSchema": schema,
                    "effect": .string("localMutation")
                ])]),
                "menus": .array([])
            ])
        ]))
    }
}
