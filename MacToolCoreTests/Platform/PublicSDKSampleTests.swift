//
// PublicSDKSampleTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T06 独立示例的行为测试（docs/plugin-development.md 第 5、10 节）：
// - 只用公开 SDK 类型与测试替身完成模块注册、命令执行、服务调用、
//   配置优先级、取消与错误处理；
// - 示例模块（PublicSDKSamplePlugin.swift）只导入 PluginSDK 与
//   CoreTypes，不依赖宿主具体类型。
//

import CoreTypes
import Foundation
import PluginSDK
import XCTest

/// 独立示例模块的行为测试；注册在 MainActor 上执行（协议边界）。
@MainActor
final class PublicSDKSampleTests: XCTestCase {
    // MARK: 模块注册

    func testModuleRegistersCommandAndServiceDeclarations() throws {
        let module = try TextToolsModule()
        let registrar = RegistrarDouble()
        try module.register(in: registrar)

        XCTAssertEqual(registrar.commands.count, 1)
        XCTAssertEqual(registrar.services.count, 1)

        let command = registrar.commands[0]
        XCTAssertEqual(command.commandID.rawValue, "com.example.text-tools.normalize")
        XCTAssertEqual(command.effect, .pure)
        XCTAssertNotNil(command.inputSchema.properties?["text"])
        XCTAssertNotNil(command.outputSchema.properties?["changed"])

        let service = registrar.services[0]
        XCTAssertEqual(service.contractID.rawValue, "com.example.contract.text-tools")
        XCTAssertEqual(service.methodID.rawValue, "text-tools.stats")
        XCTAssertEqual(service.contractVersion.description, "1.0.0")
        XCTAssertEqual(service.effect, .pure)
    }

    func testDuplicateRegistrationIsRejectedByRegistrarContract() throws {
        let module = try TextToolsModule()
        let registrar = RegistrarDouble()
        try module.register(in: registrar)
        XCTAssertThrowsError(try module.register(in: registrar)) { error in
            guard let pluginError = error as? PluginError else {
                XCTFail("重复注册应抛 PluginError，实际 \(error)")
                return
            }
            XCTAssertEqual(pluginError.kind, .invalidState)
        }
    }

    // MARK: 命令执行

    func testCommandHandlerUsesExplicitParameterOverSettings() async throws {
        // 显式 collapseSpaces = false 覆盖配置默认值 true。
        let handler = NormalizeCommandHandler()
        let context = try OperationContextFixture.makeContext()
        let output = try await handler.execute(
            NormalizeInput(text: " a  b \r\n\t世界 \n", collapseSpaces: false),
            context: context
        )
        XCTAssertEqual(output.text, "a  b\n世界\n")
        XCTAssertTrue(output.changed)
    }

    func testCommandHandlerFallsBackToSettingsSnapshotDefault() async throws {
        // 显式参数缺省时读取一次配置快照（默认 collapseSpaces = true）。
        let handler = NormalizeCommandHandler()
        let context = try OperationContextFixture.makeContext()
        let output = try await handler.execute(
            NormalizeInput(text: " a  b \n"), context: context
        )
        XCTAssertEqual(output.text, "a b\n")
        XCTAssertTrue(output.changed)
    }

    func testCommandHandlerAlreadyNormalizedTextIsUnchanged() async throws {
        let handler = NormalizeCommandHandler()
        let context = try OperationContextFixture.makeContext()
        let output = try await handler.execute(
            NormalizeInput(text: "你好\n🙂", collapseSpaces: true), context: context
        )
        XCTAssertEqual(output.text, "你好\n🙂")
        XCTAssertFalse(output.changed)
    }

    func testInputOverCodePointLimitThrowsBusinessFailure() async throws {
        let handler = NormalizeCommandHandler()
        let context = try OperationContextFixture.makeContext()
        let oversized = String(repeating: "a", count: NormalizeDomain.maxInputCodePoints + 1)
        do {
            _ = try await handler.execute(NormalizeInput(text: oversized), context: context)
            XCTFail("超限输入应抛业务失败")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .businessFailure)
            XCTAssertEqual(error.retry, .never)
            XCTAssertEqual(error.operationID?.rawValue, "op-1")
        }
    }

    func testCancelledContextThrowsCancelledAndHandlerNeverReturnsSuccess() async throws {
        let handler = NormalizeCommandHandler()
        let context = try OperationContextFixture.makeContext(isCancelled: true)
        do {
            _ = try await handler.execute(NormalizeInput(text: " a "), context: context)
            XCTFail("已取消的操作不应返回成功")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled)
            XCTAssertEqual(error.outcome, .none)
            XCTAssertEqual(error.isOutcomeUnknown, false)
        }
    }

    // MARK: 服务调用

    func testServiceProviderInvokeReturnsTypedResult() async throws {
        let provider = TextStatsProvider()
        let context = try OperationContextFixture.makeContext()
        let output = try await provider.invoke(
            TextStatsInput(text: "你好\n🙂"), context: context
        )
        XCTAssertEqual(output.codePointCount, 4)
        XCTAssertEqual(output.lineCount, 2)
    }

    // MARK: 服务依赖解析与类型化调用

    func testServiceClientsResolveTypedClientAndCallSucceeds() async throws {
        let clients = ServiceClientsDouble(
            cannedResultJSON: .object([
                "codePointCount": .number(.int(4)),
                "lineCount": .number(.int(2))
            ])
        )
        let module = try TextToolsModule()
        let selection = try ServiceSelection(
            providerID: ProviderID("com.example.provider.text-stats"),
            configurationID: "account-a",
            requiredCapabilities: []
        )
        let client = try await clients.client(for: selection, definition: module.serviceDefinition)
        let options = try CallOptions(requestedTotalBudgetMs: ProtocolDeadlines.serviceMs)
        let call = try await client.start(TextStatsInput(text: "你好\n🙂"), options: options)
        let output = try await call.result()
        XCTAssertEqual(output, TextStatsOutput(codePointCount: 4, lineCount: 2))
        let selectionEcho = await clients.lastSelection
        let contractEcho = await clients.lastContractID
        XCTAssertEqual(selectionEcho?.configurationID, "account-a")
        XCTAssertEqual(contractEcho?.rawValue, "com.example.contract.text-tools")
    }

    func testServiceDependencyFailureSurfacesAsDependencyUnavailable() async throws {
        let clients = ServiceClientsDouble(
            failure: PluginError.dependencyUnavailable("翻译服务不可用")
        )
        let module = try TextToolsModule()
        let selection = try ServiceSelection(
            providerID: ProviderID("com.example.provider.text-stats"),
            configurationID: "account-a"
        )
        do {
            _ = try await clients.client(for: selection, definition: module.serviceDefinition)
            XCTFail("缺失依赖应抛 dependencyUnavailable")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }
    }

    // MARK: 调用选项

    func testCallOptionsValidateRequestedBudget() {
        XCTAssertThrowsError(
            try CallOptions(requestedTotalBudgetMs: 0)
        ) { error in
            guard let pluginError = error as? PluginError else {
                return XCTFail("应抛 PluginError，实际 \(error)")
            }
            XCTAssertEqual(pluginError.kind, .invalidState)
        }
        XCTAssertThrowsError(
            try CallOptions(requestedTotalBudgetMs: ProtocolDeadlines.maxTotalBudgetMs + 1)
        ) { error in
            guard let pluginError = error as? PluginError else {
                return XCTFail("应抛 PluginError，实际 \(error)")
            }
            XCTAssertEqual(pluginError.kind, .quotaExceeded)
        }
    }

    func testCallOptionsCarryBodyConsumerAndConcurrencyKey() async throws {
        let collector = ChunkCollector()
        let options = try CallOptions(
            requestedTotalBudgetMs: ProtocolDeadlines.commandMs,
            sessionConcurrencyKey: "session-a",
            bodyConsumer: { streamID, chunk in
                collector.append(streamID, chunk)
            }
        )
        XCTAssertEqual(options.sessionConcurrencyKey, "session-a")
        // 正文消费者按序接收（宿主有界交付）。
        let stream = try StreamID("stream-1")
        try await options.bodyConsumer?(stream, "你好")
        try await options.bodyConsumer?(stream, "世界")
        XCTAssertEqual(collector.snapshot[stream], ["你好", "世界"])
    }

    // MARK: 原生插件生命周期

    func testNativePluginActivateTracksTokenAndDeactivateCleansUp() async throws {
        let module = try TextToolsModule()
        let plugin = TextToolsNativePlugin(module: module)
        let scope = ScopeDouble()
        let registrar = RegistrarDouble()
        try module.register(in: registrar)
        XCTAssertEqual(registrar.commands.count, 1, "模块应先完成绑定")

        let ids = try SDKFixture.identities()
        let context = PluginContextDouble(
            identity: ids.plugin,
            runtime: ids.runtime,
            settings: try SettingsDouble(
                route: SettingsRoute(NormalizeCommandHandler.settingsRoute),
                revision: 1,
                values: .object(["collapseSpaces": .bool(true)])
            ),
            services: ServiceClientsDouble(),
            scope: scope,
            nativeLifecycle: nil
        )
        try await plugin.activate(context: context)
        let trackedTokens = await scope.tokens
        XCTAssertEqual(trackedTokens.count, 1)
        XCTAssertEqual(plugin.activatedGenerations.first?.generation.rawValue, "gen-a")

        await plugin.deactivate(reason: .disabled)
        XCTAssertTrue(plugin.trackedTokens.isEmpty)
        XCTAssertEqual(plugin.deactivationReasons, [.disabled])
        // 停用幂等：重复调用安全。
        await plugin.deactivate(reason: .idle)
        XCTAssertEqual(plugin.deactivationReasons, [.disabled, .idle])
    }
}
