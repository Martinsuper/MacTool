//
// JSONRPCEnvelopeTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T05 信封与错误模型测试（docs/plugin-sdk-protocol.md 第 6、12 节）：
// - 请求/通知/响应正例与 StrictJSON 往返；
// - 信封负例：批量请求、缺 jsonrpc、错误版本、数字/空 id、
//   rpc. 保留前缀、params 缺失/数组、result 与 error 同缺同存、
//   请求携带响应字段、重复键；
// - 错误模型：标准/平台/应用三层区分、ErrorData 结构、混用拒绝。
//

import CoreTypes
import PluginSDK
import XCTest

final class JSONRPCEnvelopeTests: XCTestCase {
    // MARK: 辅助

    private func parse(_ text: String) throws -> JSONRPCMessage {
        try JSONRPCMessage.parse(Array(text.utf8))
    }

    private func assertEnvelopeRejected(
        _ text: String, expected: ProtocolEnvelopeError,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try parse(text)
            XCTFail("应当拒绝该信封", file: file, line: line)
        } catch let error as ProtocolEnvelopeError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
        }
    }

    private func assertErrorRejected(
        _ errorJSON: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let response = """
            {"jsonrpc":"2.0","id":"h-1","error":\(errorJSON)}
            """
        do {
            _ = try parse(response)
            XCTFail("应当拒绝该错误对象", file: file, line: line)
        } catch let error as ProtocolDecodeError {
            // 解码失败必须定位在错误对象内部。
            XCTAssertFalse(
                error.path == .root, "失败应有定位路径：\(error)", file: file, line: line
            )
        } catch {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
        }
    }

    // MARK: 正例与往返

    func testVerbatimDocumentExamplesParseAndRoundTrip() throws {
        let examples = [
            ProtocolFixtures.initializeRequestJSON,
            ProtocolFixtures.initializeResponseJSON,
            ProtocolFixtures.commandExecuteRequestJSON,
            ProtocolFixtures.commandExecuteResponseJSON,
            ProtocolFixtures.streamAppendRequestJSON,
            ProtocolFixtures.permissionDeniedErrorResponseJSON
        ]
        for text in examples {
            let message = try parse(text)
            // 逐字示例解析后往返一致（JSONValue 相等语义）。
            let original = try StrictJSON.parse(text)
            let reparsed = try StrictJSON.parse(
                StrictJSON.encode(message.jsonRepresentation)
            )
            XCTAssertEqual(reparsed, original, "往返不一致：\(text.prefix(60))")
        }
    }

    func testMessageClassification() throws {
        guard case .request = try parse(ProtocolFixtures.initializeRequestJSON) else {
            return XCTFail("应识别为请求")
        }
        guard case .notification = try parse(
            ProtocolFixtures.notification(
                method: "task.progress", params: ProtocolFixtures.taskProgressParamsJSON
            )
        ) else {
            return XCTFail("应识别为通知")
        }
        guard case .response = try parse(ProtocolFixtures.initializeResponseJSON) else {
            return XCTFail("应识别为响应")
        }
    }

    func testRequestParamsMustBeObject() throws {
        let message = try parse(
            ProtocolFixtures.request(
                method: "plugin.health", id: "h-2",
                params: ProtocolFixtures.healthParamsJSON
            )
        )
        guard case .request(let request) = message else {
            return XCTFail("应识别为请求")
        }
        XCTAssertEqual(request.id.rawValue, "h-2")
        guard case .object = request.params else {
            return XCTFail("params 必须为对象")
        }
    }

    func testResponseResultNullIsLegal() throws {
        let message = try parse(#"{"jsonrpc":"2.0","id":"h-1","result":null}"#)
        guard case .response(let response) = message else {
            return XCTFail("应识别为响应")
        }
        XCTAssertEqual(response.result, .null)
        XCTAssertNil(response.error)
    }

    func testUnknownEnvelopeFieldsToleratedForForwardCompatibility() throws {
        // 第 14 节：信封层容忍新增可选字段（不改变请求识别）。
        let message = try parse(
            #"{"jsonrpc":"2.0","id":"h-2","method":"plugin.health","params":{"sessionID":"s"},"x-ext":true}"#
        )
        guard case .request = message else {
            return XCTFail("扩展字段不应改变请求识别")
        }
    }

    // MARK: 信封负例

    func testBatchAndShapeRejections() {
        assertEnvelopeRejected("[]", expected: .notAnObject)
        assertEnvelopeRejected("[{},{ }]", expected: .notAnObject)
        assertEnvelopeRejected(#"{"id":"h-1","method":"plugin.health"}"#, expected: .missingJSONRPCField)
        assertEnvelopeRejected(
            #"{"jsonrpc":"1.0","id":"h-1","method":"plugin.health"}"#,
            expected: .unsupportedJSONRPCVersion("1.0")
        )
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","method":"plugin.health"}"#,
            expected: .missingParams
        )
        // 响应缺少 id（有 result 无 id）。
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","result":{}}"#,
            expected: .missingID
        )
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","id":1,"method":"plugin.health"}"#,
            expected: .invalidRequestID
        )
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","id":"","method":"plugin.health"}"#,
            expected: .invalidRequestID
        )
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","id":"h-1","method":"rpc.ping"}"#,
            expected: .reservedMethodPrefix
        )
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","id":"h-1","method":"plugin.health"}"#,
            expected: .missingParams
        )
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","id":"h-1","method":"plugin.health","params":[1]}"#,
            expected: .paramsNotObject
        )
    }

    func testResponseExactlyOneOfResultAndError() {
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","id":"h-1","result":{},"error":{"code":-32603,"message":"x"}}"#,
            expected: .resultAndErrorBothPresent
        )
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","id":"h-1"}"#,
            expected: .resultAndErrorBothMissing
        )
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","id":"h-1","method":"plugin.health","result":{}}"#,
            expected: .methodWithResponseFields
        )
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","method":"plugin.health","id":"h-1"}"#,
            expected: .missingParams
        )
        assertEnvelopeRejected(
            #"{"jsonrpc":"2.0","id":"h-1","method":"rpc.health","result":{}}"#,
            expected: .methodWithResponseFields
        )
    }

    func testDuplicateKeysRejectedByStrictJSON() {
        // 重复 id：StrictJSON 词法层拒绝（错误类型为 StrictJSONError）。
        do {
            _ = try parse(#"{"jsonrpc":"2.0","id":"h-1","id":"h-2","method":"plugin.health"}"#)
            XCTFail("重复键应被拒绝")
        } catch let error as StrictJSONError {
            guard case .duplicateKey = error else {
                return XCTFail("应为 duplicateKey：\(error)")
            }
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
    }

    // MARK: 错误模型

    func testPlatformErrorDataStructureAndRoundTrip() throws {
        let message = try parse(ProtocolFixtures.permissionDeniedErrorResponseJSON)
        guard case .response(let response) = message, let error = response.error else {
            return XCTFail("应识别为错误响应")
        }
        XCTAssertEqual(error.code, .platform(.permissionDenied))
        XCTAssertEqual(error.code.rawValue, 1002)
        let data = try XCTUnwrap(error.errorData)
        XCTAssertEqual(data.kind, .permissionDenied)
        XCTAssertEqual(data.operationID?.rawValue, "op-copy")
        XCTAssertEqual(data.outcome, .none)
        XCTAssertEqual(data.retry, .afterUserAction)
        XCTAssertEqual(data.details?["capability"], .string("clipboard.write"))
    }

    func testApplicationBusinessErrorAccepted() throws {
        let response = """
            {"jsonrpc":"2.0","id":"h-5","error":{"code":2001,"message":"契约失败",
            "data":{"kind":"businessFailure","outcome":"unknown","retry":"never"}}}
            """
        let message = try parse(response)
        guard case .response(let decoded) = message, let error = decoded.error else {
            return XCTFail("应识别为错误响应")
        }
        XCTAssertEqual(error.code, .application(try ApplicationErrorCode(2001)))
    }

    func testStandardErrorWithoutKindDataAccepted() throws {
        let message = try parse(
            #"{"jsonrpc":"2.0","id":"h-1","error":{"code":-32601,"message":"未知方法"}}"#
        )
        guard case .response(let response) = message, let error = response.error else {
            return XCTFail("应识别为错误响应")
        }
        XCTAssertEqual(error.code, .standard(.methodNotFound))
        XCTAssertNil(error.errorData)
    }

    func testStandardErrorMustNotCarryPlatformErrorData() {
        // 标准错误混用平台 ErrorData：明确拒绝。
        assertErrorRejected(
            #"{"code":-32601,"message":"x","data":{"kind":"cancelled","outcome":"none","retry":"never"}}"#
        )
    }

    func testPlatformErrorKindMustMatchReservedCode() {
        // code 1002（permissionDenied）配 kind quotaExceeded：拒绝。
        assertErrorRejected(
            #"{"code":1002,"message":"x","data":{"kind":"quotaExceeded","outcome":"none","retry":"never"}}"#
        )
        // code 1101（revisionConflict）配 kind revisionConflict：合法。
        do {
            _ = try parse(
                #"{"jsonrpc":"2.0","id":"h-1","error":{"code":1101,"message":"版本冲突","data":{"kind":"revisionConflict","outcome":"none","retry":"never"}}}"#
            )
        } catch {
            XCTFail("合法的平台错误被拒绝：\(error)")
        }
    }

    func testApplicationErrorRequiresBusinessFailureKind() {
        assertErrorRejected(
            #"{"code":2001,"message":"x","data":{"kind":"cancelled","outcome":"none","retry":"never"}}"#
        )
    }

    func testPlatformAndApplicationErrorRequireStructuredData() {
        assertErrorRejected(#"{"code":1004,"message":"x"}"#)
        assertErrorRejected(#"{"code":3001,"message":"x"}"#)
    }

    func testIllegalCodesRejected() {
        // 负数但非标准错误码。
        assertErrorRejected(#"{"code":-32000,"message":"x"}"#)
        // 0 与 -1 非标准非平台非应用。
        assertErrorRejected(#"{"code":0,"message":"x"}"#)
        assertErrorRejected(#"{"code":-1,"message":"x"}"#)
    }

    func testErrorCodeClassificationHelper() {
        XCTAssertEqual(
            ProtocolErrorCode(rawValue: -32700), .standard(.parseError)
        )
        XCTAssertEqual(ProtocolErrorCode(rawValue: 1100), .platform(.businessFailure))
        XCTAssertEqual(
            ProtocolErrorCode(rawValue: 5000), .application(try! ApplicationErrorCode(5000))
        )
        XCTAssertNil(ProtocolErrorCode(rawValue: -32000))
        XCTAssertNil(ProtocolErrorCode(rawValue: 0))
    }

    // MARK: Codable 往返

    func testEnvelopeCodableRoundTrip() throws {
        let message = try parse(ProtocolFixtures.initializeRequestJSON)
        let data = try JSONEncoder().encode([message])
        let decoded = try JSONDecoder().decode([JSONRPCMessage].self, from: data)
        XCTAssertEqual(decoded, [message])

        let response = try parse(ProtocolFixtures.permissionDeniedErrorResponseJSON)
        let responseData = try JSONEncoder().encode([response])
        let decodedResponse = try JSONDecoder().decode([JSONRPCMessage].self, from: responseData)
        XCTAssertEqual(decodedResponse, [response])
    }
}
