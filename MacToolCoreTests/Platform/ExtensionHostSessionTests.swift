//
// ExtensionHostSessionTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// W1 Track C 测试（单共享 Extension Host 监管与多路复用会话）：
// - 假进程（InMemoryRPCTransportPair + 模拟 ExternalProcessLauncher）：
//   多插件并发加载/激活、token 权限隔离与伪造 token 拒绝、单插件停用
//   不影响同进程的另一插件、热重载、物理进程崩溃级联断线与自动重建、
//   空闲回收；
// - 真实 Node 子进程（本机无 Node 时自动跳过）：NodeRuntimeLocator +
//   FoundationProcessLauncher + Content-Length 帧往返最小回环。

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

import ExtensionTransport

final class ExtensionHostSessionTests: XCTestCase {
    // MARK: - NodeRuntimeLocator

    func testNodeRuntimeLocatorHonorsBundledEnvAndWellKnownOrder() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ext-host-locator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bundled = root.appendingPathComponent("bundled-node")
        let fromEnvironment = root.appendingPathComponent("env-node")
        let nonExecutable = root.appendingPathComponent("plain-node")
        let directory = root.appendingPathComponent("node-dir", isDirectory: true)
        for url in [bundled, fromEnvironment, nonExecutable] {
            try Data("#!/bin/sh\n".utf8).write(to: url)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: bundled.path
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: fromEnvironment.path
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: nonExecutable.path
        )

        // 顺序：bundled → MACTOOL_NODE_BIN → well-known。
        let candidates = NodeRuntimeLocator.candidatePaths(
            bundledPath: bundled.path,
            environment: [NodeRuntimeLocator.environmentVariableName: fromEnvironment.path]
        )
        XCTAssertEqual(candidates[0], bundled.path)
        XCTAssertEqual(candidates[1], fromEnvironment.path)
        XCTAssertEqual(candidates[2], "/opt/homebrew/bin/node")

        // bundled 命中且可执行时优先于环境变量。
        XCTAssertEqual(
            NodeRuntimeLocator.locate(
                bundledPath: bundled.path,
                environment: [NodeRuntimeLocator.environmentVariableName: fromEnvironment.path]
            )?.path,
            bundled.path
        )
        // bundled 不可执行（普通文件无执行位）时跳过，落到环境变量。
        XCTAssertEqual(
            NodeRuntimeLocator.locate(
                bundledPath: nonExecutable.path,
                environment: [NodeRuntimeLocator.environmentVariableName: fromEnvironment.path]
            )?.path,
            fromEnvironment.path
        )
        // 两者皆不可用时落到首个可用的 well-known 路径。
        let expectedWellKnown = NodeRuntimeLocator.wellKnownPaths.first {
            NodeRuntimeLocator.isExecutableFile(path: $0)
        }
        XCTAssertEqual(
            NodeRuntimeLocator.locate(
                bundledPath: nonExecutable.path,
                environment: [NodeRuntimeLocator.environmentVariableName: directory.path]
            )?.path,
            expectedWellKnown
        )
        // 目录与不可执行普通文件均拒绝。
        XCTAssertFalse(NodeRuntimeLocator.isExecutableFile(path: directory.path))
        XCTAssertFalse(NodeRuntimeLocator.isExecutableFile(path: nonExecutable.path))
        XCTAssertTrue(NodeRuntimeLocator.isExecutableFile(path: bundled.path))
    }

    // MARK: - 多插件并发与转发

    func testSupervisorLazyConnectsOnceAndMultiplexesConcurrentPlugins() async throws {
        let launcher = FakeExtensionHostLauncher()
        let supervisor = try makeSupervisor(launcher: launcher)
        let adapterA = try makeAdapter(
            transport: supervisor, pluginID: "com.example.alpha", suffix: "alpha"
        )
        let adapterB = try makeAdapter(
            transport: supervisor, pluginID: "com.example.beta", suffix: "beta"
        )
        XCTAssertEqual(launcher.launchCount, 0, "懒启动：构造时不得拉起进程")

        _ = try await adapterA.initialize()
        XCTAssertEqual(launcher.launchCount, 1)
        _ = try await adapterB.initialize()
        XCTAssertEqual(launcher.launchCount, 1, "第二插件复用同一共享进程")

        let generationA = try GenerationID("gen-alpha-1")
        let generationB = try GenerationID("gen-beta-1")
        let granted: [JSONValue] = [
            .object(["capabilityID": .string("clipboard.read")])
        ]
        async let activationA = adapterA.activate(
            generation: generationA, grantedCapabilities: granted
        )
        async let activationB = adapterB.activate(
            generation: generationB, grantedCapabilities: granted
        )
        let (bindingsA, bindingsB) = try await (activationA, activationB)
        XCTAssertEqual(bindingsA.generation, generationA)
        XCTAssertEqual(bindingsA.commandIDs.map(\.rawValue), ["com.example.alpha.run"])
        XCTAssertEqual(bindingsB.commandIDs.map(\.rawValue), ["com.example.beta.run"])
        XCTAssertEqual(launcher.launchCount, 1)

        let record = try XCTUnwrap(launcher.latestRecord())
        let tokenA = try XCTUnwrap(record.loadToken(forPluginID: "com.example.alpha"))
        let tokenB = try XCTUnwrap(record.loadToken(forPluginID: "com.example.beta"))
        XCTAssertNotEqual(tokenA, tokenB, "各插件令牌独立签发")

        let trackingA = ExternalRequestTracking()
        let trackingB = ExternalRequestTracking()
        let commandParamsA = try await makeCommandParams(
            adapter: adapterA,
            generation: generationA,
            operation: "op-alpha-1",
            command: "com.example.alpha.run"
        )
        let commandParamsB = try await makeCommandParams(
            adapter: adapterB,
            generation: generationB,
            operation: "op-beta-1",
            command: "com.example.beta.run"
        )
        async let executionA = adapterA.executeCommand(commandParamsA, tracking: trackingA)
        async let executionB = adapterB.executeCommand(commandParamsB, tracking: trackingB)
        let (resultA, resultB) = try await (executionA, executionB)
        XCTAssertEqual(jsonString(resultA.output, key: "pluginID"), "com.example.alpha")
        XCTAssertEqual(jsonString(resultB.output, key: "pluginID"), "com.example.beta")
        let trackedIDs = Set(
            (trackingA.recordedRequestIDs + trackingB.recordedRequestIDs).map(\.rawValue)
        )
        XCTAssertEqual(trackedIDs.count, 2, "并发请求 ID 各自独立且不重复")

        let serviceParams = try ExternalInvocationParams.makeServiceParams(
            context: try await makeContext(
                adapter: adapterA, generation: generationA, operation: "op-alpha-svc"
            ),
            providerID: try ProviderID("com.example.alpha.provider"),
            configurationID: "cfg-1",
            contractID: try ServiceContractID("com.example.alpha.contract"),
            contractVersion: try SemanticVersion(parsing: "1.2.3"),
            methodID: try MethodID("com.example.alpha.method"),
            input: .object(["k": .string("v")])
        )
        let serviceResult = try await adapterA.invokeService(
            serviceParams, tracking: ExternalRequestTracking()
        )
        XCTAssertEqual(jsonString(serviceResult.output, key: "providerID"), "com.example.alpha.provider")

        let cancelResult = try await adapterA.cancelTask(
            try await makeTaskCancelParams(
                adapter: adapterA, generation: generationA, operation: "op-alpha-1"
            )
        )
        XCTAssertEqual(cancelResult.ack, .accepted)

        let health = try await adapterA.healthSnapshot()
        XCTAssertEqual(health.state, .active)
        XCTAssertEqual(health.generation, generationA)

        if let firstTracked = trackingA.recordedRequestIDs.first {
            let outcome = try await adapterA.cancelRPC(firstTracked, reason: "test-cancel")
            XCTAssertEqual(outcome, .cancelled)
        } else {
            XCTFail("应登记至少一个出站请求 ID")
        }

        await supervisor.shutdown(gracePeriodMs: 500)
        let connectedAfterShutdown = await supervisor.hasActiveConnection
        XCTAssertFalse(connectedAfterShutdown)
    }

    // MARK: - Token 隔离与入站路由

    func testTokenIsolationForgedTokenRejectedAndInboundRouting() async throws {
        let launcher = FakeExtensionHostLauncher()
        let supervisor = try makeSupervisor(launcher: launcher)
        let adapterA = try makeAdapter(
            transport: supervisor, pluginID: "com.example.alpha", suffix: "alpha"
        )
        let adapterB = try makeAdapter(
            transport: supervisor, pluginID: "com.example.beta", suffix: "beta"
        )
        let generationA = try GenerationID("gen-alpha-1")
        let generationB = try GenerationID("gen-beta-1")
        _ = try await adapterA.initialize()
        _ = try await adapterB.initialize()
        _ = try await adapterA.activate(generation: generationA, grantedCapabilities: [])
        _ = try await adapterB.activate(generation: generationB, grantedCapabilities: [])

        await adapterA.setInboundRequestHandler(ProtocolMethod.capabilityRequest.rawValue) { payload in
            .object(["owner": .string("alpha"), "echo": payload])
        }
        await adapterB.setInboundRequestHandler(ProtocolMethod.capabilityRequest.rawValue) { payload in
            .object(["owner": .string("beta"), "echo": payload])
        }
        await adapterA.setInboundRequestHandler(ProtocolMethod.settingsSnapshot.rawValue) { _ in
            .object(["revision": .number(.int(7)), "values": .object([:])])
        }
        await adapterA.setInboundRequestHandler("ui.view.update") { payload in
            .object(["ok": .bool(true), "echo": payload])
        }

        let record = try XCTUnwrap(launcher.latestRecord())
        let tokenA = try XCTUnwrap(record.loadToken(forPluginID: "com.example.alpha"))
        let tokenB = try XCTUnwrap(record.loadToken(forPluginID: "com.example.beta"))

        let capabilityRequest = JSONValue.object([
            "capabilityID": .string("clipboard.read")
        ])
        let resultA = try await launcher.sendCapability(token: tokenA, request: capabilityRequest)
        XCTAssertEqual(jsonString(resultA, key: "owner"), "alpha")
        let resultB = try await launcher.sendCapability(token: tokenB, request: capabilityRequest)
        XCTAssertEqual(jsonString(resultB, key: "owner"), "beta", "β 的入站不得路由到 α 处理器")

        let settingsResult = try await launcher.sendInbound(
            method: ExtensionHostMethod.inboundSettingsSnapshot.rawValue,
            params: ExtHostInboundRequestEnvelope(
                pluginToken: tokenA, request: .object(["route": .string("alpha/main")])
            ).jsonRepresentation
        )
        XCTAssertEqual(jsonString(settingsResult, key: "revision"), nil)
        if case .number(let revision)? = settingsResultObject(settingsResult)["revision"] {
            XCTAssertEqual(revision, .int(7))
        } else {
            XCTFail("settingsSnapshot 应返回 revision=7，实际：\(settingsResult)")
        }

        let uiResult = try await launcher.sendInbound(
            method: ExtensionHostMethod.inboundUIUpdate.rawValue,
            params: ExtHostInboundUIUpdateParams(
                pluginToken: tokenA,
                viewSessionID: "view-1",
                view: .list(InteractiveListView(id: "main-list", sections: []))
            ).jsonRepresentation
        )
        XCTAssertEqual(jsonString(uiResult, key: "ok"), nil)
        if case .bool(let ok)? = settingsResultObject(uiResult)["ok"] {
            XCTAssertTrue(ok)
        } else {
            XCTFail("uiUpdate 应返回 ok=true，实际：\(uiResult)")
        }

        // 伪造 token：直接以 permissionDenied（1002）拒绝。
        await assertPermissionDenied {
            try await launcher.sendCapability(token: "forged-token-0000", request: capabilityRequest)
        }

        // α 停用回收令牌后，旧 token 入站同样被拒；β 不受影响。
        _ = try await adapterA.deactivate(generation: generationA, reason: .disabled)
        await assertPermissionDenied {
            try await launcher.sendCapability(token: tokenA, request: capabilityRequest)
        }
        let resultBAfter = try await launcher.sendCapability(token: tokenB, request: capabilityRequest)
        XCTAssertEqual(jsonString(resultBAfter, key: "owner"), "beta")

        await supervisor.shutdown(gracePeriodMs: 500)
    }

    // MARK: - 单插件停用隔离

    func testSinglePluginDeactivateDoesNotAffectOtherPlugin() async throws {
        let launcher = FakeExtensionHostLauncher()
        let supervisor = try makeSupervisor(launcher: launcher)
        let adapterA = try makeAdapter(
            transport: supervisor, pluginID: "com.example.alpha", suffix: "alpha"
        )
        let adapterB = try makeAdapter(
            transport: supervisor, pluginID: "com.example.beta", suffix: "beta"
        )
        let generationA = try GenerationID("gen-alpha-1")
        let generationB = try GenerationID("gen-beta-1")
        _ = try await adapterA.initialize()
        _ = try await adapterB.initialize()
        _ = try await adapterA.activate(generation: generationA, grantedCapabilities: [])
        _ = try await adapterB.activate(generation: generationB, grantedCapabilities: [])

        let summary = try await adapterA.deactivate(generation: generationA, reason: .disabled)
        XCTAssertTrue(summary.released)
        XCTAssertEqual(summary.generation, generationA)

        let record = try XCTUnwrap(launcher.latestRecord())
        XCTAssertEqual(record.count(method: "deactivate", pluginID: "com.example.alpha"), 1)
        XCTAssertEqual(record.count(method: "deactivate", pluginID: "com.example.beta"), 0)

        let resultB = try await adapterB.executeCommand(
            try await makeCommandParams(
                adapter: adapterB,
                generation: generationB,
                operation: "op-beta-after",
                command: "com.example.beta.run"
            ),
            tracking: ExternalRequestTracking()
        )
        XCTAssertEqual(jsonString(resultB.output, key: "pluginID"), "com.example.beta")
        XCTAssertEqual(launcher.launchCount, 1, "α 停用不得重启共享进程")

        // adapter.terminate 只回收本插件，共享进程与连接存续。
        await adapterB.terminate(gracePeriodMs: 100)
        let remainingTokens = await supervisor.registeredTokenCount
        let stillConnected = await supervisor.hasActiveConnection
        XCTAssertEqual(remainingTokens, 0)
        XCTAssertTrue(stillConnected)
        XCTAssertTrue(record.handle.isRunning, "terminate 不得杀掉共享进程")

        await supervisor.shutdown(gracePeriodMs: 500)
        XCTAssertFalse(record.handle.isRunning)
    }

    // MARK: - 热重载

    func testHotReloadRotatesGenerationAndToken() async throws {
        let launcher = FakeExtensionHostLauncher()
        let supervisor = try makeSupervisor(launcher: launcher)
        let adapter = try makeAdapter(
            transport: supervisor, pluginID: "com.example.alpha", suffix: "alpha"
        )
        let generation1 = try GenerationID("gen-alpha-1")
        let generation2 = try GenerationID("gen-alpha-2")
        _ = try await adapter.initialize()
        _ = try await adapter.activate(generation: generation1, grantedCapabilities: [])
        await adapter.setInboundRequestHandler(ProtocolMethod.capabilityRequest.rawValue) { _ in
            .object(["owner": .string("alpha")])
        }

        let record = try XCTUnwrap(launcher.latestRecord())
        let oldToken = try XCTUnwrap(record.loadToken(forPluginID: "com.example.alpha"))

        let bindings = try await adapter.reload(generation: generation2, grantedCapabilities: [])
        XCTAssertEqual(bindings.generation, generation2)
        XCTAssertEqual(record.count(method: "reload", pluginID: "com.example.alpha"), 1)
        XCTAssertEqual(
            record.reloadEntryPath(forPluginID: "com.example.alpha"), "dist/index.mjs"
        )
        let newToken = try XCTUnwrap(record.reloadToken(forPluginID: "com.example.alpha"))
        XCTAssertNotEqual(oldToken, newToken, "热重载必须轮转令牌")

        let result = try await adapter.executeCommand(
            try await makeCommandParams(
                adapter: adapter,
                generation: generation2,
                operation: "op-after-reload",
                command: "com.example.alpha.run"
            ),
            tracking: ExternalRequestTracking()
        )
        XCTAssertEqual(jsonString(result.output, key: "pluginID"), "com.example.alpha")

        await assertPermissionDenied {
            try await launcher.sendCapability(token: oldToken, request: .object([:]))
        }
        let inbound = try await launcher.sendCapability(token: newToken, request: .object([:]))
        XCTAssertEqual(jsonString(inbound, key: "owner"), "alpha")

        await supervisor.shutdown(gracePeriodMs: 500)
    }

    // MARK: - 崩溃断线与重建

    func testProcessCrashBroadcastsDisconnectAndRebuildsOnNextUse() async throws {
        let launcher = FakeExtensionHostLauncher()
        let supervisor = try makeSupervisor(launcher: launcher)
        let supervisorDisconnects = StringBox()
        await supervisor.addDisconnectHandler { reason in
            supervisorDisconnects.append(reason)
        }
        let adapterA = try makeAdapter(
            transport: supervisor, pluginID: "com.example.alpha", suffix: "alpha"
        )
        let adapterB = try makeAdapter(
            transport: supervisor, pluginID: "com.example.beta", suffix: "beta"
        )
        let adapterADisconnects = StringBox()
        let adapterBDisconnects = StringBox()
        await adapterA.setDisconnectHandler { reason in adapterADisconnects.append(reason) }
        await adapterB.setDisconnectHandler { reason in adapterBDisconnects.append(reason) }

        _ = try await adapterA.initialize()
        _ = try await adapterB.initialize()
        _ = try await adapterA.activate(
            generation: try GenerationID("gen-alpha-1"), grantedCapabilities: []
        )
        _ = try await adapterB.activate(
            generation: try GenerationID("gen-beta-1"), grantedCapabilities: []
        )
        XCTAssertEqual(launcher.launchCount, 1)

        launcher.crashLatest()
        let broadcasted = await waitUntil {
            supervisorDisconnects.count >= 1
                && adapterADisconnects.count >= 1
                && adapterBDisconnects.count >= 1
        }
        XCTAssertTrue(broadcasted, "崩溃应级联广播至监管器与全部会话")

        // 断线后会话业务调用以 disconnected 分类快速失败（不静默重放）。
        do {
            _ = try await adapterA.executeCommand(
                try await makeCommandParams(
                    adapter: adapterA,
                    generation: GenerationID("gen-alpha-1"),
                    operation: "op-after-crash",
                    command: "com.example.alpha.run"
                ),
                tracking: ExternalRequestTracking()
            )
            XCTFail("断线后执行应失败")
        } catch let error as ExternalSessionError {
            if case .disconnected = error {
                // 预期分类
            } else {
                XCTFail("应为 disconnected，实际：\(error)")
            }
        } catch {
            XCTFail("应为 ExternalSessionError.disconnected，实际：\(error)")
        }

        // 重新 initialize 后按需重建新共享进程并恢复两个插件。
        _ = try await adapterA.initialize()
        XCTAssertEqual(launcher.launchCount, 2, "initialize 应重建共享进程")
        _ = try await adapterA.activate(
            generation: try GenerationID("gen-alpha-2"), grantedCapabilities: []
        )
        _ = try await adapterB.initialize()
        XCTAssertEqual(launcher.launchCount, 2, "β 复用重建后的同一进程")
        _ = try await adapterB.activate(
            generation: try GenerationID("gen-beta-2"), grantedCapabilities: []
        )
        let resultA = try await adapterA.executeCommand(
            try await makeCommandParams(
                adapter: adapterA,
                generation: GenerationID("gen-alpha-2"),
                operation: "op-rebuilt",
                command: "com.example.alpha.run"
            ),
            tracking: ExternalRequestTracking()
        )
        XCTAssertEqual(jsonString(resultA.output, key: "pluginID"), "com.example.alpha")

        await supervisor.shutdown(gracePeriodMs: 500)
    }

    // MARK: - 空闲回收

    func testIdleReclaimOnlyWhenNoActivePluginsAndRevives() async throws {
        let launcher = FakeExtensionHostLauncher()
        let supervisor = try makeSupervisor(launcher: launcher, idleTimeoutSeconds: 0.3)
        let adapterA = try makeAdapter(
            transport: supervisor, pluginID: "com.example.alpha", suffix: "alpha"
        )
        let adapterB = try makeAdapter(
            transport: supervisor, pluginID: "com.example.beta", suffix: "beta"
        )
        let generationB = try GenerationID("gen-beta-1")
        _ = try await adapterA.initialize()
        _ = try await adapterB.initialize()
        _ = try await adapterA.activate(
            generation: try GenerationID("gen-alpha-1"), grantedCapabilities: []
        )
        _ = try await adapterB.activate(generation: generationB, grantedCapabilities: [])

        _ = try await adapterA.deactivate(
            generation: GenerationID("gen-alpha-1"), reason: .idle
        )
        try await Task.sleep(nanoseconds: 500_000_000)
        let firstRecord = try XCTUnwrap(launcher.latestRecord())
        XCTAssertTrue(firstRecord.handle.isRunning, "β 仍活跃时不得空闲回收")
        let resultB = try await adapterB.executeCommand(
            try await makeCommandParams(
                adapter: adapterB,
                generation: generationB,
                operation: "op-beta-alive",
                command: "com.example.beta.run"
            ),
            tracking: ExternalRequestTracking()
        )
        XCTAssertEqual(jsonString(resultB.output, key: "pluginID"), "com.example.beta")

        _ = try await adapterB.deactivate(generation: generationB, reason: .idle)
        let reclaimed = await waitUntil { !firstRecord.handle.isRunning }
        XCTAssertTrue(reclaimed, "全部插件停用后空闲期满应回收进程")
        XCTAssertEqual(launcher.launchCount, 1)

        _ = try await adapterB.initialize()
        XCTAssertEqual(launcher.launchCount, 2, "回收后 initialize 应按需重建")
        _ = try await adapterB.activate(
            generation: try GenerationID("gen-beta-2"), grantedCapabilities: []
        )

        await supervisor.shutdown(gracePeriodMs: 500)
    }

    // MARK: - 真实 Node 子进程回环

    func testRealNodeSubprocessFrameRoundTrip() async throws {
        guard let nodeURL = NodeRuntimeLocator.locate() else {
            throw XCTSkip("本机无可用 Node.js，跳过真实子进程回环")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ext-host-real-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let scriptURL = directory.appendingPathComponent("extension-host.mjs")
        try Self.realHostScript.write(to: scriptURL, atomically: true, encoding: .utf8)

        let supervisor = try SharedExtensionHostSupervisor(
            configuration: .init(
                nodeExecutableURL: nodeURL,
                hostScriptPath: scriptURL.path,
                hostSessionID: try SessionID("host-real-session"),
                idleTimeoutSeconds: 0
            ),
            launcher: FoundationProcessLauncher()
        )
        let initialized = try await supervisor.ensureConnected()
        XCTAssertEqual(initialized.runtime, "node")
        XCTAssertEqual(initialized.protocolVersion, 1)
        XCTAssertFalse(initialized.runtimeVersion.isEmpty)

        let adapter = try makeAdapter(
            transport: supervisor, pluginID: "com.example.real", suffix: "real"
        )
        _ = try await adapter.initialize()
        let bindings = try await adapter.activate(
            generation: try GenerationID("gen-real-1"),
            grantedCapabilities: [.object(["capabilityID": .string("ui.hud")])]
        )
        XCTAssertEqual(bindings.commandIDs.map(\.rawValue), ["com.example.real.run"])

        let result = try await adapter.executeCommand(
            try await makeCommandParams(
                adapter: adapter,
                generation: GenerationID("gen-real-1"),
                operation: "op-real-1",
                command: "com.example.real.run"
            ),
            tracking: ExternalRequestTracking()
        )
        XCTAssertEqual(jsonString(result.output, key: "pluginID"), "com.example.real")
        XCTAssertEqual(jsonString(result.output, key: "commandID"), "com.example.real.run")

        await supervisor.shutdown(gracePeriodMs: 2_000)
        let connectedAfterRealShutdown = await supervisor.hasActiveConnection
        XCTAssertFalse(connectedAfterRealShutdown)
    }

    /// 最小真实 Extension Host 脚本（Content-Length 帧 + 常用方法回环）。
    static let realHostScript = #"""
    let buffer = Buffer.alloc(0);
    process.stdin.on('data', (chunk) => {
      buffer = Buffer.concat([buffer, chunk]);
      for (;;) {
        const headerEnd = buffer.indexOf('\r\n\r\n');
        if (headerEnd < 0) return;
        const header = buffer.slice(0, headerEnd).toString('ascii');
        const match = /Content-Length:\s*([0-9]+)/i.exec(header);
        if (!match) process.exit(2);
        const length = Number(match[1]);
        const frameEnd = headerEnd + 4 + length;
        if (buffer.length < frameEnd) return;
        const body = buffer.slice(headerEnd + 4, frameEnd).toString('utf8');
        buffer = buffer.slice(frameEnd);
        handle(JSON.parse(body));
      }
    });
    process.stdin.on('end', () => process.exit(0));
    function sendFrame(value) {
      const body = Buffer.from(JSON.stringify(value), 'utf8');
      const header = Buffer.from('Content-Length: ' + body.length + '\r\n\r\n', 'ascii');
      process.stdout.write(Buffer.concat([header, body]));
    }
    function respond(id, result) {
      sendFrame({ jsonrpc: '2.0', id: id, result: result });
    }
    function handle(request) {
      const params = request.params || {};
      switch (request.method) {
        case 'extHost.initialize':
          respond(request.id, { runtime: 'node', runtimeVersion: '20.0.0-real', protocolVersion: 1 });
          break;
        case 'extHost.plugin.load':
          respond(request.id, { loaded: true, commandIDs: [], mcpTools: [] });
          break;
        case 'extHost.plugin.activate':
        case 'extHost.plugin.reload':
          respond(request.id, {
            generation: params.generation,
            commandIDs: params.pluginID ? [params.pluginID + '.run'] : [],
            providerIDs: []
          });
          break;
        case 'extHost.plugin.deactivate':
          respond(request.id, { generation: params.generation, released: true, residuals: [] });
          break;
        case 'extHost.plugin.health':
          respond(request.id, { state: 'active', activeOperations: 0, resourceCount: 1 });
          break;
        case 'extHost.command.execute':
          respond(request.id, {
            operationID: params.context.operationID,
            output: { pluginID: params.pluginID, commandID: params.commandID, input: params.input },
            streams: []
          });
          break;
        case 'extHost.service.invoke':
          respond(request.id, {
            operationID: params.context.operationID,
            output: { pluginID: params.pluginID, providerID: params.providerID, input: params.input },
            streams: []
          });
          break;
        case 'extHost.task.cancel':
          respond(request.id, { operationID: params.context.operationID, ack: 'accepted' });
          break;
        case 'extHost.ui.event':
          respond(request.id, { handled: true });
          break;
        default:
          sendFrame({
            jsonrpc: '2.0',
            id: request.id,
            error: { code: -32601, message: 'method not found: ' + request.method }
          });
      }
    }
    """#

    // MARK: - 夹具装配

    private func makeSupervisor(
        launcher: FakeExtensionHostLauncher,
        idleTimeoutSeconds: TimeInterval = 60
    ) throws -> SharedExtensionHostSupervisor {
        try SharedExtensionHostSupervisor(
            configuration: .init(
                nodeExecutableURL: URL(fileURLWithPath: "/usr/bin/true"),
                hostScriptPath: "fake-extension-host.mjs",
                hostSessionID: try SessionID("host-session-test"),
                idleTimeoutSeconds: idleTimeoutSeconds
            ),
            launcher: launcher
        )
    }

    private func makeAdapter(
        transport: any ExtensionHostTransportClient,
        pluginID: String,
        suffix: String
    ) throws -> MultiplexedPluginSessionAdapter {
        MultiplexedPluginSessionAdapter(
            sessionID: try SessionID("session-\(suffix)"),
            descriptor: MultiplexedPluginSessionDescriptor(
                pluginID: try PluginID(pluginID),
                pluginVersion: try SemanticVersion(parsing: "1.0.0"),
                entryPath: "dist/index.mjs",
                packageDir: "/tmp/mactool-test-pkg/\(suffix)",
                dataDir: "/tmp/mactool-test-data/\(suffix)",
                webviewRoot: "dist/web"
            ),
            transport: transport
        )
    }

    private func makeContext(
        adapter: MultiplexedPluginSessionAdapter,
        generation: GenerationID,
        operation: String
    ) async throws -> OperationWireContext {
        OperationWireContext(
            sessionID: await adapter.sessionID,
            generation: generation,
            operationID: try OperationID(operation),
            remainingBudgetMs: 30_000
        )
    }

    private func makeCommandParams(
        adapter: MultiplexedPluginSessionAdapter,
        generation: GenerationID,
        operation: String,
        command: String
    ) async throws -> CommandExecuteParams {
        try ExternalInvocationParams.makeCommandParams(
            context: try await makeContext(
                adapter: adapter, generation: generation, operation: operation
            ),
            commandID: try CommandID(command),
            input: .object(["q": .string("x")])
        )
    }

    private func makeTaskCancelParams(
        adapter: MultiplexedPluginSessionAdapter,
        generation: GenerationID,
        operation: String
    ) async throws -> TaskCancelParams {
        try TaskCancelParams(
            json: .object([
                "context": try await makeContext(
                    adapter: adapter, generation: generation, operation: operation
                ).jsonRepresentation,
                "reason": .string("test")
            ]),
            path: .root
        )
    }

    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    private func assertPermissionDenied(
        _ block: () async throws -> JSONValue
    ) async {
        do {
            _ = try await block()
            XCTFail("预期 permissionDenied，实际成功返回")
        } catch let error as RPCResponseError {
            XCTAssertEqual(error.code, ReservedRPCCode.permissionDenied)
        } catch {
            XCTFail("预期 RPCResponseError(1002)，实际：\(error)")
        }
    }

    private func jsonString(_ value: JSONValue, key: String) -> String? {
        if case .string(let text)? = settingsResultObject(value)[key] {
            return text
        }
        return nil
    }

    private func settingsResultObject(_ value: JSONValue) -> [String: JSONValue] {
        if case .object(let object) = value { return object }
        return [:]
    }
}

// MARK: - 线程安全字符串盒（断线广播捕获）

private final class StringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return values.count
    }
}

// MARK: - 假进程句柄

private final class FakeProcessHandle: ExternalProcessHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private var exitStatus: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var recordedSignals: [Int32] = []

    var processIdentifier: Int32? { 8_000 }
    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var signals: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return recordedSignals
    }

    @discardableResult
    func sendSignal(_ signalNumber: Int32) -> Bool {
        lock.lock()
        recordedSignals.append(signalNumber)
        let wasRunning = running
        lock.unlock()
        if wasRunning {
            simulateExit(status: signalNumber)
        }
        return wasRunning
    }

    func simulateExit(status: Int32) {
        let drained: [CheckedContinuation<Int32, Never>] = lock.withLock {
            guard running || exitStatus == nil else { return [] }
            running = false
            exitStatus = status
            let pending = waiters
            waiters.removeAll()
            return pending
        }
        for waiter in drained {
            waiter.resume(returning: status)
        }
    }

    func waitUntilExit() async -> Int32 {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
            let immediate = lock.withLock { () -> Int32? in
                if let exitStatus {
                    return exitStatus
                }
                waiters.append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    var stdinWriteHandle: FileHandle? { nil }
    var stderrReadHandle: FileHandle? { nil }
}

// MARK: - 假 Extension Host 记录

private final class FakeHostRecord: @unchecked Sendable {
    let pair: InMemoryRPCTransportPair
    let handle: FakeProcessHandle
    let channel: BidirectionalRPCChannel

    private let lock = NSLock()
    private var loadTokens: [String: String] = [:]
    private var reloadTokens: [String: String] = [:]
    private var reloadEntryPaths: [String: String] = [:]
    private var generations: [String: String] = [:]
    private var methodCounts: [String: Int] = [:]

    init(pair: InMemoryRPCTransportPair, handle: FakeProcessHandle, channel: BidirectionalRPCChannel) {
        self.pair = pair
        self.handle = handle
        self.channel = channel
    }

    func note(method: String, pluginID: String) {
        lock.lock()
        methodCounts["\(method):\(pluginID)", default: 0] += 1
        lock.unlock()
    }

    func count(method: String, pluginID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return methodCounts["\(method):\(pluginID)"] ?? 0
    }

    func setLoadToken(_ token: String, pluginID: String) {
        lock.lock()
        loadTokens[pluginID] = token
        lock.unlock()
    }

    func loadToken(forPluginID pluginID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadTokens[pluginID]
    }

    func setReload(token: String, entryPath: String, pluginID: String) {
        lock.lock()
        reloadTokens[pluginID] = token
        reloadEntryPaths[pluginID] = entryPath
        lock.unlock()
    }

    func reloadToken(forPluginID pluginID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return reloadTokens[pluginID]
    }

    func reloadEntryPath(forPluginID pluginID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return reloadEntryPaths[pluginID]
    }

    func setGeneration(_ generation: String, pluginID: String) {
        lock.lock()
        generations[pluginID] = generation
        lock.unlock()
    }

    func generation(forPluginID pluginID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return generations[pluginID]
    }
}

// MARK: - 假 Extension Host 启动器

private final class FakeExtensionHostLauncher: ExternalProcessLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [FakeHostRecord] = []

    var launchCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return records.count
    }

    func latestRecord() -> FakeHostRecord? {
        lock.lock()
        defer { lock.unlock() }
        return records.last
    }

    func record(at index: Int) -> FakeHostRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard records.indices.contains(index) else { return nil }
        return records[index]
    }

    func crashLatest() {
        guard let record = latestRecord() else { return }
        record.handle.simulateExit(status: 1)
        record.pair.local.deliverEOF()
    }

    func launch(
        _ spec: ExternalProcessSpec,
        stderrSink: @escaping @Sendable (Data) -> Void
    ) async throws -> ExternalProcessLaunch {
        _ = spec
        _ = stderrSink
        let pair = InMemoryRPCTransportPair()
        let handle = FakeProcessHandle()
        let channel = BidirectionalRPCChannel(
            identifier: "fake-ext-host-\(launchCount + 1)",
            transport: pair.remote
        )
        let record = FakeHostRecord(pair: pair, handle: handle, channel: channel)
        await registerHandlers(on: record)
        await channel.start()
        lock.withLock { records.append(record) }
        return ExternalProcessLaunch(handle: handle, transport: pair.local)
    }

    /// 模拟插件侧经冻结令牌发起入站能力请求。
    func sendCapability(token: String, request: JSONValue) async throws -> JSONValue {
        try await sendInbound(
            method: ExtensionHostMethod.inboundCapability.rawValue,
            params: ExtHostInboundRequestEnvelope(
                pluginToken: token, request: request
            ).jsonRepresentation
        )
    }

    func sendInbound(method: String, params: JSONValue) async throws -> JSONValue {
        guard let record = latestRecord() else {
            throw PluginError.invalidState("假 Extension Host 尚未启动")
        }
        return try await record.channel.call(method: method, params: params)
    }

    private func registerHandlers(on record: FakeHostRecord) async {
        await record.channel.setRequestHandler(ExtensionHostMethod.initialize.rawValue) { _ in
            record.note(method: "initialize", pluginID: "-")
            return ExtHostInitializeResult(
                runtime: "node", runtimeVersion: "20.0.0-fake", protocolVersion: 1
            ).jsonRepresentation
        }
        await record.channel.setRequestHandler(ExtensionHostMethod.pluginLoad.rawValue) { request in
            let params = try ExtHostPluginLoadParams(json: request.params, path: .root)
            record.note(method: "load", pluginID: params.pluginID.rawValue)
            record.setLoadToken(params.pluginToken, pluginID: params.pluginID.rawValue)
            return ExtHostPluginLoadResult(
                loaded: true, commandIDs: [], mcpTools: []
            ).jsonRepresentation
        }
        await record.channel.setRequestHandler(ExtensionHostMethod.pluginActivate.rawValue) { request in
            let params = try ExtHostPluginActivateParams(json: request.params, path: .root)
            record.note(method: "activate", pluginID: params.pluginID.rawValue)
            record.setGeneration(params.generation.rawValue, pluginID: params.pluginID.rawValue)
            return Self.activationJSON(pluginID: params.pluginID, generation: params.generation)
        }
        await record.channel.setRequestHandler(ExtensionHostMethod.pluginDeactivate.rawValue) { request in
            let params = try ExtHostPluginDeactivateParams(json: request.params, path: .root)
            record.note(method: "deactivate", pluginID: params.pluginID.rawValue)
            return JSONValue.object([
                "generation": .string(params.generation.rawValue),
                "released": .bool(true),
                "residuals": .array([])
            ])
        }
        await record.channel.setRequestHandler(ExtensionHostMethod.pluginReload.rawValue) { request in
            let params = try ExtHostPluginReloadParams(json: request.params, path: .root)
            record.note(method: "reload", pluginID: params.pluginID.rawValue)
            record.setReload(
                token: params.pluginToken,
                entryPath: params.entryPath,
                pluginID: params.pluginID.rawValue
            )
            record.setGeneration(params.generation.rawValue, pluginID: params.pluginID.rawValue)
            return Self.activationJSON(pluginID: params.pluginID, generation: params.generation)
        }
        await record.channel.setRequestHandler(ExtensionHostMethod.pluginHealth.rawValue) { request in
            let params = try ExtHostPluginHealthParams(json: request.params, path: .root)
            record.note(method: "health", pluginID: params.pluginID.rawValue)
            var object: [String: JSONValue] = [
                "state": .string(HealthState.active.rawValue),
                "activeOperations": .number(.int(0)),
                "resourceCount": .number(.int(1))
            ]
            if let generation = record.generation(forPluginID: params.pluginID.rawValue) {
                object["generation"] = .string(generation)
            }
            return .object(object)
        }
        await record.channel.setRequestHandler(ExtensionHostMethod.commandExecute.rawValue) { request in
            let params = try ExtHostCommandExecuteParams(json: request.params, path: .root)
            record.note(method: "command", pluginID: params.pluginID.rawValue)
            return InvocationResult(
                operationID: params.context.operationID,
                output: .object([
                    "pluginID": .string(params.pluginID.rawValue),
                    "commandID": .string(params.commandID.rawValue),
                    "input": params.input
                ]),
                streams: []
            ).jsonRepresentation
        }
        await record.channel.setRequestHandler(ExtensionHostMethod.serviceInvoke.rawValue) { request in
            let params = try ExtHostServiceInvokeParams(json: request.params, path: .root)
            record.note(method: "service", pluginID: params.pluginID.rawValue)
            return InvocationResult(
                operationID: params.context.operationID,
                output: .object([
                    "pluginID": .string(params.pluginID.rawValue),
                    "providerID": .string(params.providerID.rawValue),
                    "input": params.input
                ]),
                streams: []
            ).jsonRepresentation
        }
        await record.channel.setRequestHandler(ExtensionHostMethod.uiEvent.rawValue) { request in
            let params = try ExtHostUIEventParams(json: request.params, path: .root)
            record.note(method: "uiEvent", pluginID: params.pluginID.rawValue)
            return ExtHostUIEventResult(handled: true).jsonRepresentation
        }
        await record.channel.setRequestHandler(ExtensionHostMethod.taskCancel.rawValue) { request in
            let params = try ExtHostTaskCancelParams(json: request.params, path: .root)
            record.note(method: "cancel", pluginID: params.pluginID.rawValue)
            return JSONValue.object([
                "operationID": .string(params.context.operationID.rawValue),
                "ack": .string(CancellationAck.accepted.rawValue)
            ])
        }
    }

    private static func activationJSON(pluginID: PluginID, generation: GenerationID) -> JSONValue {
        let commandID = (try? CommandID("\(pluginID.rawValue).run"))?.rawValue ?? ""
        return .object([
            "generation": .string(generation.rawValue),
            "commandIDs": .array(commandID.isEmpty ? [] : [.string(commandID)]),
            "providerIDs": .array([])
        ])
    }
}
