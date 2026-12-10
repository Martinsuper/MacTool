//
// DependencyResolverServiceRegistryTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T14 依赖解析与服务注册表测试（docs/plugin-implementation-tasks.md
// T14；docs/plugin-architecture.md 第 4 节；docs/plugin-sdk-protocol.md
// 第 4、5、8、9、12 节）：
// - DAG 拓扑启动序（被依赖者先启动）与必需依赖逆序停止；可选依赖
//   不参与排序与环检测，但可用时记录为解析边；
// - 自环与多节点循环依赖拒绝（结构化 PluginError，details 携带环路径）；
// - required 依赖缺失（无 Provider / Provider 被禁用 / 版本不兼容）
//   阻断解析；optional 缺失只使对应 ServiceClients.client 抛
//   dependencyUnavailable，不阻断其余解析；
// - 本地/选定 Provider 不可用时绝不静默改用云端备选（激活侦察器
//   证明从未激活替代 Provider）；
// - 未声明依赖、越权账户配置与调用方策略拒绝（permissionDenied）；
// - 服务租约计入调用方 ManagedPluginScope（T07 ResourceCounter 记账）
//   且作用域关闭后归零（assertNoLeaks）；无作用域租约由宿主显式回收；
// - 原生 ServiceClient 真实调用成功（输出 schema 校验 + 类型化解码）、
//   父子操作预算不重置（startChild 裁剪）、父操作终态级联取消子操作、
//   在途服务调用取消协作停止；租约释放后拒绝新调用（resourceExpired）。
// 时间推进全部使用 T07 VirtualClock / TaskBarrier，严禁真实 Task.sleep。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 夹具常量

private enum T14Fixture {
    /// 服务契约。
    static let contract = "com.example.contract.echo"
    /// 契约方法。
    static let method = "com.example.provider.echo.upper"
    /// 本地 Provider 归属插件。
    static let providerPlugin = "com.example.provider"
    /// 本地 Provider ID。
    static let providerID = "com.example.provider.echo"
    /// 云端备选 Provider 归属插件（用于证明绝不静默切换）。
    static let altProviderPlugin = "com.example.provider-cloud"
    /// 云端备选 Provider ID。
    static let altProviderID = "com.example.provider-cloud.echo"
    /// 消费方插件。
    static let consumerPlugin = "com.example.consumer"
    /// 宿主会话。
    static let sessionID = "session-t14"
    /// 配置路由（替身）。
    static let settingsRoute = "com.example.test.general"
    /// 账户配置 ID。
    static let accountConfiguration = "acct-main"
}

/// 服务输入（契约类型）。
private struct T14ServiceInput: Codable, Sendable, Equatable {
    let text: String
}

/// 服务输出（契约类型）。
private struct T14ServiceOutput: Codable, Sendable, Equatable {
    let text: String
}

/// 输入输出 schema（受限 JSON Schema 子集）。
private enum T14Schemas {
    static let input = JSONSchema(
        types: [.object],
        properties: ["text": JSONSchema(types: [.string])],
        required: ["text"],
        additionalProperties: false
    )
    static let output = JSONSchema(
        types: [.object],
        properties: ["text": JSONSchema(types: [.string])],
        required: ["text"],
        additionalProperties: false
    )
}

// MARK: - 清单夹具

private enum T14Manifests {
    /// 生成最小完整 inProcess 清单（结构与语义校验均通过）。
    static func make(
        pluginID: String,
        requires: [(contract: String, range: String, optional: Bool)] = [],
        provides: [(contract: String, version: String, providerID: String)] = []
    ) throws -> PluginManifest {
        let requiresJSON = requires.map { requirement in
            """
              {
                "contract": "\(requirement.contract)",
                "versionRange": "\(requirement.range)",
                "optional": \(requirement.optional)
              }
            """
        }.joined(separator: ",\n")
        let providesJSON = provides.map { providing in
            """
              {
                "contract": "\(providing.contract)",
                "contractVersion": "\(providing.version)",
                "providerID": "\(providing.providerID)"
              }
            """
        }.joined(separator: ",\n")
        let json = """
        {
          "manifestVersion": 1,
          "id": "\(pluginID)",
          "name": "\(pluginID)",
          "version": "1.0.0",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": {
            "mode": "inProcess",
            "module": "T14TestModule",
            "entrySymbol": "t14_test_entry"
          },
          "requires": [\(requiresJSON)],
          "provides": [\(providesJSON)]
        }
        """
        let issues = ManifestValidator.validateManifest(json)
        XCTAssertTrue(issues.isEmpty, "夹具清单应通过校验：\(issues)")
        return try PluginManifest(json: StrictJSON.parse(json), path: .root)
    }
}

// MARK: - 运行替身

/// 回显 Provider：大写文本；可选经屏障阻塞（取消/级联测试用）。
private struct T14EchoProvider: ServiceProvider {
    let barrier: TaskBarrier?

    func invoke(
        _ input: T14ServiceInput, context: any OperationContext
    ) async throws -> T14ServiceOutput {
        try context.checkCancellation()
        if let barrier {
            try await barrier.arriveAndWait(at: "invoke")
        }
        return T14ServiceOutput(text: input.text.uppercased())
    }
}

/// Provider 模块替身：按清单 provides 绑定服务实现。
@MainActor
private struct T14ProviderModule: PluginModule {
    let contractRaw: String
    let versionRaw: String
    let barrier: TaskBarrier?

    func register(in registrar: any PluginRegistrar) throws {
        let definition = ServiceDefinition<T14ServiceInput, T14ServiceOutput>(
            contractID: try ServiceContractID(contractRaw),
            contractVersion: try SemanticVersion(parsing: versionRaw),
            methodID: try MethodID(T14Fixture.method),
            inputSchema: T14Schemas.input,
            outputSchema: T14Schemas.output,
            effect: .pure
        )
        try registrar.service(
            definition, provider: T14EchoProvider(barrier: barrier)
        )
    }
}

/// 生命周期替身：无原生资源。
@MainActor
private final class T14LifecyclePlugin: NativePlugin {
    func activate(context: any PluginContext) async throws {}
    func deactivate(reason: DeactivationReason) async {}
}

/// 激活侦察器：记录按需激活过的插件（证明绝不激活替代 Provider）。
private final class T14ActivationSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []

    func record(_ raw: String) {
        lock.lock()
        ids.append(raw)
        lock.unlock()
    }

    var recorded: [String] {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }
}

/// 操作 ID 工厂：宿主生成全局唯一操作 ID（线程安全计数）。
private final class T14OperationIDFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() throws -> OperationID {
        lock.lock()
        count += 1
        let sequence = count
        lock.unlock()
        return try OperationID("op-\(sequence)")
    }
}

/// 调用方级别拒绝策略：任何调用方都不得使用任何 Provider。
private struct T14DenyCallerPolicy: ServiceAccountPolicy {
    func authorizedConfigurationIDs(for providerID: ProviderID) async -> Set<String> {
        ["*"]
    }

    func isCallerAuthorized(
        callerPluginID: PluginID, providerID: ProviderID
    ) async -> Bool { false }
}

// MARK: - 服务栈夹具

/// 组装好的服务栈：目录、生命周期管理器、协调器与注册表。
private struct T14ServiceStack {
    let clock: VirtualClock
    let counter: ResourceCounter
    let observer: RecordingOperationObserver
    let coordinator: OperationCoordinator
    let manager: PluginLifecycleManager
    let registry: ServiceRegistry
    let catalog: PluginCatalog
    let consumerManifest: PluginManifest
    let activationSpy: T14ActivationSpy
}

@MainActor
final class DependencyResolverServiceRegistryTests: XCTestCase {
    // MARK: 夹具

    private func pid(_ raw: String) throws -> PluginID {
        try PluginID(raw)
    }

    private func consumerManifest() throws -> PluginManifest {
        try T14Manifests.make(
            pluginID: T14Fixture.consumerPlugin,
            requires: [(T14Fixture.contract, ">=1.0.0 <2.0.0", false)]
        )
    }

    private func echoDefinition() throws -> ServiceDefinition<T14ServiceInput, T14ServiceOutput> {
        ServiceDefinition<T14ServiceInput, T14ServiceOutput>(
            contractID: try ServiceContractID(T14Fixture.contract),
            contractVersion: try SemanticVersion(parsing: "1.2.0"),
            methodID: try MethodID(T14Fixture.method),
            inputSchema: T14Schemas.input,
            outputSchema: T14Schemas.output,
            effect: .pure
        )
    }

    private func echoSelection(
        providerRaw: String = T14Fixture.providerID,
        configuration: String = T14Fixture.accountConfiguration
    ) throws -> ServiceSelection {
        try ServiceSelection(
            providerID: try ProviderID(providerRaw),
            configurationID: configuration
        )
    }

    /// 组装服务栈（Provider 清单自动启用；激活按需发生）。
    private func makeStack(
        manifests: [PluginManifest],
        providerBarrier: TaskBarrier? = nil,
        isProviderAvailable: (@Sendable (ProviderID) async -> Bool)? = nil,
        accountPolicy: (any ServiceAccountPolicy)? = nil
    ) async throws -> T14ServiceStack {
        let catalog = try PluginCatalog(manifests: manifests)
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let counter = ResourceCounter()
        let observer = RecordingOperationObserver(counter: counter)
        let coordinator = OperationCoordinator(
            clock: VirtualOperationClock(clock: clock), observer: observer
        )
        let spy = T14ActivationSpy()
        let idFactory = T14OperationIDFactory()
        let environment = PluginActivationEnvironment(
            settings: SettingsDouble(
                route: try SettingsRoute(T14Fixture.settingsRoute),
                revision: 1,
                values: .object([:])
            ),
            services: ServiceClientsDouble()
        )
        let barrier = providerBarrier
        let factory: @MainActor @Sendable (PluginManifest) throws ->
            NativePluginInstance = { manifest in
            guard let providing = manifest.provides.first else {
                throw PluginError.invalidState(
                    "T14 夹具：清单未声明服务提供，无可创建实例："
                        + manifest.id.rawValue
                )
            }
            let module = T14ProviderModule(
                contractRaw: providing.contract.rawValue,
                versionRaw: providing.contractVersion.description,
                barrier: barrier
            )
            return NativePluginInstance(
                module: module, plugin: T14LifecyclePlugin()
            )
        }
        let manager = PluginLifecycleManager(
            sessionID: try SessionID(T14Fixture.sessionID),
            catalog: catalog,
            environment: environment,
            makeInstance: factory,
            scopeObserver: nil
        )
        for manifest in manifests where !manifest.provides.isEmpty {
            _ = try await manager.enable(pluginID: manifest.id)
        }
        let configuration = ServiceRegistryConfiguration(
            sessionID: try SessionID(T14Fixture.sessionID),
            catalog: catalog,
            leases: ServiceLeaseRegistry(
                nowMilliseconds: { clock.currentMilliseconds }
            ),
            operations: coordinator,
            operationIDFactory: { try idFactory.next() },
            isProviderAvailable: isProviderAvailable ?? { _ in true },
            activateProviderPlugin: { pluginID in
                spy.record(pluginID.rawValue)
                return try await manager.activateIfNeeded(pluginID: pluginID)
            },
            makeOperationContext: { identity, runtime, budget in
                try StaticOperationContext(
                    identity: identity,
                    runtime: runtime,
                    remainingBudgetMs: budget,
                    events: EventsDouble(),
                    capabilities: CapabilityDouble(
                        outcome: .success(.object([:]))
                    ),
                    resources: ResourcesDouble(),
                    settings: SettingsDouble(
                        route: try SettingsRoute(T14Fixture.settingsRoute),
                        revision: 1,
                        values: .object([:])
                    )
                )
            },
            accountPolicy: accountPolicy ?? AllowListServiceAccountPolicy.allowAll()
        )
        let consumer = manifests.first { !$0.requires.isEmpty } ?? manifests[0]
        return T14ServiceStack(
            clock: clock,
            counter: counter,
            observer: observer,
            coordinator: coordinator,
            manager: manager,
            registry: ServiceRegistry(configuration: configuration),
            catalog: catalog,
            consumerManifest: consumer,
            activationSpy: spy
        )
    }

    // MARK: 断言辅助

    private func assertKind(
        _ error: Error, _ kind: PlatformErrorKind, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let pluginError = error as? PluginError else {
            XCTFail("\(message)：非 PluginError：\(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(pluginError.kind, kind, "\(message)：\(pluginError)", file: file, line: line)
    }

    private func cyclePath(of error: PluginError) -> [String]? {
        guard case .object(let object) = error.details,
            case .array(let items) = object["cycle"] else {
            return nil
        }
        return items.compactMap { item in
            if case .string(let raw) = item { return raw }
            return nil
        }
    }

    // MARK: DAG 拓扑启动序与逆序停止

    func testPlanProducesTopologicalStartupOrderAndReversedShutdownOrder() throws {
        let providerC = try T14Manifests.make(
            pluginID: "svc.c",
            provides: [("com.example.contract.cb", "1.0.0", "svc.c.echo")]
        )
        let providerB = try T14Manifests.make(
            pluginID: "svc.b",
            requires: [("com.example.contract.cb", ">=1.0.0 <2.0.0", false)],
            provides: [("com.example.contract.ca", "1.0.0", "svc.b.echo")]
        )
        let consumerA = try T14Manifests.make(
            pluginID: "app.a",
            requires: [("com.example.contract.ca", ">=1.0.0 <2.0.0", false)]
        )
        let catalog = try PluginCatalog(manifests: [consumerA, providerB, providerC])
        let resolver = DependencyResolver(catalog: catalog)
        let plan = try resolver.plan(enabledPluginIDs: [
            try pid("app.a"), try pid("svc.b"), try pid("svc.c")
        ])
        // 被依赖者先启动；逆序停止（消费者先于必需提供者停止）。
        XCTAssertEqual(plan.startupOrder.map(\.rawValue), ["svc.c", "svc.b", "app.a"])
        XCTAssertEqual(plan.shutdownOrder.map(\.rawValue), ["app.a", "svc.b", "svc.c"])
        XCTAssertEqual(plan.orderingEdges.count, 2)
        XCTAssertEqual(plan.edges.count, 2)
        // ServiceRegistry 便捷入口一致。
        let registry = ServiceRegistry(configuration: try makeConfiguration(catalog: catalog))
        XCTAssertEqual(
            try registry.startupOrder(
                enabledPluginIDs: [try pid("app.a"), try pid("svc.b"), try pid("svc.c")]
            ).map(\.rawValue),
            ["svc.c", "svc.b", "app.a"]
        )
        XCTAssertEqual(
            try registry.shutdownOrder(
                enabledPluginIDs: [try pid("app.a"), try pid("svc.b"), try pid("svc.c")]
            ).map(\.rawValue),
            ["app.a", "svc.b", "svc.c"]
        )
    }

    /// 最小配置（仅解析用；租约与操作依赖注入最小实现）。
    private func makeConfiguration(catalog: PluginCatalog) throws -> ServiceRegistryConfiguration {
        let clock = VirtualClock()
        let idFactory = T14OperationIDFactory()
        return ServiceRegistryConfiguration(
            sessionID: try SessionID(T14Fixture.sessionID),
            catalog: catalog,
            leases: ServiceLeaseRegistry(
                nowMilliseconds: { clock.currentMilliseconds }
            ),
            operations: OperationCoordinator(
                clock: VirtualOperationClock(clock: clock)
            ),
            operationIDFactory: { try idFactory.next() },
            isProviderAvailable: { _ in true },
            activateProviderPlugin: { _ in
                throw PluginError.invalidState("解析用最小配置不激活插件")
            },
            makeOperationContext: { _, _, _ in
                throw PluginError.invalidState("解析用最小配置不产生操作上下文")
            },
            accountPolicy: AllowListServiceAccountPolicy.allowAll()
        )
    }

    func testOptionalAvailableDependencyRecordedButNotOrdered() throws {
        let providerC = try T14Manifests.make(
            pluginID: "svc.c",
            provides: [("com.example.contract.cb", "1.0.0", "svc.c.echo")]
        )
        let providerB = try T14Manifests.make(
            pluginID: "svc.b",
            provides: [("com.example.contract.ca", "1.0.0", "svc.b.echo")]
        )
        let consumerA = try T14Manifests.make(
            pluginID: "app.a",
            requires: [
                ("com.example.contract.ca", ">=1.0.0 <2.0.0", false),
                ("com.example.contract.cb", ">=1.0.0 <2.0.0", true)
            ]
        )
        let catalog = try PluginCatalog(manifests: [consumerA, providerB, providerC])
        let plan = try DependencyResolver(catalog: catalog).plan(
            enabledPluginIDs: [try pid("app.a"), try pid("svc.b"), try pid("svc.c")]
        )
        // 可选依赖可用时记录为解析边，但不参与排序与环检测。
        XCTAssertEqual(plan.edges.count, 2)
        XCTAssertEqual(plan.edges.filter(\.isOptional).count, 1)
        XCTAssertEqual(plan.orderingEdges.count, 1)
        XCTAssertEqual(plan.orderingEdges.first?.consumerPluginID.rawValue, "app.a")
        XCTAssertEqual(plan.orderingEdges.first?.providerPluginID.rawValue, "svc.b")
        // 可选提供方不施加顺序约束：app.a 只等待必需提供者 svc.b，
        // 可先于可选提供方 svc.c 启动；就绪序按 PluginID 排序保证确定性。
        XCTAssertEqual(plan.startupOrder.map(\.rawValue), ["svc.b", "app.a", "svc.c"])
    }

    // MARK: 环检测

    func testSelfLoopRejected() throws {
        let selfLoop = try T14Manifests.make(
            pluginID: "com.example.self",
            requires: [("com.example.contract.ca", ">=1.0.0 <2.0.0", false)],
            provides: [("com.example.contract.ca", "1.0.0", "com.example.self.echo")]
        )
        let catalog = try PluginCatalog(manifests: [selfLoop])
        do {
            _ = try DependencyResolver(catalog: catalog).plan(
                enabledPluginIDs: [try pid("com.example.self")]
            )
            XCTFail("自环依赖应被拒绝")
        } catch {
            assertKind(error, .invalidState, "自环依赖应抛 invalidState")
            if let pluginError = error as? PluginError {
                XCTAssertEqual(cyclePath(of: pluginError), [
                    "com.example.self", "com.example.self"
                ])
            }
        }
    }

    func testMultiNodeCycleRejected() throws {
        let pluginA = try T14Manifests.make(
            pluginID: "com.example.a",
            requires: [("com.example.contract.cb", ">=1.0.0 <2.0.0", false)],
            provides: [("com.example.contract.ca", "1.0.0", "com.example.a.echo")]
        )
        let pluginB = try T14Manifests.make(
            pluginID: "com.example.b",
            requires: [("com.example.contract.ca", ">=1.0.0 <2.0.0", false)],
            provides: [("com.example.contract.cb", "1.0.0", "com.example.b.echo")]
        )
        let catalog = try PluginCatalog(manifests: [pluginA, pluginB])
        do {
            _ = try DependencyResolver(catalog: catalog).plan(
                enabledPluginIDs: [try pid("com.example.a"), try pid("com.example.b")]
            )
            XCTFail("多跳循环依赖应被拒绝")
        } catch {
            assertKind(error, .invalidState, "循环依赖应抛 invalidState")
            if let pluginError = error as? PluginError {
                let cycle = try XCTUnwrap(cyclePath(of: pluginError), "应携带环路径")
                XCTAssertEqual(cycle.count, 3, "环路径首尾相接：\(cycle)")
                XCTAssertEqual(cycle.first, cycle.last, "闭环路径首尾一致")
            }
        }
    }

    // MARK: required 缺失阻断

    func testRequiredDependencyMissingBlocksResolution() throws {
        let consumer = try consumerManifest()
        // 1) 目录中完全没有 Provider。
        let emptyCatalog = try PluginCatalog(manifests: [consumer])
        do {
            _ = try DependencyResolver(catalog: emptyCatalog).plan(
                enabledPluginIDs: [try pid(T14Fixture.consumerPlugin)]
            )
            XCTFail("必需依赖缺失应阻断解析")
        } catch {
            assertKind(error, .dependencyUnavailable, "缺失依赖应抛 dependencyUnavailable")
        }

        // 2) Provider 已登记但被禁用（不在启用集合内）。
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let fullCatalog = try PluginCatalog(manifests: [consumer, provider])
        do {
            _ = try DependencyResolver(catalog: fullCatalog).plan(
                enabledPluginIDs: [try pid(T14Fixture.consumerPlugin)]
            )
            XCTFail("Provider 被禁用时应阻断解析")
        } catch {
            assertKind(error, .dependencyUnavailable, "禁用 Provider 应视为不可用")
        }

        // 3) Provider 版本与声明范围不兼容。
        let incompatible = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "2.0.0", T14Fixture.providerID)]
        )
        let incompatibleCatalog = try PluginCatalog(manifests: [consumer, incompatible])
        do {
            _ = try DependencyResolver(catalog: incompatibleCatalog).plan(
                enabledPluginIDs: [
                    try pid(T14Fixture.consumerPlugin), try pid(T14Fixture.providerPlugin)
                ]
            )
            XCTFail("版本不兼容应阻断解析")
        } catch {
            assertKind(error, .dependencyUnavailable, "版本不兼容应抛 dependencyUnavailable")
        }
    }

    func testEnabledSetWithUnknownPluginRejected() throws {
        let consumer = try consumerManifest()
        let catalog = try PluginCatalog(manifests: [consumer])
        do {
            _ = try DependencyResolver(catalog: catalog).plan(
                enabledPluginIDs: [try pid("com.example.unknown")]
            )
            XCTFail("启用集合包含未登记插件应被拒绝")
        } catch {
            assertKind(error, .invalidState, "未登记插件应抛 invalidState")
        }
    }

    // MARK: optional 缺失只影响相应客户端

    func testOptionalMissingDoesNotBlockPlanButClientThrows() async throws {
        // 可选依赖缺失：解析成功、无边、不阻断。
        let consumer = try T14Manifests.make(
            pluginID: T14Fixture.consumerPlugin,
            requires: [(T14Fixture.contract, ">=1.0.0 <2.0.0", true)]
        )
        let catalog = try PluginCatalog(manifests: [consumer])
        let plan = try DependencyResolver(catalog: catalog).plan(
            enabledPluginIDs: [try pid(T14Fixture.consumerPlugin)]
        )
        XCTAssertTrue(plan.edges.isEmpty, "可选缺失不产生边")
        XCTAssertEqual(plan.startupOrder.map(\.rawValue), [T14Fixture.consumerPlugin])

        // 对应 ServiceClients.client 抛 dependencyUnavailable。
        let stack = try await makeStack(manifests: [consumer])
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest
        ))
        do {
            _ = try await clients.client(
                for: try echoSelection(), definition: try echoDefinition()
            )
            XCTFail("可选依赖缺失时对应客户端解析应失败")
        } catch {
            assertKind(error, .dependencyUnavailable, "可选缺失应抛 dependencyUnavailable")
        }
    }

    // MARK: 绝不静默切换 Provider

    func testUnavailableSelectedProviderNeverFallsBackToCloudAlternative() async throws {
        let consumer = try consumerManifest()
        let localProvider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let cloudProvider = try T14Manifests.make(
            pluginID: T14Fixture.altProviderPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.altProviderID)]
        )
        let stack = try await makeStack(
            manifests: [consumer, localProvider, cloudProvider],
            // 本地 Provider 不可用；云端备选可用。
            isProviderAvailable: { providerID in
                providerID.rawValue != T14Fixture.providerID
            }
        )
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest
        ))
        do {
            _ = try await clients.client(
                for: try echoSelection(), definition: try echoDefinition()
            )
            XCTFail("选定 Provider 不可用应拒绝解析")
        } catch {
            assertKind(error, .dependencyUnavailable, "不可用应抛 dependencyUnavailable")
        }
        // 绝不静默改用云端备选：激活侦察器必须为空。
        XCTAssertTrue(
            stack.activationSpy.recorded.isEmpty,
            "不得激活替代 Provider：\(stack.activationSpy.recorded)"
        )
    }

    // MARK: 越权调用拒绝

    func testUndeclaredDependencyRejected() async throws {
        // 调用方清单未声明该契约依赖。
        let caller = try T14Manifests.make(pluginID: T14Fixture.consumerPlugin)
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let stack = try await makeStack(manifests: [caller, provider])
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest
        ))
        do {
            _ = try await clients.client(
                for: try echoSelection(), definition: try echoDefinition()
            )
            XCTFail("未声明依赖的调用应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "未声明依赖应抛 permissionDenied")
        }
        XCTAssertTrue(stack.activationSpy.recorded.isEmpty, "拒绝前不得激活 Provider")
    }

    func testUnauthorizedAccountConfigurationRejected() async throws {
        let consumer = try consumerManifest()
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let policy = AllowListServiceAccountPolicy(allowLists: [
            try ProviderID(T14Fixture.providerID): ["acct-other"]
        ])
        let stack = try await makeStack(
            manifests: [consumer, provider], accountPolicy: policy
        )
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest
        ))
        do {
            _ = try await clients.client(
                for: try echoSelection(), definition: try echoDefinition()
            )
            XCTFail("越权账户配置的调用应被拒绝")
        } catch {
            assertKind(error, .permissionDenied, "非法账户应抛 permissionDenied")
        }
        XCTAssertTrue(stack.activationSpy.recorded.isEmpty, "拒绝前不得激活 Provider")
    }

    func testCallerLevelPolicyRejection() async throws {
        let consumer = try consumerManifest()
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let stack = try await makeStack(
            manifests: [consumer, provider], accountPolicy: T14DenyCallerPolicy()
        )
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest
        ))
        do {
            _ = try await clients.client(
                for: try echoSelection(), definition: try echoDefinition()
            )
            XCTFail("调用方策略拒绝应生效")
        } catch {
            assertKind(error, .permissionDenied, "调用方无权应抛 permissionDenied")
        }
    }

    // MARK: 服务租约与作用域绑定

    func testLeaseTrackedInCallerScopeAndReleasedOnClose() async throws {
        let consumer = try consumerManifest()
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let counter = ResourceCounter()
        let scope = ManagedPluginScope(observer: CounterScopeObserver(counter: counter))
        let stack = try await makeStack(manifests: [consumer, provider])
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest,
            scope: scope
        ))
        _ = try await clients.client(
            for: try echoSelection(), definition: try echoDefinition()
        )

        // 租约计入注册表与调用方作用域（T07 ResourceCounter 记账）。
        XCTAssertEqual(stack.registry.leaseCount, 1)
        let trackedTokens = await scope.trackedTokenCount
        XCTAssertEqual(trackedTokens, 1)
        XCTAssertEqual(counter.activeCount(.lease), 1)
        let records = stack.registry.leases(forConsumer: try pid(T14Fixture.consumerPlugin))
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.providerID.rawValue, T14Fixture.providerID)
        XCTAssertEqual(records.first?.configurationID, T14Fixture.accountConfiguration)
        XCTAssertEqual(records.first?.contractID.rawValue, T14Fixture.contract)

        // 作用域关闭：租约统一回收并归零（无泄漏）。
        let report = await scope.closeWithReport()
        XCTAssertTrue(report.isClean, "关闭报告应干净：\(report)")
        XCTAssertEqual(stack.registry.leaseCount, 0)
        XCTAssertEqual(counter.activeCount(.lease), 0)
        try counter.assertNoLeaks()

        // 关闭后拒绝新增资源：再次解析抛 invalidState。
        do {
            _ = try await clients.client(
                for: try echoSelection(), definition: try echoDefinition()
            )
            XCTFail("已关闭作用域应拒绝登记新租约")
        } catch {
            assertKind(error, .invalidState, "关闭后应拒绝新增租约")
        }
        try counter.assertNoLeaks()
    }

    func testLeaseWithoutScopeReleasedByHostOnStop() async throws {
        let consumer = try consumerManifest()
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let stack = try await makeStack(manifests: [consumer, provider])
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest
        ))
        _ = try await clients.client(
            for: try echoSelection(), definition: try echoDefinition()
        )
        XCTAssertEqual(stack.registry.leaseCount, 1)
        // 宿主按停止顺序显式回收无作用域租约。
        let released = stack.registry.releaseLeases(
            forConsumer: try pid(T14Fixture.consumerPlugin)
        )
        XCTAssertEqual(released.count, 1)
        XCTAssertEqual(stack.registry.leaseCount, 0)
        XCTAssertTrue(
            stack.registry.releaseLeases(
                forConsumer: try pid(T14Fixture.consumerPlugin)
            ).isEmpty,
            "重复回收幂等"
        )
    }

    // MARK: 原生 ServiceClient 真实调用

    func testNativeServiceClientRealCallSucceeds() async throws {
        let consumer = try consumerManifest()
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let stack = try await makeStack(manifests: [consumer, provider])
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest
        ))
        let client = try await clients.client(
            for: try echoSelection(), definition: try echoDefinition()
        )
        let call = try await client.start(
            T14ServiceInput(text: "hello mactool"),
            options: try CallOptions(requestedTotalBudgetMs: 5_000)
        )
        let output = try await call.result()
        XCTAssertEqual(output, T14ServiceOutput(text: "HELLO MACTOOL"))

        // 唯一成功终态已提交，注册表无活跃操作，资源归零。
        XCTAssertEqual(stack.observer.firstCommitted()?.status, .succeeded)
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0)
        try stack.counter.assertNoLeaks()

        // 解析产生的租约仍然活跃，宿主显式回收后归零。
        XCTAssertEqual(stack.registry.leaseCount, 1)
        stack.registry.releaseLeases(forConsumer: try pid(T14Fixture.consumerPlugin))
        XCTAssertEqual(stack.registry.leaseCount, 0)
    }

    func testChildOperationBudgetClippedNotReset() async throws {
        let consumer = try consumerManifest()
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let stack = try await makeStack(manifests: [consumer, provider])
        let parent: ManagedOperation<String> = try stack.coordinator.start(
            operationID: try OperationID("op-parent"),
            pluginID: try pid(T14Fixture.consumerPlugin),
            generation: try GenerationID("gen-parent"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest,
            parentOperationID: try OperationID("op-parent")
        ))
        let client = try await clients.client(
            for: try echoSelection(), definition: try echoDefinition()
        )
        let call = try await client.start(
            T14ServiceInput(text: "clip"),
            // 申请 30 秒：子操作必须被父操作剩余预算裁剪，绝不重置。
            options: try CallOptions(requestedTotalBudgetMs: 30_000)
        )
        let output = try await call.result()
        XCTAssertEqual(output, T14ServiceOutput(text: "CLIP"))

        let childSnapshots = stack.observer.startedSnapshots().filter {
            $0.parentOperationID?.rawValue == "op-parent"
        }
        XCTAssertEqual(childSnapshots.count, 1)
        let child = try XCTUnwrap(childSnapshots.first)
        XCTAssertEqual(child.grantedBudgetMilliseconds, 10_000, "预算不重置，被父裁剪")
        XCTAssertEqual(child.deadlineMilliseconds, 10_000)
        XCTAssertEqual(child.pluginID.rawValue, T14Fixture.providerPlugin, "子操作归属 Provider")
        XCTAssertEqual(child.generation.rawValue, "gen-1", "子操作归属 Provider 代次")

        parent.complete("done")
        stack.registry.releaseLeases(forConsumer: try pid(T14Fixture.consumerPlugin))
        XCTAssertEqual(stack.registry.leaseCount, 0)
        try stack.counter.assertNoLeaks()
    }

    func testParentTerminalCancelsInFlightChildOperation() async throws {
        let consumer = try consumerManifest()
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let barrier = TaskBarrier(name: "t14-parent-cancel")
        let stack = try await makeStack(
            manifests: [consumer, provider], providerBarrier: barrier
        )
        let parent: ManagedOperation<String> = try stack.coordinator.start(
            operationID: try OperationID("op-parent"),
            pluginID: try pid(T14Fixture.consumerPlugin),
            generation: try GenerationID("gen-parent"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest,
            parentOperationID: try OperationID("op-parent")
        ))
        let client = try await clients.client(
            for: try echoSelection(), definition: try echoDefinition()
        )
        let call = try await client.start(
            T14ServiceInput(text: "cascade"),
            options: try CallOptions(requestedTotalBudgetMs: 5_000)
        )
        // Provider 已进入调用（阻塞在屏障），子操作在途。
        try await barrier.waitForArrivals(1, at: "invoke")

        // 父操作提交终态 → 子操作被级联取消（只读类别 → cancelled）。
        _ = parent.cancel(reason: "宿主取消父操作")
        XCTAssertEqual(parent.terminalStatus, .cancelled)
        do {
            _ = try await call.result()
            XCTFail("被级联取消的子操作应抛错")
        } catch {
            assertKind(error, .cancelled, "子操作应级联取消")
            if let pluginError = error as? PluginError {
                XCTAssertEqual(pluginError.outcome, .none)
            }
        }
        try stack.counter.assertNoLeaks()
        // 放行屏障，解除阻塞的 Provider 任务（迟到结果会被忽略）。
        barrier.release(phase: "invoke")
        stack.registry.releaseLeases(forConsumer: try pid(T14Fixture.consumerPlugin))
    }

    func testCancelStopsInFlightServiceCall() async throws {
        let consumer = try consumerManifest()
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let barrier = TaskBarrier(name: "t14-call-cancel")
        let stack = try await makeStack(
            manifests: [consumer, provider], providerBarrier: barrier
        )
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest
        ))
        let client = try await clients.client(
            for: try echoSelection(), definition: try echoDefinition()
        )
        let call = try await client.start(
            T14ServiceInput(text: "cancel-me"),
            options: try CallOptions(requestedTotalBudgetMs: 5_000)
        )
        try await barrier.waitForArrivals(1, at: "invoke")

        // 取消确认不是终态；随后执行任务协作停止并提交取消终态。
        let ack = try await call.cancel()
        XCTAssertEqual(ack, .accepted)
        XCTAssertEqual(stack.observer.cancellationRequestCount(), 1)
        do {
            _ = try await call.result()
            XCTFail("被取消的调用应抛错")
        } catch {
            assertKind(error, .cancelled, "取消应产生 cancelled 终态")
            if let pluginError = error as? PluginError {
                XCTAssertEqual(pluginError.outcome, .none)
            }
        }
        let committed = try XCTUnwrap(stack.observer.firstCommitted())
        XCTAssertEqual(committed.status, .cancelled)
        try stack.counter.assertNoLeaks()
        stack.registry.releaseLeases(forConsumer: try pid(T14Fixture.consumerPlugin))
    }

    func testStartAfterLeaseReleaseThrowsResourceExpired() async throws {
        let consumer = try consumerManifest()
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let stack = try await makeStack(manifests: [consumer, provider])
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest
        ))
        let client = try await clients.client(
            for: try echoSelection(), definition: try echoDefinition()
        )
        // 宿主回收租约（作用域关闭的等价路径）。
        stack.registry.releaseLeases(forConsumer: try pid(T14Fixture.consumerPlugin))
        do {
            _ = try await client.start(
                T14ServiceInput(text: "late"),
                options: try CallOptions(requestedTotalBudgetMs: 5_000)
            )
            XCTFail("租约释放后应拒绝新调用")
        } catch {
            assertKind(error, .resourceExpired, "租约释放后应抛 resourceExpired")
        }
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0)
        try stack.counter.assertNoLeaks()
    }

    func testInvalidServiceInputRejectedBeforeOperationCreation() async throws {
        let consumer = try consumerManifest()
        let provider = try T14Manifests.make(
            pluginID: T14Fixture.providerPlugin,
            provides: [(T14Fixture.contract, "1.2.0", T14Fixture.providerID)]
        )
        let stack = try await makeStack(manifests: [consumer, provider])
        let clients = stack.registry.clients(for: ServiceCallerContext(
            pluginID: try pid(T14Fixture.consumerPlugin),
            manifest: stack.consumerManifest
        ))
        // 定义携带会编码出额外字段的输入类型；契约 schema 只允许 text，
        // 因此校验在创建操作前拒绝。
        let definition = ServiceDefinition<T14ExtraFieldInput, T14ServiceOutput>(
            contractID: try ServiceContractID(T14Fixture.contract),
            contractVersion: try SemanticVersion(parsing: "1.2.0"),
            methodID: try MethodID(T14Fixture.method),
            inputSchema: T14Schemas.input,
            outputSchema: T14Schemas.output,
            effect: .pure
        )
        let client = try await clients.client(
            for: try echoSelection(), definition: definition
        )
        do {
            let call = try await client.start(
                T14ExtraFieldInput(text: "x"),
                options: try CallOptions(requestedTotalBudgetMs: 5_000)
            )
            _ = try await call.result()
            XCTFail("非法输入应被拒绝")
        } catch {
            assertKind(error, .invalidState, "非法输入应抛 invalidState")
        }
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0)
        try stack.counter.assertNoLeaks()
    }
}

/// 非法输入替身：编码为携带 schema 未声明额外字段的 JSON。
private struct T14ExtraFieldInput: Codable, Sendable, Equatable {
    let text: String

    private enum CodingKeys: String, CodingKey {
        case text
        case extra
    }

    init(text: String) {
        self.text = text
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(1, forKey: .extra)
    }
}
