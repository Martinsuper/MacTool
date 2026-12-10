//
// IdentifierTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T02 身份 ID 边界测试（docs/plugin-sdk-protocol.md 第 2 节）：
// - 命名空间 ID 与不透明 ID 使用不同格式校验；
// - 会话、代次、操作、请求、资源、租约与流标识类型互不混用；
// - 公开构造与 Codable 解码都执行校验，非法输入被拒绝；
// - Unicode、空段、路径字符与长度边界有真实用例。
//

import CoreTypes
import XCTest

final class IdentifierTests: XCTestCase {
    // MARK: 命名空间 ID：合法命名

    func testNamespacedIDAcceptsDocumentedNamespaceNames() throws {
        // 文档示例：清单与贡献中的真实命名。
        XCTAssertEqual(try PluginID("com.example.text-tools").rawValue, "com.example.text-tools")
        XCTAssertEqual(try CommandID("com.example.text-tools.normalize").rawValue, "com.example.text-tools.normalize")
        XCTAssertEqual(try CapabilityID("clipboard.write").rawValue, "clipboard.write")
        XCTAssertEqual(try ServiceContractID("com.example.contract").rawValue, "com.example.contract")
        XCTAssertEqual(try ProviderID("com.example.provider").rawValue, "com.example.provider")
        XCTAssertEqual(try MethodID("normalize-text").rawValue, "normalize-text")
        // 数字段与连字符段都允许；段内连字符合法。
        XCTAssertNotNil(try PluginID("0com.123-x"))
        XCTAssertNotNil(try CommandID("a-b.c"))
    }

    // MARK: 命名空间 ID：非法命名

    func testNamespacedIDRejectsUppercaseAndNonASCII() {
        assertNamespacedRejected("Com.example")
        assertNamespacedRejected("com.Example")
        // Unicode 命名（中文、全角点号、变音符）一律拒绝。
        assertNamespacedRejected("插件.例子")
        assertNamespacedRejected("com.example．text")
        assertNamespacedRejected("com.Exämple")
    }

    func testNamespacedIDRejectsEmptySegmentsAndPathCharacters() {
        assertNamespacedRejected("com..example")
        assertNamespacedRejected(".com.example")
        assertNamespacedRejected("com.example.")
        assertNamespacedRejected("com/example.text")
        assertNamespacedRejected("com\\example.text")
        assertNamespacedRejected("com example")
        assertNamespacedRejected("com_example")
        assertNamespacedRejected("com.example+text")
        assertNamespacedRejected("")
    }

    func testNamespacedIDEnforcesByteLimit() {
        // 恰好 128 字节（ASCII，字符数即字节数）合法。
        let exact = String(repeating: "a", count: 127) + "b"
        XCTAssertEqual(exact.utf8.count, 128)
        XCTAssertNotNil(try PluginID(exact))
        // 129 字节拒绝。
        let over = exact + "c"
        XCTAssertEqual(over.utf8.count, 129)
        assertNamespacedRejected(over, expected: .tooLong(maximumBytes: 128))
    }

    // MARK: 不透明 ID：设计中的形式必须可用

    func testOpaqueIDAcceptsDesignedForms() throws {
        XCTAssertEqual(try SessionID("session-a").rawValue, "session-a")
        XCTAssertEqual(try GenerationID("gen-a").rawValue, "gen-a")
        XCTAssertEqual(try OperationID("op-1").rawValue, "op-1")
        // RPC id：宿主 h-1、插件 p-1，各自递增。
        XCTAssertEqual(try RequestID("h-1").rawValue, "h-1")
        XCTAssertEqual(try RequestID("p-1").rawValue, "p-1")
        XCTAssertEqual(try ResourceID("resource-42").rawValue, "resource-42")
        XCTAssertEqual(try LeaseID("lease-7").rawValue, "lease-7")
        XCTAssertEqual(try StreamID("stream-1").rawValue, "stream-1")
        // 不透明 ID 允许大写、下划线、数字与符号组合——与命名空间规则不同。
        XCTAssertNotNil(try SessionID("Session_9-A"))
        XCTAssertNotNil(try OperationID("OP@1"))
    }

    func testOpaqueIDRejectsWhitespaceControlAndUnicode() {
        assertOpaqueRejected("session a")
        assertOpaqueRejected("session\ta")
        assertOpaqueRejected("session\na")
        assertOpaqueRejected("会话-a")
        assertOpaqueRejected("session-a．")
        assertOpaqueRejected("op/1")
        assertOpaqueRejected("op\\1")
        assertOpaqueRejected("")
    }

    func testOpaqueIDAllowsVisibleSymbols() throws {
        XCTAssertNotNil(try RequestID("req#1"))
        XCTAssertNotNil(try OperationID("op+1"))
        XCTAssertNotNil(try LeaseID("l.1"))
    }

    func testOpaqueIDEnforcesByteLimit() {
        let exact = String(repeating: "a", count: 255) + "b"
        XCTAssertEqual(exact.utf8.count, 256)
        XCTAssertNotNil(try SessionID(exact))
        let over = exact + "c"
        XCTAssertEqual(over.utf8.count, 257)
        assertOpaqueRejected(over, expected: .tooLong(maximumBytes: 256))
    }

    // MARK: 两类格式校验互不相同

    func testNamespaceAndOpaqueValidationsDiffer() {
        // 大写：不透明合法，命名空间非法。
        XCTAssertNotNil(try? SessionID("Session-A"))
        XCTAssertNil(try? PluginID("Session-A"))
        // 下划线：不透明合法，命名空间非法。
        XCTAssertNotNil(try? GenerationID("gen_a"))
        XCTAssertNil(try? CommandID("gen_a"))
        // 点号与分段：命名空间要求分段合法（无空段）；不透明只要求
        // 可见 ASCII——同一字符串的通过条件完全不同。
        XCTAssertNotNil(try? PluginID("com.example.text-tools"))
        XCTAssertNotNil(try? SessionID("com.example.text-tools"))
        XCTAssertNotNil(try? PluginID("0com"))
        // 超长：命名空间 128 字节上限，不透明 256 字节上限——同一
        // 输入在两类规则下的字节边界不同。
        let at129 = String(repeating: "a", count: 129)
        XCTAssertNil(try? PluginID(at129))
        XCTAssertNotNil(try? SessionID(at129))
        let at257 = String(repeating: "a", count: 257)
        XCTAssertNil(try? SessionID(at257))
        // 空串、非 ASCII、空白与路径分隔符两类都拒绝。
        XCTAssertNil(try? PluginID(""))
        XCTAssertNil(try? SessionID(""))
        XCTAssertNil(try? PluginID("com.EXAMPLE"))
        XCTAssertNil(try? SessionID("会话"))
        XCTAssertNil(try? PluginID("a b"))
        XCTAssertNil(try? SessionID("a b"))
        XCTAssertNil(try? PluginID("a/b"))
        XCTAssertNil(try? SessionID("a/b"))
    }

    func testCrossTypeIDsAreDistinctAndNotInterchangeable() throws {
        // 同一字符串在不同角色下是不同类型，编译期即不可混用。
        let session = try SessionID("session-a")
        let operation = try OperationID("session-a")
        XCTAssertNotEqual(
            String(describing: type(of: session)),
            String(describing: type(of: operation))
        )
        // 各类型保留自身 rawValue，编码不串角色。
        let stream = try StreamID("stream-1")
        let data = try JSONEncoder().encode(stream)
        let decoded = try JSONDecoder().decode(OperationID.self, from: data)
        XCTAssertEqual(decoded.rawValue, "stream-1")
        XCTAssertNotEqual(
            String(describing: type(of: decoded)),
            String(describing: type(of: stream))
        )
    }

    // MARK: Codable 往返与解码拒绝

    func testIDCodableRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let plugin = try PluginID("com.example.text-tools")
        XCTAssertEqual(try decoder.decode(PluginID.self, from: encoder.encode(plugin)), plugin)

        let session = try SessionID("session-a")
        XCTAssertEqual(try decoder.decode(SessionID.self, from: encoder.encode(session)), session)

        let generation = try GenerationID("gen-a")
        XCTAssertEqual(
            try decoder.decode(GenerationID.self, from: encoder.encode(generation)),
            generation
        )
    }

    func testIDDecodingRejectsInvalidJSONStrings() {
        // 手工构造的 JSON 字符串必须经同一校验，非法即解码失败。
        assertDecodeRejected(PluginID.self, raw: "\"Com.example\"")
        assertDecodeRejected(PluginID.self, raw: "\"com..example\"")
        assertDecodeRejected(PluginID.self, raw: "\"com/example\"")
        assertDecodeRejected(SessionID.self, raw: "\"会话 a\"")
        assertDecodeRejected(OperationID.self, raw: "\"\"")
        assertDecodeRejected(RequestID.self, raw: "\"h 1\"")
        // 长度超限的解码同样被拒。
        let over = "\"" + String(repeating: "a", count: 129) + "\""
        assertDecodeRejected(PluginID.self, raw: over)
    }

    // MARK: Result 构造入口

    func testValidatingFactoryReturnsFailureWithReason() {
        let result = PluginID.validating("com..example")
        guard case .failure(let error) = result else {
            return XCTFail("空段命名应构造失败")
        }
        XCTAssertEqual(error, .emptySegment)
        guard case .success(let valid) = PluginID.validating("com.example") else {
            return XCTFail("合法命名应构造成功")
        }
        XCTAssertEqual(valid.rawValue, "com.example")
    }

    // MARK: 辅助断言

    private func assertNamespacedRejected(
        _ raw: String, expected: IdentifierValidationError? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try PluginID(raw)
            XCTFail("命名空间 ID「\(raw)」应被拒绝", file: file, line: line)
        } catch let error as IdentifierValidationError {
            if let expected { XCTAssertEqual(error, expected, file: file, line: line) }
        } catch {
            XCTFail("意外错误类型：\(error)", file: file, line: line)
        }
    }

    private func assertOpaqueRejected(
        _ raw: String, expected: IdentifierValidationError? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try SessionID(raw)
            XCTFail("不透明 ID「\(raw)」应被拒绝", file: file, line: line)
        } catch let error as IdentifierValidationError {
            if let expected { XCTAssertEqual(error, expected, file: file, line: line) }
        } catch {
            XCTFail("意外错误类型：\(error)", file: file, line: line)
        }
    }

    private func assertDecodeRejected<ID: Codable>(
        _ type: ID.Type, raw: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let data = Data(raw.utf8)
        do {
            _ = try JSONDecoder().decode(ID.self, from: data)
            XCTFail("解码「\(raw)」应被拒绝", file: file, line: line)
        } catch {
            // 期望失败；SwiftLint 风格要求 catch 分支非空，此断言即内容。
            XCTAssertTrue(error is DecodingError, file: file, line: line)
        }
    }
}
