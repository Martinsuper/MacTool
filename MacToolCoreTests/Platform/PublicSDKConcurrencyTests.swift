//
// PublicSDKConcurrencyTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T06 并发边界测试（Sendable 与 @MainActor 受 Swift 编译器检查）：
// - 公开值类型（CommandDefinition / OperationContext / CallOptions /
//   PluginError / ProgressEvent / 身份值类型）跨隔离域传递；
// - CommandHandler / ServiceProvider 在后台任务执行；
// - @MainActor 协议（PluginModule / PluginRegistrar）的注册边界；
// - 跨代次/跨域的迟到结果不污染终态（以调用句柄替身演示语义）。
//

import CoreTypes
import Foundation
import PluginSDK
import XCTest

@MainActor
final class PublicSDKConcurrencyTests: XCTestCase {
    // MARK: 值类型跨并发域传递

    func testPublicValueTypesCrossConcurrencyDomains() async throws {
        let module = try TextToolsModule()
        let definition = module.commandDefinition
        let options = try CallOptions(
            requestedTotalBudgetMs: ProtocolDeadlines.commandMs,
            sessionConcurrencyKey: "session-a"
        )
        let error = PluginError.quotaExceeded("配额超限")
        let progress = try ProgressEvent(fraction: 0.25, message: "整理中")
        let identities = try SDKFixture.identities()
        let context = try OperationContextFixture.makeContext(
            identities: identities,
            events: EventsDouble(),
            capabilities: CapabilityDouble(outcome: .success(.null)),
            resources: ResourcesDouble()
        )

        // 全部公开值类型可安全传入脱离 MainActor 的任务。
        let detached = Task.detached(priority: .userInitiated) { () -> String in
            _ = definition.id.rawValue
            _ = definition.effect
            _ = options.requestedTotalBudgetMs
            _ = error.code
            _ = progress.fraction
            let operation = context.identity.operationID.rawValue
            try context.checkCancellation()
            return operation
        }
        let operationID = try await detached.value
        XCTAssertEqual(operationID, "op-1")
    }

    func testHandlerExecutesOnBackgroundTaskWithInjectedContext() async throws {
        let handler = NormalizeCommandHandler()
        let context = try OperationContextFixture.makeContext()
        let input = NormalizeInput(text: " a  b \n", collapseSpaces: true)

        let detached = Task.detached(priority: .userInitiated) { () -> NormalizeOutput in
            try await handler.execute(input, context: context)
        }
        let output = try await detached.value
        XCTAssertEqual(output.text, "a b\n")
        XCTAssertTrue(output.changed)
    }

    func testProviderResultDeliveredThroughOperationCallHandle() async throws {
        let clients = ServiceClientsDouble(
            cannedResultJSON: .object([
                "codePointCount": .number(.int(4)),
                "lineCount": .number(.int(2))
            ])
        )
        let module = try TextToolsModule()
        let selection = try ServiceSelection(
            providerID: ProviderID("com.example.provider.text-stats"),
            configurationID: "account-a"
        )
        let client = try await clients.client(for: selection, definition: module.serviceDefinition)
        let options = try CallOptions(requestedTotalBudgetMs: ProtocolDeadlines.serviceMs)

        // start 后台执行；句柄在任何隔离域等待唯一终态。
        let call = try await client.start(TextStatsInput(text: "你好\n🙂"), options: options)
        let output = try await call.result()
        XCTAssertEqual(output, TextStatsOutput(codePointCount: 4, lineCount: 2))
    }

    // MARK: @MainActor 注册边界

    func testRegistrationRunsOnMainActorAndStaysTypeChecked() async throws {
        let module = try TextToolsModule()
        let registrar = RegistrarDouble()
        // MainActor.run 显式声明注册的隔离域。
        try await MainActor.run {
            try module.register(in: registrar)
        }
        XCTAssertEqual(registrar.commands.count, 1)
        XCTAssertEqual(registrar.services.count, 1)
    }

    // MARK: 调用句柄语义

    func testOperationCallResultIsTerminalOnlyOnce() async throws {
        let call = OperationCallDouble(outcome: Result<NormalizeOutput, PluginError>.success(
            NormalizeOutput(text: "a b", changed: true)
        ))
        let first = try await call.result()
        let second = try await call.result()
        XCTAssertEqual(first, second, "同一终态可重复读取，不产生第二次提交")
    }

    func testOperationCallCancelAckIsNotTerminal() async throws {
        let call = OperationCallDouble(outcome: Result<NormalizeOutput, PluginError>.failure(
            PluginError.cancelled("操作已被取消")
        ))
        let ack = try await call.cancel()
        XCTAssertEqual(ack, .accepted, "取消确认不代表终态")
        do {
            _ = try await call.result()
            XCTFail("取消后的终态由 result() 裁决")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled)
        }
        let cancelCount = await call.cancelCalls
        XCTAssertEqual(cancelCount, 1)
    }

    // MARK: 上下文预算边界

    func testOperationContextBudgetIsReadOnlyAndValidated() throws {
        XCTAssertThrowsError(
            try OperationContextFixture.makeContext(remainingBudgetMs: -1)
        ) { error in
            guard let pluginError = error as? PluginError else {
                return XCTFail("应抛 PluginError，实际 \(error)")
            }
            XCTAssertEqual(pluginError.kind, .quotaExceeded)
        }
        XCTAssertThrowsError(
            try OperationContextFixture.makeContext(
                remainingBudgetMs: ProtocolDeadlines.maxTotalBudgetMs + 1
            )
        )
        // 边界值：宿主总预算上限 1 小时合法。
        XCTAssertNoThrow(
            try OperationContextFixture.makeContext(
                remainingBudgetMs: ProtocolDeadlines.maxTotalBudgetMs
            )
        )
    }

    func testServiceSelectionValidation() throws {
        XCTAssertNoThrow(
            try ServiceSelection(
                providerID: ProviderID("com.example.provider.text-stats"),
                configurationID: "account-a"
            )
        )
        XCTAssertThrowsError(
            try ServiceSelection(
                providerID: ProviderID("com.example.provider.text-stats"),
                configurationID: ""
            )
        )
        XCTAssertThrowsError(
            try ServiceSelection(
                providerID: ProviderID("com.example.provider.text-stats"),
                configurationID: String(repeating: "a", count: 129)
            )
        )
        XCTAssertThrowsError(try ProviderID("Not_Namespaced"))
    }
}
