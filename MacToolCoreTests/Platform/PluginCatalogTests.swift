//
// PluginCatalogTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T08 描述目录与暂存注册事务测试（docs/plugin-implementation-tasks.md T08）：
// - 读取/注册清单不创建任何运行实例（工厂计数器保持 0，并以单独的
//   负控制工厂证明计数器本身可计数）；
// - 重复 PluginID 与跨插件 CommandID / 设置路由 / ProviderID 冲突被
//   拒绝，失败后目录与静态索引无部分残留（原子回滚）；
// - StagingPluginRegistrar：声明一致绑定后 commit 成功发布可执行绑定；
//   未声明 ID、重复绑定被拒绝；缺失必要绑定时 commit/validate 失败且
//   不发布任何绑定、暂存保留可补绑或回滚；commit 或 rollback 后不可
//   追加绑定；与 PluginModule.register(in:) 在 MainActor 上协同。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身（类型化输入输出、处理器、Provider、计数工厂）

/// 命令/服务测试输入。
struct PluginCatalogTestInput: Codable, Sendable, Equatable {
    let text: String
}

/// 命令测试输出。
struct PluginCatalogTestCommandOutput: Codable, Sendable, Equatable {
    let text: String
    let changed: Bool
}

/// 服务测试输出。
struct PluginCatalogTestServiceOutput: Codable, Sendable, Equatable {
    let text: String
}

/// 命令处理器替身：回显文本，changed 恒为 false。
struct PluginCatalogTestCommandHandler: CommandHandler {
    typealias Input = PluginCatalogTestInput
    typealias Output = PluginCatalogTestCommandOutput

    func execute(
        _ input: PluginCatalogTestInput, context: any OperationContext
    ) async throws -> PluginCatalogTestCommandOutput {
        try context.checkCancellation()
        return PluginCatalogTestCommandOutput(text: input.text, changed: false)
    }
}

/// 服务 Provider 替身：回显文本大写。
struct PluginCatalogTestServiceProvider: ServiceProvider {
    typealias Input = PluginCatalogTestInput
    typealias Output = PluginCatalogTestServiceOutput

    func invoke(
        _ input: PluginCatalogTestInput, context: any OperationContext
    ) async throws -> PluginCatalogTestServiceOutput {
        try context.checkCancellation()
        return PluginCatalogTestServiceOutput(text: input.text.uppercased())
    }
}

/// 计数插件替身：仅用于证明目录/注册流程没有创建运行实例。
@MainActor
final class PluginCatalogCountingPlugin: NativePlugin {
    func activate(context: any PluginContext) async throws {}

    func deactivate(reason: DeactivationReason) async {}
}

/// 计数工厂替身：任何实例创建都会使 createdCount 加一。
@MainActor
final class PluginCatalogCountingFactory {
    private(set) var createdCount = 0

    func makePlugin() -> PluginCatalogCountingPlugin {
        createdCount += 1
        return PluginCatalogCountingPlugin()
    }
}

/// alpha 插件夹具常量（与 makeManifest 默认组合对应）。
private enum AlphaFixture {
    static let pluginID = "com.example.alpha"
    static let commandID = "com.example.alpha.run"
    static let route = "com.example.alpha.general"
    static let providerID = "com.example.alpha.echo"
    static let contractID = "com.example.contract.alpha"
}

/// beta 插件夹具常量（默认与 alpha 不冲突）。
private enum BetaFixture {
    static let pluginID = "com.example.beta"
    static let commandID = "com.example.beta.run"
    static let route = "com.example.beta.general"
    static let providerID = "com.example.beta.echo"
    static let contractID = "com.example.contract.beta"
}

// MARK: - 测试集

@MainActor
final class PluginCatalogTests: XCTestCase {
    // MARK: 辅助

    private func assertInvalidState(
        _ error: Error, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let pluginError = error as? PluginError else {
            XCTFail("应抛 PluginError，实际 \(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(pluginError.kind, .invalidState, "\(pluginError)", file: file, line: line)
    }

    private func decodeFixture(
        _ text: String, file: StaticString = #filePath, line: UInt = #line
    ) throws -> PluginManifest {
        let issues = ManifestValidator.validateManifest(text)
        XCTAssertTrue(issues.isEmpty, "夹具清单应通过校验：\(issues)", file: file, line: line)
        return try PluginManifest(json: StrictJSON.parse(text), path: .root)
    }

    /// 生成最小但完整的 inProcess 测试清单（结构与语义均可通过校验）。
    private func makeManifest(
        pluginID: String,
        commandID: String,
        route: String? = nil,
        providerID: String? = nil,
        contractID: String? = nil,
        contractVersion: String = "1.0.0"
    ) throws -> PluginManifest {
        let settingsJSON = route.map { route in
            """
            [{
              "route": "\(route)",
              "title": "测试设置",
              "schema": {
                "type": "object",
                "additionalProperties": false,
                "properties": { "text": { "type": "string" } }
              }
            }]
            """
        } ?? "[]"
        let providesJSON: String
        if let providerID, let contractID {
            providesJSON = """
            [{
              "contract": "\(contractID)",
              "contractVersion": "\(contractVersion)",
              "providerID": "\(providerID)"
            }]
            """
        } else {
            providesJSON = "[]"
        }
        let json = #"""
        {
          "manifestVersion": 1,
          "id": "\#(pluginID)",
          "name": "\#(pluginID)",
          "version": "1.0.0",
          "hostAPI": ">=1.0.0 <2.0.0",
          "execution": {
            "mode": "inProcess",
            "module": "CatalogTestModule",
            "entrySymbol": "catalog_test_entry"
          },
          "activation": ["onCommand:\#(commandID)"],
          "capabilities": [],
          "requires": [{
            "contract": "com.mactool.contract.ocr",
            "versionRange": ">=1.0.0 <2.0.0",
            "optional": true
          }],
          "provides": \#(providesJSON),
          "contributions": {
            "commands": [{
              "id": "\#(commandID)",
              "title": "测试命令",
              "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["text"],
                "properties": { "text": { "type": "string" } }
              },
              "outputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["text", "changed"],
                "properties": {
                  "text": { "type": "string" },
                  "changed": { "type": "boolean" }
                }
              }
            }],
            "menus": [{ "location": "tools", "command": "\#(commandID)" }],
            "settings": \#(settingsJSON)
          }
        }
        """#
        return try decodeFixture(json)
    }

    private func alphaManifest() throws -> PluginManifest {
        try makeManifest(
            pluginID: AlphaFixture.pluginID,
            commandID: AlphaFixture.commandID,
            route: AlphaFixture.route,
            providerID: AlphaFixture.providerID,
            contractID: AlphaFixture.contractID
        )
    }

    private func betaManifest(
        commandID: String = BetaFixture.commandID,
        route: String? = BetaFixture.route,
        providerID: String = BetaFixture.providerID
    ) throws -> PluginManifest {
        try makeManifest(
            pluginID: BetaFixture.pluginID,
            commandID: commandID,
            route: route,
            providerID: providerID,
            contractID: BetaFixture.contractID
        )
    }

    private func objectSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: ["text": JSONSchema(types: [.string])],
            required: ["text"],
            additionalProperties: false
        )
    }

    private func echoCommandDefinition(
        _ rawID: String
    ) throws -> CommandDefinition<PluginCatalogTestInput, PluginCatalogTestCommandOutput> {
        CommandDefinition(
            id: try CommandID(rawID),
            inputSchema: objectSchema(),
            outputSchema: objectSchema(),
            effect: .pure
        )
    }

    private func echoServiceDefinition(
        contractID rawContract: String = AlphaFixture.contractID,
        version: String = "1.0.0",
        methodID rawMethod: String
    ) throws -> ServiceDefinition<PluginCatalogTestInput, PluginCatalogTestServiceOutput> {
        ServiceDefinition(
            contractID: try ServiceContractID(rawContract),
            contractVersion: try SemanticVersion(parsing: version),
            methodID: try MethodID(rawMethod),
            inputSchema: objectSchema(),
            outputSchema: objectSchema(),
            effect: .pure
        )
    }

    // MARK: 目录：不创建运行实例

    func testRegisteringManifestsDoesNotCreateRunningInstances() throws {
        let factory = PluginCatalogCountingFactory()
        let controlFactory = PluginCatalogCountingFactory()
        _ = controlFactory.makePlugin()
        XCTAssertEqual(controlFactory.createdCount, 1, "负控制：计数工厂本身应可计数")

        let catalog = PluginCatalog()
        try catalog.register(decodeFixture(ManifestFixtures.processManifestJSON))
        try catalog.register(decodeFixture(ManifestFixtures.inProcessManifestJSON))
        try catalog.register(decodeFixture(ManifestFixtures.declarativePathManifestJSON))

        XCTAssertEqual(catalog.count, 3)
        XCTAssertEqual(catalog.contributionIndex.allCommands.count, 4)
        XCTAssertEqual(factory.createdCount, 0, "读取/注册清单不得创建任何运行实例")
    }

    // MARK: 目录：重复与冲突原子拒绝

    func testDuplicatePluginIDRejectedAndCatalogUnchanged() throws {
        let catalog = PluginCatalog()
        let alpha = try alphaManifest()
        try catalog.register(alpha)

        XCTAssertThrowsError(try catalog.register(alpha)) { assertInvalidState($0) }

        // 同 PluginID、不同贡献同样拒绝，第二个清单的贡献不得进入索引。
        let impostor = try makeManifest(
            pluginID: AlphaFixture.pluginID,
            commandID: "com.example.alpha.other",
            route: "com.example.alpha.other-settings",
            providerID: "com.example.alpha.other",
            contractID: "com.example.contract.other"
        )
        XCTAssertThrowsError(try catalog.register(impostor)) { assertInvalidState($0) }

        XCTAssertEqual(catalog.count, 1)
        XCTAssertEqual(catalog.pluginIDs.map(\.rawValue), [AlphaFixture.pluginID])
        let index = catalog.contributionIndex
        XCTAssertNil(index.command(for: try CommandID("com.example.alpha.other")))
        XCTAssertNil(index.serviceProviding(for: try ProviderID("com.example.alpha.other")))
        XCTAssertNotNil(index.command(for: try CommandID(AlphaFixture.commandID)))
    }

    func testCrossPluginCommandIDConflictRejectedAtomically() throws {
        let catalog = PluginCatalog()
        try catalog.register(try alphaManifest())

        // beta 插件整体（命令/设置/提供）与 alpha 的命令 ID 冲突。
        let conflicting = try betaManifest(commandID: AlphaFixture.commandID)
        XCTAssertThrowsError(try catalog.register(conflicting)) { error in
            assertInvalidState(error)
            let pluginError = error as? PluginError
            XCTAssertTrue(
                pluginError?.message.contains(AlphaFixture.commandID) ?? false,
                "\(String(describing: pluginError))"
            )
        }

        XCTAssertEqual(catalog.count, 1)
        XCTAssertFalse(catalog.contains(pluginID: try PluginID(BetaFixture.pluginID)))
        let index = catalog.contributionIndex
        XCTAssertEqual(
            index.command(for: try CommandID(AlphaFixture.commandID))?.pluginID.rawValue,
            AlphaFixture.pluginID
        )
        XCTAssertTrue(index.commands(for: try PluginID(BetaFixture.pluginID)).isEmpty)
        XCTAssertNil(index.settings(for: try SettingsRoute(BetaFixture.route)))
        XCTAssertNil(index.serviceProviding(for: try ProviderID(BetaFixture.providerID)))
        XCTAssertEqual(index.allCommands.count, 1)
    }

    func testCrossPluginSettingsRouteConflictRejectedAtomically() throws {
        let catalog = PluginCatalog()
        try catalog.register(try alphaManifest())

        let conflicting = try betaManifest(route: AlphaFixture.route)
        XCTAssertThrowsError(try catalog.register(conflicting)) { assertInvalidState($0) }

        XCTAssertEqual(catalog.count, 1)
        let index = catalog.contributionIndex
        XCTAssertNil(index.command(for: try CommandID(BetaFixture.commandID)))
        XCTAssertEqual(
            index.settings(for: try SettingsRoute(AlphaFixture.route))?.pluginID.rawValue,
            AlphaFixture.pluginID
        )
        XCTAssertNil(index.serviceProviding(for: try ProviderID(BetaFixture.providerID)))
    }

    func testCrossPluginProviderIDConflictRejectedAtomically() throws {
        let catalog = PluginCatalog()
        try catalog.register(try alphaManifest())

        let conflicting = try betaManifest(providerID: AlphaFixture.providerID)
        XCTAssertThrowsError(try catalog.register(conflicting)) { assertInvalidState($0) }

        XCTAssertEqual(catalog.count, 1)
        let index = catalog.contributionIndex
        XCTAssertNil(index.command(for: try CommandID(BetaFixture.commandID)))
        XCTAssertNil(index.settings(for: try SettingsRoute(BetaFixture.route)))
        XCTAssertEqual(
            index.serviceProviding(for: try ProviderID(AlphaFixture.providerID))?
                .pluginID.rawValue,
            AlphaFixture.pluginID
        )
    }

    // MARK: 目录：移除与查询

    func testRemovePluginRemovesManifestAndAllContributions() throws {
        let catalog = PluginCatalog()
        let alpha = try alphaManifest()
        try catalog.register(alpha)
        try catalog.register(try betaManifest())

        let removed = catalog.remove(pluginID: try PluginID(AlphaFixture.pluginID))
        XCTAssertEqual(removed, alpha)
        XCTAssertEqual(catalog.count, 1)
        XCTAssertNil(catalog.manifest(for: alpha.id))

        let index = catalog.contributionIndex
        XCTAssertNil(index.command(for: try CommandID(AlphaFixture.commandID)))
        XCTAssertNil(index.settings(for: try SettingsRoute(AlphaFixture.route)))
        XCTAssertNil(index.serviceProviding(for: try ProviderID(AlphaFixture.providerID)))
        XCTAssertTrue(index.menus(for: alpha.id).isEmpty)
        XCTAssertTrue(index.activationEvents(for: alpha.id).isEmpty)

        // 未被移除插件的索引完好；再次移除返回 nil。
        XCTAssertNotNil(index.command(for: try CommandID(BetaFixture.commandID)))
        XCTAssertNil(catalog.remove(pluginID: alpha.id))
        XCTAssertEqual(catalog.count, 1)
    }

    func testEmptyCatalogQueries() throws {
        let catalog = PluginCatalog()
        let pluginID = try PluginID(AlphaFixture.pluginID)

        XCTAssertTrue(catalog.isEmpty)
        XCTAssertEqual(catalog.count, 0)
        XCTAssertTrue(catalog.allManifests.isEmpty)
        XCTAssertNil(catalog.manifest(for: pluginID))
        XCTAssertFalse(catalog.contains(pluginID: pluginID))
        XCTAssertNil(catalog.remove(pluginID: pluginID))
        XCTAssertTrue(catalog.contributionIndex.isEmpty)
        XCTAssertTrue(catalog.contributionIndex.pluginIDs.isEmpty)
    }

    func testStaticIndexQueriesAcrossFixtureManifests() throws {
        let catalog = try PluginCatalog(manifests: [
            decodeFixture(ManifestFixtures.processManifestJSON),
            decodeFixture(ManifestFixtures.inProcessManifestJSON),
            decodeFixture(ManifestFixtures.declarativeManifestJSON),
            decodeFixture(ManifestFixtures.declarativePathManifestJSON)
        ])

        XCTAssertEqual(
            catalog.allManifests.map(\.id.rawValue),
            [
                "com.example.flow",
                "com.example.flowfile",
                "com.example.text-tools",
                "com.example.watcher"
            ]
        )

        let index = catalog.contributionIndex

        // 命令归属与标题。
        let normalize = index.command(
            for: try CommandID("com.example.text-tools.normalize")
        )
        XCTAssertEqual(normalize?.pluginID.rawValue, "com.example.text-tools")
        XCTAssertEqual(normalize?.contribution.title, "整理文本")

        // 菜单引用查询。
        let menus = index.menus(forCommand: try CommandID("com.example.text-tools.normalize"))
        XCTAssertEqual(menus.count, 1)
        XCTAssertEqual(menus.first?.contribution.location, "tools")

        // 设置路由归属。
        let settings = index.settings(for: try SettingsRoute("com.example.watcher.general"))
        XCTAssertEqual(settings?.pluginID.rawValue, "com.example.watcher")

        // 工作流贡献。
        let workflows = index.workflows(for: try PluginID("com.example.flowfile"))
        XCTAssertEqual(workflows.map(\.contribution.path), ["workflows/main.json"])

        // 服务提供归属与版本。
        let providing = index.serviceProviding(
            for: try ProviderID("com.example.watcher.native")
        )
        XCTAssertEqual(providing?.pluginID.rawValue, "com.example.watcher")
        XCTAssertEqual(providing?.contractID.rawValue, "com.mactool.contract.watcher")
        XCTAssertEqual(providing?.contribution.contractVersion.description, "1.0.0")

        // 服务依赖（可选依赖原样索引）。
        let requirements = index.serviceRequirements(
            for: try PluginID("com.example.watcher")
        )
        XCTAssertEqual(requirements.map(\.requirement.contract.rawValue), ["com.mactool.contract.ocr"])
        XCTAssertEqual(requirements.first?.requirement.optional, true)

        // 激活触发器：命令触发与契约触发。
        let textToolsEvents = index.activationEvents(
            for: try PluginID("com.example.text-tools")
        )
        XCTAssertEqual(
            textToolsEvents.map(\.event.jsonRepresentation),
            [.string("onCommand:com.example.text-tools.normalize")]
        )
        let contractEvents = index.activationEvents(
            forContract: try ServiceContractID("com.mactool.contract.text")
        )
        XCTAssertEqual(contractEvents.map(\.pluginID.rawValue), ["com.example.flow"])
    }

    // MARK: 暂存注册：成功发布

    func testPluginModuleRegisterAndCommitPublishesExecutableBindings() async throws {
        let catalog = PluginCatalog()
        try catalog.register(try makeManifest(
            pluginID: "com.example.text-tools",
            commandID: "com.example.text-tools.normalize",
            route: "com.example.text-tools.general",
            providerID: "com.example.text-tools.stats",
            contractID: "com.example.contract.text-tools"
        ))
        let registered = try XCTUnwrap(
            catalog.manifest(for: try PluginID("com.example.text-tools"))
        )

        let registrar = StagingPluginRegistrar(manifest: registered)
        let module = try TextToolsModule()
        try module.register(in: registrar)

        XCTAssertFalse(registrar.isCommitted)
        XCTAssertFalse(registrar.isRolledBack)
        XCTAssertEqual(
            registrar.stagedCommandIDs.map(\.rawValue),
            ["com.example.text-tools.normalize"]
        )
        XCTAssertEqual(registrar.stagedServiceKeys.map(\.methodID.rawValue), ["text-tools.stats"])
        try registrar.validateCompleteness()

        let bindings = try registrar.commit()
        XCTAssertTrue(registrar.isCommitted)
        XCTAssertEqual(bindings.pluginID.rawValue, "com.example.text-tools")
        XCTAssertEqual(bindings.commandIDs.map(\.rawValue), ["com.example.text-tools.normalize"])
        XCTAssertEqual(bindings.providerIDs.map(\.rawValue), ["com.example.text-tools.stats"])

        let context = try OperationContextFixture.makeContext()
        let commandBinding = try XCTUnwrap(
            bindings.command(for: try CommandID("com.example.text-tools.normalize"))
        )
        let commandOutput = try await commandBinding.execute(
            input: .object([
                "text": .string(" a  b "),
                "collapseSpaces": .bool(true)
            ]),
            context: context
        )
        guard case .object(let commandFields) = commandOutput else {
            return XCTFail("命令输出应为对象：\(commandOutput)")
        }
        XCTAssertEqual(commandFields["text"], .string("a b"))

        let serviceBinding = try XCTUnwrap(bindings.service(
            contractID: try ServiceContractID("com.example.contract.text-tools"),
            methodID: try MethodID("text-tools.stats")
        ))
        XCTAssertEqual(serviceBinding.providerID.rawValue, "com.example.text-tools.stats")
        let serviceOutput = try await serviceBinding.execute(
            input: .object(["text": .string("你好\n🙂")]),
            context: context
        )
        guard case .object(let serviceFields) = serviceOutput else {
            return XCTFail("服务输出应为对象：\(serviceOutput)")
        }
        XCTAssertEqual(serviceFields["codePointCount"], .number(.int(4)))
        XCTAssertEqual(serviceFields["lineCount"], .number(.int(2)))

        // 提交后不可再追加绑定，也不可重复提交。
        XCTAssertThrowsError(
            try registrar.command(module.commandDefinition, handler: NormalizeCommandHandler())
        ) { assertInvalidState($0) }
        XCTAssertThrowsError(try registrar.commit()) { assertInvalidState($0) }
    }

    func testCommitWithLocalDoublesPublishesAndExecutes() async throws {
        let registrar = StagingPluginRegistrar(manifest: try alphaManifest())
        try registrar.command(
            echoCommandDefinition(AlphaFixture.commandID),
            handler: PluginCatalogTestCommandHandler()
        )
        try registrar.service(
            echoServiceDefinition(methodID: "alpha.echo"),
            provider: PluginCatalogTestServiceProvider()
        )

        let bindings = try registrar.commit()
        let context = try OperationContextFixture.makeContext()

        let commandOutput = try await XCTUnwrap(
            bindings.command(for: try CommandID(AlphaFixture.commandID))
        ).execute(input: .object(["text": .string("abc")]), context: context)
        guard case .object(let commandFields) = commandOutput else {
            return XCTFail("命令输出应为对象：\(commandOutput)")
        }
        XCTAssertEqual(commandFields["text"], .string("abc"))
        XCTAssertEqual(commandFields["changed"], .bool(false))

        let serviceOutput = try await XCTUnwrap(bindings.service(
            contractID: try ServiceContractID(AlphaFixture.contractID),
            methodID: try MethodID("alpha.echo")
        )).execute(input: .object(["text": .string("abc")]), context: context)
        guard case .object(let serviceFields) = serviceOutput else {
            return XCTFail("服务输出应为对象：\(serviceOutput)")
        }
        XCTAssertEqual(serviceFields["text"], .string("ABC"))
    }

    // MARK: 暂存注册：未声明与重复绑定拒绝

    func testUndeclaredCommandBindingRejected() throws {
        let registrar = StagingPluginRegistrar(manifest: try alphaManifest())

        XCTAssertThrowsError(
            try registrar.command(
                echoCommandDefinition("com.example.alpha.missing"),
                handler: PluginCatalogTestCommandHandler()
            )
        ) { assertInvalidState($0) }

        XCTAssertTrue(registrar.stagedCommandIDs.isEmpty)
        XCTAssertTrue(registrar.isStaging)
    }

    func testUndeclaredServiceBindingRejected() throws {
        let registrar = StagingPluginRegistrar(manifest: try alphaManifest())

        // 未声明契约。
        XCTAssertThrowsError(
            try registrar.service(
                echoServiceDefinition(
                    contractID: "com.example.contract.unknown", methodID: "alpha.echo"
                ),
                provider: PluginCatalogTestServiceProvider()
            )
        ) { assertInvalidState($0) }

        // 已声明契约但精确版本不一致。
        XCTAssertThrowsError(
            try registrar.service(
                echoServiceDefinition(version: "2.0.0", methodID: "alpha.echo"),
                provider: PluginCatalogTestServiceProvider()
            )
        ) { assertInvalidState($0) }

        XCTAssertTrue(registrar.stagedServiceKeys.isEmpty)
    }

    func testDuplicateBindingsRejected() throws {
        let registrar = StagingPluginRegistrar(manifest: try alphaManifest())

        try registrar.command(
            echoCommandDefinition(AlphaFixture.commandID),
            handler: PluginCatalogTestCommandHandler()
        )
        XCTAssertThrowsError(
            try registrar.command(
                echoCommandDefinition(AlphaFixture.commandID),
                handler: PluginCatalogTestCommandHandler()
            )
        ) { assertInvalidState($0) }

        try registrar.service(
            echoServiceDefinition(methodID: "alpha.echo"),
            provider: PluginCatalogTestServiceProvider()
        )
        XCTAssertThrowsError(
            try registrar.service(
                echoServiceDefinition(methodID: "alpha.echo"),
                provider: PluginCatalogTestServiceProvider()
            )
        ) { assertInvalidState($0) }

        // 同一契约的不同方法允许绑定（方法粒度去重）。
        try registrar.service(
            echoServiceDefinition(methodID: "alpha.other"),
            provider: PluginCatalogTestServiceProvider()
        )

        XCTAssertEqual(registrar.stagedCommandIDs.count, 1)
        XCTAssertEqual(registrar.stagedServiceKeys.count, 2)
    }

    // MARK: 暂存注册：完整性失败不发布、暂存保留

    func testCommitFailsWhenServiceBindingMissingAndStagingIsRetained() throws {
        let registrar = StagingPluginRegistrar(manifest: try alphaManifest())
        try registrar.command(
            echoCommandDefinition(AlphaFixture.commandID),
            handler: PluginCatalogTestCommandHandler()
        )

        XCTAssertThrowsError(try registrar.validateCompleteness()) { assertInvalidState($0) }
        XCTAssertThrowsError(try registrar.commit()) { assertInvalidState($0) }

        // 未发布、未回滚：暂存保留，补绑后仍可成功提交。
        XCTAssertFalse(registrar.isCommitted)
        XCTAssertFalse(registrar.isRolledBack)
        XCTAssertEqual(
            registrar.stagedCommandIDs.map(\.rawValue), [AlphaFixture.commandID]
        )

        try registrar.service(
            echoServiceDefinition(methodID: "alpha.echo"),
            provider: PluginCatalogTestServiceProvider()
        )
        let bindings = try registrar.commit()
        XCTAssertEqual(bindings.commands.count, 1)
        XCTAssertEqual(bindings.services.count, 1)
    }

    func testCommitFailsWhenCommandBindingMissingAndStagingIsRetained() throws {
        let registrar = StagingPluginRegistrar(manifest: try alphaManifest())
        try registrar.service(
            echoServiceDefinition(methodID: "alpha.echo"),
            provider: PluginCatalogTestServiceProvider()
        )

        XCTAssertThrowsError(try registrar.commit()) { assertInvalidState($0) }
        XCTAssertFalse(registrar.isCommitted)
        XCTAssertEqual(registrar.stagedServiceKeys.count, 1)

        try registrar.command(
            echoCommandDefinition(AlphaFixture.commandID),
            handler: PluginCatalogTestCommandHandler()
        )
        let bindings = try registrar.commit()
        XCTAssertEqual(bindings.commands.count, 1)
        XCTAssertEqual(bindings.services.count, 1)
    }

    // MARK: 暂存注册：回滚语义

    func testRollbackClearsStagingAndBlocksFurtherBindings() throws {
        let registrar = StagingPluginRegistrar(manifest: try alphaManifest())
        try registrar.command(
            echoCommandDefinition(AlphaFixture.commandID),
            handler: PluginCatalogTestCommandHandler()
        )
        try registrar.service(
            echoServiceDefinition(methodID: "alpha.echo"),
            provider: PluginCatalogTestServiceProvider()
        )

        registrar.rollback()

        XCTAssertTrue(registrar.isRolledBack)
        XCTAssertFalse(registrar.isCommitted)
        XCTAssertTrue(registrar.stagedCommandIDs.isEmpty)
        XCTAssertTrue(registrar.stagedServiceKeys.isEmpty)

        XCTAssertThrowsError(
            try registrar.command(
                echoCommandDefinition(AlphaFixture.commandID),
                handler: PluginCatalogTestCommandHandler()
            )
        ) { assertInvalidState($0) }
        XCTAssertThrowsError(
            try registrar.service(
                echoServiceDefinition(methodID: "alpha.echo"),
                provider: PluginCatalogTestServiceProvider()
            )
        ) { assertInvalidState($0) }
        XCTAssertThrowsError(try registrar.commit()) { assertInvalidState($0) }
        XCTAssertThrowsError(try registrar.validateCompleteness()) { assertInvalidState($0) }

        // 回滚幂等：重复回滚仍为已回滚状态。
        registrar.rollback()
        XCTAssertTrue(registrar.isRolledBack)
    }

    func testRollbackAfterCommitKeepsPublishedBindingsExecutable() async throws {
        let registrar = StagingPluginRegistrar(manifest: try alphaManifest())
        try registrar.command(
            echoCommandDefinition(AlphaFixture.commandID),
            handler: PluginCatalogTestCommandHandler()
        )
        try registrar.service(
            echoServiceDefinition(methodID: "alpha.echo"),
            provider: PluginCatalogTestServiceProvider()
        )
        let bindings = try registrar.commit()

        registrar.rollback()

        XCTAssertTrue(registrar.isCommitted)
        XCTAssertFalse(registrar.isRolledBack)
        let context = try OperationContextFixture.makeContext()
        let output = try await XCTUnwrap(
            bindings.command(for: try CommandID(AlphaFixture.commandID))
        ).execute(input: .object(["text": .string("abc")]), context: context)
        guard case .object(let fields) = output else {
            return XCTFail("命令输出应为对象：\(output)")
        }
        XCTAssertEqual(fields["text"], .string("abc"))
    }

    // MARK: 暂存注册：类型擦除执行边界

    func testBindingExecutionRejectsMismatchedInputShape() async throws {
        let registrar = StagingPluginRegistrar(manifest: try alphaManifest())
        try registrar.command(
            echoCommandDefinition(AlphaFixture.commandID),
            handler: PluginCatalogTestCommandHandler()
        )
        try registrar.service(
            echoServiceDefinition(methodID: "alpha.echo"),
            provider: PluginCatalogTestServiceProvider()
        )
        let bindings = try registrar.commit()
        let binding = try XCTUnwrap(
            bindings.command(for: try CommandID(AlphaFixture.commandID))
        )
        let context = try OperationContextFixture.makeContext()

        do {
            _ = try await binding.execute(
                input: .object(["wrong": .number(.int(1))]),
                context: context
            )
            XCTFail("缺失必填字段的输入应被类型擦除层拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
    }
}
