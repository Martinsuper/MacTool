//
// ProtocolSchemaQuotaTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T05 额度常量与机器可读 Schema 测试（docs/plugin-sdk-protocol.md
// 第 6、10、11、13 节）：
// - ProtocolQuotas / ProtocolDeadlines 冻结值；
// - NegotiationLimits 协商取较小值；
// - 每个方法的 params/result Schema 查表；控制消息容忍未知字段、
//   业务消息拒绝未知字段；通知无结果 schema；
// - 未知方法名在 ProtocolMethod 目录中不存在。
//

import CoreTypes
import PluginSDK
import XCTest

final class ProtocolSchemaQuotaTests: XCTestCase {
    // MARK: 额度常量

    func testQuotaConstantsMatchFrozenSpec() {
        XCTAssertEqual(ProtocolQuotas.maxHeaderBytes, 8192)
        XCTAssertEqual(ProtocolQuotas.maxFrameBytes, 1_048_576)
        XCTAssertEqual(ProtocolQuotas.maxChunkBytes, 262_144)
        XCTAssertEqual(ProtocolQuotas.maxStreamChunkBytes, 32_768)
        XCTAssertEqual(ProtocolQuotas.maxResourceReadsInFlight, 4)
        XCTAssertEqual(ProtocolQuotas.maxResourceWritesInFlight, 1)
        XCTAssertEqual(ProtocolQuotas.maxRequestsInFlightPerDirection, 32)
        XCTAssertEqual(ProtocolQuotas.reservedControlSlots, 4)
        XCTAssertEqual(ProtocolQuotas.maxProgressPerSecond, 20)
        XCTAssertEqual(ProtocolQuotas.progressMessageMaxCodePoints, 256)
        XCTAssertEqual(ProtocolQuotas.maxUnackedStreamChunksPerStream, 1)
    }

    func testDeadlineDefaultsMatchFrozenSpec() {
        XCTAssertEqual(ProtocolDeadlines.initializeMs, 5_000)
        XCTAssertEqual(ProtocolDeadlines.activateMs, 10_000)
        XCTAssertEqual(ProtocolDeadlines.deactivateMs, 5_000)
        XCTAssertEqual(ProtocolDeadlines.healthMs, 2_000)
        XCTAssertEqual(ProtocolDeadlines.commandMs, 30_000)
        XCTAssertEqual(ProtocolDeadlines.serviceMs, 60_000)
        XCTAssertEqual(ProtocolDeadlines.maxTotalBudgetMs, 3_600_000)
    }

    // MARK: 协商额度

    func testNegotiationLimitsTakeSmallerValues() throws {
        let host = try NegotiationLimits(
            maxFrameBytes: 1_048_576, maxChunkBytes: 262_144,
            maxResourceReadsInFlight: 4, maxRequestsInFlight: 32
        )
        let plugin = try NegotiationLimits(
            maxFrameBytes: 262_144, maxChunkBytes: 131_072,
            maxResourceReadsInFlight: 2, maxRequestsInFlight: 64
        )
        let negotiated = host.negotiated(with: plugin)
        XCTAssertEqual(negotiated.maxFrameBytes, 262_144)
        XCTAssertEqual(negotiated.maxChunkBytes, 131_072)
        XCTAssertEqual(negotiated.maxResourceReadsInFlight, 2)
        XCTAssertEqual(negotiated.maxRequestsInFlight, 32)
        // 后续协商不得扩大：与更大值协商结果不变。
        XCTAssertEqual(
            negotiated.negotiated(with: host).maxFrameBytes, negotiated.maxFrameBytes
        )
    }

    func testNegotiationLimitsRejectNonPositive() {
        XCTAssertThrowsError(
            try NegotiationLimits(
                maxFrameBytes: 0, maxChunkBytes: 1,
                maxResourceReadsInFlight: 1, maxRequestsInFlight: 1
            )
        )
    }

    func testNegotiationLimitsRoundTrip() throws {
        let json = try StrictJSON.parse(
            #"{"maxFrameBytes":1048576,"maxChunkBytes":262144,"maxResourceReadsInFlight":4,"maxRequestsInFlight":32}"#
        )
        let limits = try NegotiationLimits(json: json, path: .root)
        XCTAssertEqual(limits, .defaults)
        let reparsed = try StrictJSON.parse(StrictJSON.encode(limits.jsonRepresentation))
        XCTAssertEqual(reparsed, json)
    }

    // MARK: Schema 注册表

    func testEveryMethodHasParamsSchema() throws {
        for method in ProtocolMethod.allCases {
            let schema = try ProtocolSchemas.paramsSchema(for: method)
            XCTAssertNotNil(schema, method.rawValue)
            // 参数 schema 必须要求对象形态。
            XCTAssertTrue(
                schema.types.contains(.object),
                "\(method.rawValue) params 必须要求 object"
            )
        }
    }

    func testResultSchemaPresence() throws {
        for method in ProtocolMethod.allCases where !method.isNotification {
            let schema = try ProtocolSchemas.resultSchema(for: method)
            XCTAssertNotNil(schema, method.rawValue)
        }
        // 通知没有结果 schema。
        XCTAssertNil(try ProtocolSchemas.resultSchema(for: .taskProgress))
        // 统一查表入口与分部位入口一致。
        XCTAssertEqual(
            try ProtocolSchemas.schema(for: .taskProgress, part: .result),
            nil
        )
        XCTAssertNotNil(try ProtocolSchemas.schema(for: .taskProgress, part: .params))
    }

    func testMethodDirectoryMetadata() {
        XCTAssertEqual(ProtocolMethod.allCases.count, 18)
        XCTAssertEqual(ProtocolMethod.taskProgress.direction, .pluginToHost)
        XCTAssertEqual(ProtocolMethod.taskProgress.isNotification, true)
        XCTAssertEqual(ProtocolMethod.pluginInitialize.direction, .hostToPlugin)
        XCTAssertEqual(ProtocolMethod.capabilityRequest.direction, .pluginToHost)
        XCTAssertEqual(ProtocolMethod.commandExecute.category, .business)
        XCTAssertEqual(ProtocolMethod.taskCancel.category, .control)
        XCTAssertEqual(ProtocolMethod.resourceWrite.category, .business)
        // 未知方法名不存在于目录。
        XCTAssertNil(ProtocolMethod(rawValue: "plugin.unknown"))
        XCTAssertNil(ProtocolMethod(rawValue: "rpc.ping"))
    }

    // MARK: 控制/业务消息未知字段策略

    func testControlMessagesTolerateUnknownFields() throws {
        // plugin.initialize（控制）：新增可选字段容忍。
        let initializeParams = try StrictJSON.parse(
            ProtocolFixtures.replacing(
                ProtocolFixtures.initializeParamsJSON,
                #""limits":"#,
                #""x-new-optional":true,"limits":"#
            )
        )
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(
                method: .pluginInitialize, params: initializeParams
            )
        )
        // plugin.health 结果（控制）：同样容忍。
        let healthResult = try StrictJSON.parse(
            ProtocolFixtures.replacing(
                ProtocolFixtures.healthResultJSON,
                "}",
                #","x-metrics":{"cpu":1}}"#
            )
        )
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateResult(
                method: .pluginHealth, result: healthResult
            )
        )
    }

    func testBusinessMessagesRejectUnknownFields() throws {
        // service.invoke（业务）：未知字段拒绝。
        let params = try StrictJSON.parse(
            ProtocolFixtures.replacing(
                ProtocolFixtures.serviceInvokeParamsJSON,
                #""input":{"#,
                #""x-unknown":1,"input":{"#
            )
        )
        XCTAssertThrowsError(
            try ProtocolMessageValidator.validateParams(
                method: .serviceInvoke, params: params
            )
        )
        // settings.update（业务）：结果未知字段拒绝。
        let result = try StrictJSON.parse(#"{"revision":4,"x-extra":true}"#)
        XCTAssertThrowsError(
            try ProtocolMessageValidator.validateResult(
                method: .settingsUpdate, result: result
            )
        )
    }

    // MARK: Schema 拒绝类型错误

    func testSchemaRejectsTypeErrors() throws {
        // task.progress 的 fraction 不是数字。
        let progress = try StrictJSON.parse(
            ProtocolFixtures.replacing(
                ProtocolFixtures.taskProgressParamsJSON, "0.5", #""high""#
            )
        )
        XCTAssertThrowsError(
            try ProtocolMessageValidator.validateParams(method: .taskProgress, params: progress)
        )
        // command.execute 的 remainingBudgetMs 不是整数。
        let command = try StrictJSON.parse(
            ProtocolFixtures.replacing(
                ProtocolFixtures.commandExecuteParamsJSON,
                "30000",
                #""30000""#
            )
        )
        do {
            try ProtocolMessageValidator.validateParams(method: .commandExecute, params: command)
            XCTFail("context 类型错误应被拒绝")
        } catch let error as ProtocolSchemaError {
            XCTAssertEqual(error.method, .commandExecute)
            XCTAssertEqual(error.part, .params)
            XCTAssertFalse(error.failures.isEmpty)
        }
    }

    func testSchemaFractionBounds() throws {
        // fraction 超界在 schema 层拒绝（含 min/max）。
        let progress = try StrictJSON.parse(
            ProtocolFixtures.replacing(
                ProtocolFixtures.taskProgressParamsJSON, "0.5", "1.5"
            )
        )
        do {
            try ProtocolMessageValidator.validateParams(method: .taskProgress, params: progress)
            XCTFail("fraction 越界应被拒绝")
        } catch let error as ProtocolSchemaError {
            XCTAssertTrue(error.failures.contains { failure in
                if case .aboveMaximum = failure.reason { return true }
                return false
            })
        }
    }

    // MARK: 通知形态与错误结果

    func testProgressCannotHaveResult() throws {
        let result = try StrictJSON.parse(#"{"operationID":"op-1"}"#)
        XCTAssertThrowsError(
            try ProtocolMessageValidator.validateResult(method: .taskProgress, result: result)
        )
    }

    func testValidateParamsRequiresObject() throws {
        let notObject = try StrictJSON.parse("[]")
        XCTAssertThrowsError(
            try ProtocolMessageValidator.validateParams(
                method: .pluginHealth, params: notObject
            )
        )
    }

    // MARK: 逐字示例走完整校验链

    func testVerbatimExamplesPassFullValidationChain() throws {
        // 第 7 节初始化请求/响应。
        let initRequest = try StrictJSON.parse(ProtocolFixtures.initializeRequestJSON)
        let initParams = try XCTUnwrap(initRequest["params"])
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(
                method: .pluginInitialize, params: initParams
            )
        )
        let initResponse = try StrictJSON.parse(ProtocolFixtures.initializeResponseJSON)
        let initResult = try XCTUnwrap(initResponse["result"])
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateResult(
                method: .pluginInitialize, result: initResult
            )
        )
        // 第 8 节命令请求/响应。
        let commandRequest = try StrictJSON.parse(ProtocolFixtures.commandExecuteRequestJSON)
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(
                method: .commandExecute, params: try XCTUnwrap(commandRequest["params"])
            )
        )
        let commandResponse = try StrictJSON.parse(ProtocolFixtures.commandExecuteResponseJSON)
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateResult(
                method: .commandExecute, result: try XCTUnwrap(commandResponse["result"])
            )
        )
        // 第 10 节流式追加请求。
        let streamRequest = try StrictJSON.parse(ProtocolFixtures.streamAppendRequestJSON)
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(
                method: .streamAppend, params: try XCTUnwrap(streamRequest["params"])
            )
        )
        // 第 12 节错误响应：解析 + code 三层区分。
        let errorResponse = try StrictJSON.parse(
            ProtocolFixtures.permissionDeniedErrorResponseJSON
        )
        let errorObject = try XCTUnwrap(errorResponse["error"])
        let rpcError = try JSONRPCError(json: errorObject, path: .root.appending(key: "error"))
        XCTAssertEqual(rpcError.code, .platform(.permissionDenied))
    }

    func testProgressMessageOnlyAccepted() throws {
        // 未知总量时省略 fraction：仅 message 合法。
        let value = try StrictJSON.parse(ProtocolFixtures.taskProgressMessageOnlyJSON)
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(method: .taskProgress, params: value)
        )
        let dto = try TaskProgressParams(json: value, path: .root)
        XCTAssertNil(dto.fraction)
        XCTAssertEqual(dto.message, "准备中")
    }
}
