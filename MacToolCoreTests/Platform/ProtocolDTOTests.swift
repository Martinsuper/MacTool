//
// ProtocolDTOTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T05 生命周期/调用/控制方法 DTO 测试（docs/plugin-sdk-protocol.md
// 第 7、8.1、9、10 节）：
// - 每个方法/通知：正例解码 → DTO 往返编码一致 → Schema 校验通过；
// - 负例：缺必需字段、类型错误、ID 非法、范围越界、进度两字段全缺
//   或超 256 码点、流块超 32 KiB UTF-8 或 seq ≤ 0 等；
// - 控制消息容忍未知字段，业务消息拒绝未知字段（第 2.1、14 节）。
//

import CoreTypes
import PluginSDK
import XCTest

final class ProtocolDTOTests: XCTestCase {
    // MARK: 辅助

    /// 正例：schema 校验 → 强类型解码 → 往返一致。
    private func assertPositiveRoundTrip(
        method: ProtocolMethod, params: String, result: String? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let paramsValue = try! StrictJSON.parse(params)
        do {
            try ProtocolMessageValidator.validateParams(method: method, params: paramsValue)
        } catch {
            XCTFail("\(method.rawValue) 正例参数被拒绝：\(error)", file: file, line: line)
            return
        }
        // 往返：DTO 表示重新解析后与原 JSONValue 相等。
        do {
            let decoded = try Self.decodeParamsForRoundTrip(method: method, value: paramsValue)
            let reparsed = try StrictJSON.parse(StrictJSON.encode(decoded))
            XCTAssertEqual(reparsed, paramsValue, "params 往返不一致", file: file, line: line)
        } catch {
            XCTFail("params 往返失败：\(error)", file: file, line: line)
        }
        guard let result else { return }
        let resultValue = try! StrictJSON.parse(result)
        do {
            try ProtocolMessageValidator.validateResult(method: method, result: resultValue)
            let decoded = try Self.decodeResultForRoundTrip(method: method, value: resultValue)
            let reparsed = try StrictJSON.parse(StrictJSON.encode(decoded))
            XCTAssertEqual(reparsed, resultValue, "result 往返不一致", file: file, line: line)
        } catch {
            XCTFail("\(method.rawValue) 正例结果被拒绝：\(error)", file: file, line: line)
        }
    }

    private static func decodeParamsForRoundTrip(method: ProtocolMethod, value: JSONValue) throws -> JSONValue {
        switch method {
        case .pluginInitialize: return try InitializeParams(json: value, path: .root).jsonRepresentation
        case .pluginActivate: return try ActivateParams(json: value, path: .root).jsonRepresentation
        case .pluginDeactivate: return try DeactivateParams(json: value, path: .root).jsonRepresentation
        case .pluginHealth: return try HealthParams(json: value, path: .root).jsonRepresentation
        case .commandExecute: return try CommandExecuteParams(json: value, path: .root).jsonRepresentation
        case .serviceInvoke: return try ServiceInvokeParams(json: value, path: .root).jsonRepresentation
        case .capabilityRequest: return try CapabilityRequestParams(json: value, path: .root).jsonRepresentation
        case .taskCancel: return try TaskCancelParams(json: value, path: .root).jsonRepresentation
        case .taskProgress: return try TaskProgressParams(json: value, path: .root).jsonRepresentation
        case .streamAppend: return try StreamAppendParams(json: value, path: .root).jsonRepresentation
        case .resourceCreate: return try ResourceCreateParams(json: value, path: .root).jsonRepresentation
        case .resourceRead: return try ResourceReadParams(json: value, path: .root).jsonRepresentation
        case .resourceWrite: return try ResourceWriteParams(json: value, path: .root).jsonRepresentation
        case .resourceSeal: return try ResourceSealParams(json: value, path: .root).jsonRepresentation
        case .resourceRetain: return try ResourceRetainParams(json: value, path: .root).jsonRepresentation
        case .resourceRelease: return try ResourceReleaseParams(json: value, path: .root).jsonRepresentation
        case .settingsSnapshot: return try SettingsSnapshotParams(json: value, path: .root).jsonRepresentation
        case .settingsUpdate: return try SettingsUpdateParams(json: value, path: .root).jsonRepresentation
        }
    }

    private static func decodeResultForRoundTrip(method: ProtocolMethod, value: JSONValue) throws -> JSONValue {
        switch method {
        case .pluginInitialize: return try InitializeResult(json: value, path: .root).jsonRepresentation
        case .pluginActivate: return try ActivateResult(json: value, path: .root).jsonRepresentation
        case .pluginDeactivate: return try DeactivateResult(json: value, path: .root).jsonRepresentation
        case .pluginHealth: return try HealthResult(json: value, path: .root).jsonRepresentation
        case .commandExecute, .serviceInvoke: return try InvocationResult(json: value, path: .root).jsonRepresentation
        case .capabilityRequest: return try CapabilityRequestResult(json: value, path: .root).jsonRepresentation
        case .taskCancel: return try TaskCancelResult(json: value, path: .root).jsonRepresentation
        case .taskProgress: throw ProtocolDecodeError(path: .root, message: "通知没有结果")
        case .streamAppend: return try StreamAppendResult(json: value, path: .root).jsonRepresentation
        case .resourceCreate: return try ResourceCreateResult(json: value, path: .root).jsonRepresentation
        case .resourceRead: return try ResourceReadResult(json: value, path: .root).jsonRepresentation
        case .resourceWrite: return try ResourceWriteResult(json: value, path: .root).jsonRepresentation
        case .resourceSeal: return try ResourceSealResult(json: value, path: .root).jsonRepresentation
        case .resourceRetain: return try ResourceRetainResult(json: value, path: .root).jsonRepresentation
        case .resourceRelease: return try ResourceReleaseResult(json: value, path: .root).jsonRepresentation
        case .settingsSnapshot: return try SettingsSnapshotResult(json: value, path: .root).jsonRepresentation
        case .settingsUpdate: return try SettingsUpdateResult(json: value, path: .root).jsonRepresentation
        }
    }

    /// 负例：解码或 schema 校验必须拒绝。
    private func assertRejected(
        method: ProtocolMethod, params json: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let value = try? StrictJSON.parse(json) else {
            return // StrictJSON 词法层已拒绝，同样视为负例通过。
        }
        do {
            try ProtocolMessageValidator.validateParams(method: method, params: value)
            XCTFail("\(method.rawValue) 应拒绝：\(json)", file: file, line: line)
        } catch {
            // 拒绝即通过。
        }
    }

    private func assertResultRejected(
        method: ProtocolMethod, result json: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let value = try? StrictJSON.parse(json) else {
            return // StrictJSON 词法层已拒绝，同样视为负例通过。
        }
        do {
            try ProtocolMessageValidator.validateResult(method: method, result: value)
            XCTFail("\(method.rawValue) result 应拒绝：\(json)", file: file, line: line)
        } catch {
            // 拒绝即通过。
        }
    }

    private let context = ProtocolFixtures.contextJSON

    // MARK: 全量正例矩阵

    func testAllMethodsHavePositiveFixturesAndRoundTrip() throws {
        for method in ProtocolMethod.allCases {
            let params = try XCTUnwrap(
                ProtocolFixtures.positiveParams[method.rawValue]
            )
            assertPositiveRoundTrip(
                method: method, params: params,
                result: ProtocolFixtures.positiveResults[method.rawValue]
            )
        }
    }

    // MARK: plugin.initialize

    func testInitializeNegatives() {
        let base = ProtocolFixtures.positiveParams["plugin.initialize"]!
        assertRejected(method: .pluginInitialize, params: ProtocolFixtures.replacing(base, #""pluginID":"com.example.text-tools","#, #""pluginID":"Bad_Plugin","#))
        assertRejected(method: .pluginInitialize, params: ProtocolFixtures.replacing(base, #""protocolVersions":[1],"#, #""protocolVersions":[],"#))
        assertRejected(method: .pluginInitialize, params: ProtocolFixtures.replacing(base, #""hostAPI":"1.0.0","#, #""hostAPI":"1.0","#))
        assertRejected(method: .pluginInitialize, params: ProtocolFixtures.replacing(base, #""limits":{"#, #""limits2":{"#))
        assertRejected(method: .pluginInitialize, params: ProtocolFixtures.replacing(base, "1048576", "0"))
    }

    // MARK: plugin.activate / deactivate / health

    func testActivateDeactivateHealthNegatives() {
        assertRejected(method: .pluginActivate, params: #"{"sessionID":"s","generation":"g"}"#)
        assertRejected(
            method: .pluginActivate,
            params: #"{"sessionID":"s","generation":"g","grantedCapabilities":{}}"#
        )
        assertRejected(
            method: .pluginDeactivate,
            params: #"{"sessionID":"s","generation":"g","reason":"mystery"}"#
        )
        assertRejected(
            method: .pluginDeactivate,
            params: #"{"sessionID":"s","generation":"g"}"#
        ) // 缺 reason
        assertRejected(method: .pluginHealth, params: #"{"sessionID":""}"#)
        assertResultRejected(method: .pluginDeactivate, result: #"{"generation":"g","released":true,"residuals":[{"kind":"lease","count":0}]}"#)
        assertResultRejected(method: .pluginHealth, result: #"{"state":"broken"}"#)
    }

    func testDeactivateMissingGenerationRejected() {
        assertRejected(
            method: .pluginDeactivate,
            params: #"{"sessionID":"session-a","reason":"idle"}"#
        )
    }

    // MARK: command.execute / service.invoke / capability.request

    func testInvocationNegatives() {
        // 缺 context。
        assertRejected(
            method: .commandExecute,
            params: #"{"commandID":"com.example.t.n","input":{}}"#
        )
        // 命令 ID 大写（命名空间规则）。
        assertRejected(
            method: .commandExecute,
            params: """
                {"context":\(context),"commandID":"com.example.T.normalize","input":{}}
                """
        )
        // 业务消息未知字段拒绝（第 2.1 节）。
        assertRejected(
            method: .commandExecute,
            params: """
                {"context":\(context),"commandID":"com.example.t.n","input":{},"extra":1}
                """
        )
        // 服务：契约版本非法。
        assertRejected(
            method: .serviceInvoke,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.serviceInvokeParamsJSON,
                #""contractVersion":"1.0.0""#,
                #""contractVersion":"1""#
            )
        )
        // 能力：缺 capabilityID。
        assertRejected(
            method: .capabilityRequest,
            params: #"{"context":\#(context),"input":{}}"#
        )
        // 结果：缺 streams（result 表要求）。
        assertResultRejected(
            method: .commandExecute,
            result: #"{"operationID":"op-1","output":{}}"#
        )
    }

    func testInvocationWarningsBounds() {
        let longWarning = String(repeating: "警", count: 257)
        assertResultRejected(
            method: .commandExecute,
            result: """
                {"operationID":"op-1","output":{},"streams":[],\
                "warnings":["\(longWarning)"]}
                """
        )
    }

    // MARK: task.cancel / task.progress

    func testTaskCancelAckValues() {
        for ack in CancellationAck.allCases {
            let value = try! StrictJSON.parse(
                #"{"operationID":"op-1","ack":"\#(ack.rawValue)"}"#
            )
            XCTAssertNoThrow(
                try ProtocolMessageValidator.validateResult(
                    method: .taskCancel, result: value
                )
            )
        }
        assertResultRejected(
            method: .taskCancel, result: #"{"operationID":"op-1","ack":"maybe"}"#
        )
    }

    func testTaskProgressRequiresAtLeastOneProgressField() {
        assertRejected(
            method: .taskProgress,
            params: #"{"context":\#(context)}"#
        )
    }

    func testTaskProgressFractionBounds() {
        assertRejected(
            method: .taskProgress,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.taskProgressParamsJSON, "0.5", "1.5"
            )
        )
        assertRejected(
            method: .taskProgress,
            params: #"{"context":\#(context),"fraction":-0.1,"message":"x"}"#
        )
    }

    func testTaskProgressMessageCodePointLimit() {
        // 256 码点：通过。
        let message256 = String(repeating: "中", count: 256)
        let value = try! StrictJSON.parse(
            #"{"context":\#(context),"message":"\#(message256)"}"#
        )
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(method: .taskProgress, params: value)
        )
        // 257 码点：拒绝（码点计数，不是 UTF-16 单元）。
        let message257 = String(repeating: "中", count: 257)
        assertRejected(
            method: .taskProgress,
            params: #"{"context":\#(context),"message":"\#(message257)"}"#
        )
        // 代理对：两个 UTF-16 单元 = 1 码点，256 个 emoji 应通过。
        let emoji256 = String(repeating: "👍", count: 256)
        let emojiValue = try! StrictJSON.parse(
            #"{"context":\#(context),"message":"\#(emoji256)"}"#
        )
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(method: .taskProgress, params: emojiValue)
        )
    }

    func testTaskProgressUnknownFieldTolerated() {
        // 控制消息：容忍新增可选字段（第 14 节）。
        let value = try! StrictJSON.parse(
            #"{"context":\#(context),"fraction":0.2,"x-new-field":true}"#
        )
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(method: .taskProgress, params: value)
        )
    }

    // MARK: stream.append

    func testStreamAppendTextByteQuota() {
        // 恰好 32 KiB UTF-8：通过。
        let text32KiB = String(repeating: "a", count: 32_768)
        let value = try! StrictJSON.parse(
            #"{"context":\#(context),"streamID":"stream-1","seq":1,"text":"\#(text32KiB)"}"#
        )
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(method: .streamAppend, params: value)
        )
        // 32 KiB + 1 字节：拒绝。
        let textOver = String(repeating: "a", count: 32_769)
        assertRejected(
            method: .streamAppend,
            params: #"{"context":\#(context),"streamID":"stream-1","seq":1,"text":"\#(textOver)"}"#
        )
        // 多字节字符按 UTF-8 字节计：8192 个汉字 = 24576 字节，通过。
        let cjk = String(repeating: "汉", count: 8192)
        let cjkValue = try! StrictJSON.parse(
            #"{"context":\#(context),"streamID":"stream-1","seq":1,"text":"\#(cjk)"}"#
        )
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(method: .streamAppend, params: cjkValue)
        )
        // 8193 个汉字 = 24579... 10923 个汉字 = 32769 字节，拒绝。
        let cjkOver = String(repeating: "汉", count: 10_923)
        assertRejected(
            method: .streamAppend,
            params: #"{"context":\#(context),"streamID":"stream-1","seq":1,"text":"\#(cjkOver)"}"#
        )
    }

    func testStreamAppendSeqBounds() {
        assertRejected(
            method: .streamAppend,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.streamAppendParamsJSON, #""seq":1"#, #""seq":0"#
            )
        )
        assertRejected(
            method: .streamAppend,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.streamAppendParamsJSON, #""seq":1"#, #""seq":-1"#
            )
        )
    }

    func testStreamAppendUnknownFieldRejected() {
        // 业务消息：未知字段拒绝。
        assertRejected(
            method: .streamAppend,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.streamAppendParamsJSON,
                #""text":"你好""#,
                #""text":"你好","extra":1"#
            )
        )
    }

    // MARK: OperationWireContext

    func testContextRemainingBudgetBounds() {
        let params = ProtocolFixtures.commandExecuteParamsJSON
        // 超过宿主总预算上限 1 小时：拒绝（第 13 节）。
        assertRejected(
            method: .commandExecute,
            params: ProtocolFixtures.replacing(params, "30000", "3600001")
        )
        // 负预算：拒绝。
        assertRejected(
            method: .commandExecute,
            params: ProtocolFixtures.replacing(params, "30000", "-1")
        )
        // 预算耗尽（0）仍可执行清理类请求：接受。
        let value = try! StrictJSON.parse(
            ProtocolFixtures.replacing(params, "30000", "0")
        )
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(method: .commandExecute, params: value)
        )
    }

    func testContextIdentifierRolesCannotMix() {
        // 非法 ID（非可见 ASCII、空格）：不透明 ID 格式校验拒绝。
        assertRejected(
            method: .commandExecute,
            params: """
                {"context":{"sessionID":"会话-1","generation":"gen-a",\
                "operationID":"op-1","remainingBudgetMs":100},\
                "commandID":"com.example.t.n","input":{}}
                """
        )
        // operationID 为空：拒绝。
        assertRejected(
            method: .commandExecute,
            params: """
                {"context":{"sessionID":"session-a","generation":"gen-a",\
                "operationID":"","remainingBudgetMs":100},\
                "commandID":"com.example.t.n","input":{}}
                """
        )
    }

    // MARK: Codable 往返抽检

    func testDTOCodableRoundTripSpotCheck() throws {
        let params = try StrictJSON.parse(ProtocolFixtures.commandExecuteRequestJSON)
        guard case .object(let envelope) = params else {
            return XCTFail("信封应为对象")
        }
        let dto = try CommandExecuteParams(
            json: try XCTUnwrap(envelope["params"]), path: .root
        )
        let data = try JSONEncoder().encode(dto)
        let decoded = try JSONDecoder().decode(CommandExecuteParams.self, from: data)
        XCTAssertEqual(decoded, dto)

        let notification = try JSONDecoder().decode(
            TaskProgressParams.self,
            from: try JSONEncoder().encode(
                try TaskProgressParams(
                    json: try StrictJSON.parse(ProtocolFixtures.taskProgressParamsJSON),
                    path: .root
                )
            )
        )
        XCTAssertEqual(notification.fraction ?? 0, 0.5)
    }
}
