//
// ExternalPluginLifecycleCoordinatorTests.swift
// MacTool 插件平台 · MacToolCoreTests
//
// 外部插件生命周期协调器停用失败恢复测试：
// - plugin.deactivate RPC 失败（超时/断线/插件侧拒绝）后，协调器不得
//   永久停留在 stopping 阶段：必须回收会话并落回 dormant，失败原样
//   抛出；后续停用幂等成功、重新激活可达（卸载/停用重试不被
//   invalidState 永久拒绝）。
//

import Foundation
import PluginKernel
import PluginSDK
import XCTest

/// 协调器停用失败恢复测试。
@MainActor
final class ExternalPluginLifecycleCoordinatorTests: XCTestCase {
    private let pluginID = try! PluginID("com.example.coordinator")
    private let commandID = try! CommandID("com.example.coordinator.echo")

    /// 构造最小 process 清单并注册入目录。
    private func makeCoordinator(session: ScriptedCoordinatorSession) throws -> ExternalPluginLifecycleCoordinator {
        let manifest = try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(pluginID.rawValue),
            "name": .string("Coordinator test"),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("process"),
                "protocolVersion": .number(.int(1)),
                "entrypoints": .object([
                    "macos-arm64": .string("bin/ext"),
                    "macos-x86_64": .string("bin/ext")
                ])
            ]),
            "activation": .array([.string("onStartup")]),
            "capabilities": .array([]),
            "contributions": .object([
                "commands": .array([.object([
                    "id": .string(commandID.rawValue),
                    "title": .string("Echo"),
                    "inputSchema": .object(["type": .string("object")]),
                    "outputSchema": .object(["type": .string("object")]),
                    "effect": .string("pure")
                ])])
            ])
        ]))
        let catalog = PluginCatalog()
        try catalog.register(manifest)
        return ExternalPluginLifecycleCoordinator(
            catalog: catalog,
            operations: OperationCoordinator(clock: SystemMonotonicOperationClock()),
            makeSession: { _ in session }
        )
    }

    /// plugin.deactivate 失败后：会话被回收、阶段落回 dormant、
    /// 原错误透传；再次停用幂等成功且可重新激活。
    func testFailedDeactivateRecoversToDormantAndRetrySucceeds() async throws {
        let session = ScriptedCoordinatorSession(
            pluginID: pluginID, commandID: commandID)
        let coordinator = try makeCoordinator(session: session)
        try coordinator.enable(pluginID: pluginID)
        _ = try await coordinator.activateIfNeeded(pluginID: pluginID)
        XCTAssertEqual(coordinator.snapshot(for: pluginID)?.phase, .active)

        await session.setDeactivateFailure(PluginError.invalidState("模拟停用 RPC 失败"))
        do {
            _ = try await coordinator.deactivate(pluginID: pluginID, reason: .disabled)
            XCTFail("停用失败应透传原错误")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        // 失败后不得卡在 stopping：会话已回收、阶段落回 dormant。
        XCTAssertEqual(coordinator.snapshot(for: pluginID)?.phase, .dormant)
        XCTAssertNil(coordinator.currentSession(for: pluginID))
        let terminations = await session.terminateCalls
        XCTAssertGreaterThanOrEqual(terminations, 1)

        // 重试停用幂等成功（返回 nil），不再被 invalidState 永久拒绝；
        // 随后可重新激活。
        let retry = try await coordinator.deactivate(pluginID: pluginID, reason: .disabled)
        XCTAssertNil(retry)
        await session.setDeactivateFailure(nil)
        _ = try await coordinator.activateIfNeeded(pluginID: pluginID)
        XCTAssertEqual(coordinator.snapshot(for: pluginID)?.phase, .active)
    }
}

/// 脚本化外部会话替身：deactivate 可注入失败并记录 terminate 次数。
private actor ScriptedCoordinatorSession: ExternalPluginSessionProtocol {
    let sessionID: SessionID = try! SessionID("session-coordinator-test")

    private let pluginID: PluginID
    private let commandID: CommandID
    private var deactivateFailure: PluginError?
    private(set) var terminateCalls = 0

    init(pluginID: PluginID, commandID: CommandID) {
        self.pluginID = pluginID
        self.commandID = commandID
    }

    func setDeactivateFailure(_ error: PluginError?) { deactivateFailure = error }

    func initialize() async throws -> ExternalHandshakeSummary {
        ExternalHandshakeSummary(
            pluginID: pluginID,
            pluginVersion: try SemanticVersion(parsing: "1.0.0"),
            protocolVersion: .v1,
            declaredFeatures: ["typedCommands"],
            negotiatedLimits: NegotiationLimits.defaults,
            serviceContracts: []
        )
    }

    func activate(
        generation: GenerationID, grantedCapabilities: [JSONValue]
    ) async throws -> ExternalActivationBindings {
        ExternalActivationBindings(
            generation: generation, commandIDs: [commandID], providerIDs: [])
    }

    func deactivate(
        generation: GenerationID, reason: DeactivationReason
    ) async throws -> ExternalDeactivationSummary {
        if let deactivateFailure { throw deactivateFailure }
        return ExternalDeactivationSummary(generation: generation, released: true, residuals: [])
    }

    func healthSnapshot() async throws -> ExternalHealthSnapshot {
        ExternalHealthSnapshot(state: .active, generation: nil, activeOperations: 0, resourceCount: 0)
    }

    func executeCommand(
        _ params: CommandExecuteParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        throw PluginError.invalidState("脚本会话不支持命令执行")
    }

    func invokeService(
        _ params: ServiceInvokeParams, tracking: ExternalRequestTracking
    ) async throws -> InvocationResult {
        throw PluginError.invalidState("脚本会话不支持服务调用")
    }

    func cancelTask(_ params: TaskCancelParams) async throws -> TaskCancelResult {
        throw PluginError.invalidState("脚本会话不支持任务取消")
    }

    func cancelRPC(
        _ requestID: RequestID, reason: String
    ) async throws -> ExternalRPCCancelOutcome {
        .notFound
    }

    func terminate(gracePeriodMs: Int64) async { terminateCalls += 1 }

    func setInboundRequestHandler(
        _ method: String, _ handler: ExternalInboundRequestHandler?
    ) async {}

    func setDisconnectHandler(
        _ handler: (@Sendable (String) async -> Void)?
    ) async {}
}
