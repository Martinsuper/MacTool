import AppKit
import Foundation
@testable import MacTool
import PlatformServices
import PluginKernel
import PluginSDK
import XCTest

@MainActor
final class ProductionPluginPlatformTests: XCTestCase {
    private let pluginID = try! PluginID("com.example.production-test")
    private var commandID: CommandID { try! CommandID(pluginID.rawValue + ".echo") }
    private var providerID: ProviderID { try! ProviderID(pluginID.rawValue + ".provider") }

    private func manifest(version: String = "1.0.0", execution: JSONValue? = nil) throws -> PluginManifest {
        try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)), "id": .string(pluginID.rawValue),
            "name": .string("Production test"), "version": .string(version),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": execution ?? .object(["mode": .string("inProcess"),
                "module": .string("Test"), "entrySymbol": .string("Test")]),
            "provides": .array([.object(["contract": .string(pluginID.rawValue + ".service"),
                "contractVersion": .string("1.0.0"), "providerID": .string(providerID.rawValue)])]),
            "contributions": .object(["commands": .array([.object([
                "id": .string(commandID.rawValue), "title": .string("Echo"),
                "inputSchema": .object(["type": .string("object")]),
                "outputSchema": .object(["type": .string("object")]), "effect": .string("pure")
            ])])])
        ]))
    }

    @MainActor
    private final class Fixture {
        let directory: URL
        let store: PluginManagementStore
        let catalog: PluginCatalog
        let activator: ProductionPluginActivator
        let host: PluginPlatformHost
        let module: EchoModule
        let updates: PluginUpdateTransaction
        let clock = SystemMonotonicOperationClock()
        init(manifest: PluginManifest, enabled: Bool = true, failVersion: String? = nil,
             recover: @escaping @Sendable () async throws -> Void = {},
             factory: ((PluginManifest) throws -> NativePluginInstance)? = nil) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("mactool-production-test-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            store = PluginManagementStore(directory: directory, clock: clock)
            _ = try store.save(records: [ManagedPluginRecord(pluginID: manifest.id, activeVersion: manifest.version,
                enabledIntent: enabled, grantedCapabilities: [], configurationMetadata: .object([
                    "serviceAccounts": .object([manifest.id.rawValue + ".provider": .array([.string("test")])])
                ]), updatedAtMilliseconds: 0)])
            catalog = PluginCatalog()
            module = try EchoModule(manifest: manifest)
            let module = self.module
            activator = try ProductionPluginActivator(catalog: catalog, platformDirectory: directory,
                operationClock: clock, managementStore: store, makeNativeInstance: { candidate in
                    if let factory { return try factory(candidate) }
                    if candidate.version.description == failVersion { throw PluginError.businessFailure("bad version") }
                    return NativePluginInstance(module: module, plugin: module)
                })
            updates = PluginUpdateTransaction(catalog: catalog, managementStore: store,
                journal: UpdateRecoveryJournal(directory: directory, clock: clock), clock: clock)
            let updates = self.updates
            host = PluginPlatformHost(platformDirectory: directory, catalog: catalog, managementStore: store,
                dependencyResolver: DependencyResolver(catalog: catalog),
                packageVerifier: ProductionPluginPackageVerifier(hostArchitecture: ProductionHostArchitecture.value),
                verificationMode: .development, activator: activator, diagnostics: TestDiagnostics(),
                clock: ProductionPluginPlatformClock(monotonicClock: clock), builtInManifests: [manifest],
                recoverUpdates: { try await recover(); _ = try await updates.recoverPendingTransactions() })
            let host = self.host
            activator.activateThroughHost = { try await host.activatePlugin(pluginID: $0) }
            activator.workflowNodeExecutor = HostWorkflowNodeExecutor(host: host, catalog: catalog)
        }

        func handler() -> ProductionPluginManagementPageHandler {
            ProductionPluginManagementPageHandler(catalog: catalog, managementStore: store,
                activator: activator, host: host, diagnosticsCenter: PluginDiagnosticsCenter(),
                platformDirectory: directory, clock: clock, updateTransaction: updates)
        }

        func cleanup() async {
            _ = await host.shutdown(deadlineMilliseconds: 1_000)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testProductionNativeCommandReturnsInputAndDisableBlocksCachedCommand() async throws {
        let fixture = try Fixture(manifest: manifest())
        let report = await fixture.host.bootstrap()
        XCTAssertEqual(report.activatedPluginIDs, [pluginID])
        let input: JSONValue = .object(["text": .string("hello")])
        let output = try await fixture.host.invokeCommand(commandID: commandID, input: input,
            options: CallOptions(requestedTotalBudgetMs: 1_000))
        XCTAssertEqual(output, input)
        try await fixture.handler().disable(pluginID: pluginID)
        let active = await fixture.host.activatedPluginIDs()
        XCTAssertTrue(active.isEmpty)
        XCTAssertEqual(fixture.module.stops, 1)
        do {
            _ = try await fixture.host.invokeCommand(commandID: commandID, input: input,
                options: CallOptions(requestedTotalBudgetMs: 1_000))
            XCTFail("Disabled cached command must fail")
        } catch let error as PluginError { XCTAssertEqual(error.kind, .invalidState) }
        await fixture.cleanup()
    }

    func testManagementActivationIsIncludedInShutdownAndCanBeEnabledAgain() async throws {
        let fixture = try Fixture(manifest: manifest(), enabled: false)
        _ = await fixture.host.bootstrap()
        XCTAssertNotNil(fixture.catalog.manifest(for: pluginID))
        let handler = fixture.handler()
        try await handler.enable(pluginID: pluginID)
        let automaticallyStarted = await fixture.host.activatedPluginIDs()
        XCTAssertTrue(automaticallyStarted.contains(pluginID))
        try await handler.activate(pluginID: pluginID)
        try await handler.disable(pluginID: pluginID)
        try await handler.enable(pluginID: pluginID)
        try await handler.activate(pluginID: pluginID)
        let report = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        XCTAssertEqual(report.deactivatedPluginIDs, [pluginID])
        XCTAssertEqual(fixture.module.starts, 2)
        XCTAssertEqual(fixture.module.stops, 2)
        await fixture.cleanup()
    }

    func testWorkflowNodeForwardsParamsAndReturnsRealOutput() async throws {
        let fixture = try Fixture(manifest: manifest())
        _ = await fixture.host.bootstrap()
        let executor = HostWorkflowNodeExecutor(host: fixture.host, catalog: fixture.catalog)
        let output = try await executor.executeNode(commandID: commandID, params: ["text": .string("node")],
            context: WorkflowNodeExecutionContext(workflowID: "test", nodeID: "node", commandID: commandID,
                topologicalIndex: 0, remainingOverallMilliseconds: 1_000))
        XCTAssertEqual(output, .object(["text": .string("node")]))
        await fixture.cleanup()
    }

    func testProductionServiceRegistryEnforcesAccountAndReturnsProviderOutput() async throws {
        let fixture = try Fixture(manifest: manifest())
        _ = await fixture.host.bootstrap()
        let clients = try XCTUnwrap(fixture.module.services)
        let definition = fixture.module.service
        let client = try await clients.client(for: ServiceSelection(providerID: providerID, configurationID: "test"),
            definition: definition)
        let call = try await client.start(.object(["value": .string("service")]), options: CallOptions(requestedTotalBudgetMs: 1_000))
        let output = try await call.result()
        XCTAssertEqual(output, .object(["value": .string("service")]))
        do {
            _ = try await clients.client(for: ServiceSelection(providerID: providerID, configurationID: "other"), definition: definition)
            XCTFail("Other account must be rejected")
        } catch let error as PluginError { XCTAssertEqual(error.kind, .permissionDenied) }
        try await fixture.host.disablePlugin(pluginID: pluginID)
        do {
            _ = try await client.start(.object([:]), options: CallOptions(requestedTotalBudgetMs: 1_000))
            XCTFail("Disabled provider must be rejected")
        } catch let error as PluginError { XCTAssertEqual(error.kind, .resourceExpired) }
        await fixture.cleanup()
    }

    func testUpdateActivationFailureRestoresOldVersionAndRunningInstance() async throws {
        let fixture = try Fixture(manifest: manifest(), failVersion: "2.0.0")
        _ = await fixture.host.bootstrap()
        let candidate = try manifest(version: "2.0.0")
        try writePackage(candidate, at: PluginPlatformPackageLayout.packageDirectory(
            platformDirectory: fixture.directory, pluginID: pluginID, version: candidate.version))
        do { try await fixture.handler().update(pluginID: pluginID); XCTFail("Bad new version must fail") }
        catch {}
        XCTAssertEqual(try fixture.store.record(for: pluginID)?.activeVersion.description, "1.0.0")
        XCTAssertEqual(fixture.catalog.manifest(for: pluginID)?.version.description, "1.0.0")
        let active = await fixture.host.activatedPluginIDs()
        XCTAssertEqual(active, [pluginID])
        XCTAssertTrue(try fixture.updates.pendingJournalEntries().isEmpty)
        await fixture.cleanup()
    }

    func testInstallCancelledTrustLeavesNoPackageOrRecord() async throws {
        let fixture = try Fixture(manifest: manifest())
        _ = await fixture.host.bootstrap()
        let candidate = try declarativeManifest()
        let source = fixture.directory.appendingPathComponent("source")
        try writePackage(candidate, at: source)
        do {
            try await fixture.handler().installPackage(from: source, confirmTrust: { _ in false })
            XCTFail("Cancelled installation must report cancellation")
        } catch is CancellationError {}
        XCTAssertNil(try fixture.store.record(for: candidate.id))
        XCTAssertNil(fixture.catalog.manifest(for: candidate.id))
        let destination = PluginPlatformPackageLayout.packageDirectory(platformDirectory: fixture.directory,
            pluginID: candidate.id, version: candidate.version)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        await fixture.cleanup()
    }

    func testInstalledDeclarativePackageExecutesRealCommandAndReturnsWorkflowOutput() async throws {
        let fixture = try Fixture(manifest: manifest())
        _ = await fixture.host.bootstrap()
        let candidate = try declarativeManifest()
        let source = fixture.directory.appendingPathComponent("source")
        try writePackage(candidate, at: source)
        try await fixture.handler().installPackage(from: source, confirmTrust: { _ in true })
        let installed = try XCTUnwrap(fixture.store.record(for: candidate.id))
        XCTAssertFalse(installed.enabledIntent)
        _ = try fixture.store.upsert(ManagedPluginRecord(pluginID: installed.pluginID,
            activeVersion: installed.activeVersion, enabledIntent: true, grantedCapabilities: [],
            configurationMetadata: .object(["workflowCommands": .array([.string(commandID.rawValue)])]),
            updatedAtMilliseconds: 0))
        let output = try await fixture.host.invokeCommand(commandID: candidate.contributions.commands[0].id,
            input: .object([:]), options: CallOptions(requestedTotalBudgetMs: 1_000))
        XCTAssertEqual(output, .object(["echo": .object(["text": .string("workflow")])]))
        await fixture.cleanup()
    }

    func testStartupRecoversInterruptedUpdateBeforeActivatingPlugins() async throws {
        let fixture = try Fixture(manifest: manifest())
        _ = await fixture.host.bootstrap()
        try await fixture.host.deactivatePlugin(pluginID: pluginID, reason: .update)
        let crashing = PluginUpdateTransaction(catalog: fixture.catalog, managementStore: fixture.store,
            journal: UpdateRecoveryJournal(directory: fixture.directory, clock: fixture.clock), clock: fixture.clock,
            crashCheckpoint: CrashAfterRecordSwitch())
        do {
            _ = try await crashing.update(candidateManifest: manifest(version: "2.0.0"),
                migrator: IdentityPluginDataMigrator(), healthChecker: AlwaysHealthyPluginUpdateHealthChecker())
            XCTFail("Expected interruption")
        } catch is PluginUpdateCrashSignal {}
        XCTAssertEqual(try fixture.store.record(for: pluginID)?.activeVersion.description, "2.0.0")
        let updates = fixture.updates
        let restarted = PluginPlatformHost(platformDirectory: fixture.directory, catalog: fixture.catalog,
            managementStore: fixture.store, dependencyResolver: DependencyResolver(catalog: fixture.catalog),
            packageVerifier: ProductionPluginPackageVerifier(hostArchitecture: ProductionHostArchitecture.value),
            verificationMode: .development, activator: fixture.activator, diagnostics: TestDiagnostics(),
            clock: ProductionPluginPlatformClock(monotonicClock: fixture.clock), builtInManifests: [try manifest()],
            recoverUpdates: { _ = try await updates.recoverPendingTransactions() })
        let report = await restarted.bootstrap()
        XCTAssertEqual(report.activatedPluginIDs, [pluginID])
        XCTAssertEqual(try fixture.store.record(for: pluginID)?.activeVersion.description, "1.0.0")
        XCTAssertTrue(try fixture.updates.pendingJournalEntries().isEmpty)
        _ = await restarted.shutdown(deadlineMilliseconds: 1_000)
        await fixture.cleanup()
    }

    func testMaintenanceRejectsCommandsUntilValidationAndCompletion() async throws {
        let fixture = try Fixture(manifest: manifest())
        _ = await fixture.host.bootstrap()
        let wasActive = try await fixture.host.beginMaintenance(pluginID: pluginID)
        XCTAssertTrue(wasActive)
        do {
            _ = try await fixture.host.invokeCommand(commandID: commandID, input: .object([:]),
                options: CallOptions(requestedTotalBudgetMs: 1_000))
            XCTFail("Maintenance must stop new commands")
        } catch let error as PluginError { XCTAssertEqual(error.kind, .invalidState) }
        try await fixture.host.validateUpdatedPlugin(pluginID: pluginID)
        await fixture.host.endMaintenance(pluginID: pluginID)
        let output = try await fixture.host.invokeCommand(commandID: commandID, input: .object([:]),
            options: CallOptions(requestedTotalBudgetMs: 1_000))
        XCTAssertEqual(output, .object([:]))
        await fixture.cleanup()
    }

    func testRealExternalProcessThroughProductionHostReadsSettingsAndReturnsResult() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mactool-production-process-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory); TextToolsExternalProcessBuilder.removeSharedBuildDirectory() }
        let binary = try await TextToolsExternalProcessBuilder.sharedBinaryURL()
        let manifest = try TextToolsExternalManifestBuilder.manifest()
        let package = PluginPlatformPackageLayout.packageDirectory(platformDirectory: directory,
            pluginID: manifest.id, version: manifest.version)
        try writePackage(manifest, at: package)
        guard case .process(let execution) = manifest.execution,
              let entrypoint = execution.entrypoints[ProductionHostArchitecture.value] else {
            return XCTFail("Missing process entry")
        }
        let destination = package.appendingPathComponent(entrypoint)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: binary, to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
        let clock = SystemMonotonicOperationClock()
        let store = PluginManagementStore(directory: directory, clock: clock)
        _ = try store.save(records: [ManagedPluginRecord(pluginID: manifest.id, activeVersion: manifest.version,
            enabledIntent: true, grantedCapabilities: [], configurationMetadata: .object([:]), updatedAtMilliseconds: 0)])
        let catalog = PluginCatalog()
        let activator = try ProductionPluginActivator(catalog: catalog, platformDirectory: directory,
            operationClock: clock, managementStore: store)
        let host = PluginPlatformHost(platformDirectory: directory, catalog: catalog, managementStore: store,
            dependencyResolver: DependencyResolver(catalog: catalog),
            packageVerifier: ProductionPluginPackageVerifier(hostArchitecture: ProductionHostArchitecture.value),
            verificationMode: .development, activator: activator, diagnostics: TestDiagnostics(),
            clock: ProductionPluginPlatformClock(monotonicClock: clock), builtInManifests: [manifest])
        let report = await host.bootstrap()
        XCTAssertEqual(report.activatedPluginIDs, [manifest.id])
        do {
            let result = try await host.invokeCommand(commandID: CommandID(TextToolsManifestBuilder.commandIDRaw),
                input: .object(["text": .string("  hello  ")]), options: CallOptions(requestedTotalBudgetMs: 5_000))
            guard case .object(let output) = result else { throw PluginError.invalidState("Missing result") }
            XCTAssertEqual(output["text"], .string("hello"))
            XCTAssertEqual(output["changed"], .bool(true))
        } catch {
            _ = await host.shutdown(deadlineMilliseconds: 1_000)
            throw error
        }
        let shutdown = await host.shutdown(deadlineMilliseconds: 1_000)
        XCTAssertEqual(shutdown.deactivatedPluginIDs, [manifest.id])
        XCTAssertFalse(shutdown.timedOut)
    }

    func testTerminationBarrierAllowsMainActorCleanupAndRepliesExactlyOnce() async throws {
        let fixture = try Fixture(manifest: manifest())
        _ = await fixture.host.bootstrap()
        let barrier = PluginTerminationBarrier()
        let replied = expectation(description: "Application termination reply")
        var replies = 0
        let host = fixture.host
        barrier.begin(shutdown: {
            _ = await host.shutdown(deadlineMilliseconds: 1_000)
        }, reply: { replies += 1; replied.fulfill() })
        barrier.begin(shutdown: {}, reply: { XCTFail("Duplicate termination reply") })
        XCTAssertTrue(barrier.isPending)
        XCTAssertEqual(fixture.module.stops, 0)
        await fulfillment(of: [replied], timeout: 2)
        XCTAssertEqual(fixture.module.stops, 1)
        XCTAssertEqual(replies, 1)
        XCTAssertFalse(barrier.isPending)
        await fixture.cleanup()
    }

    func testWorkflowWithoutCommandConsentCannotInvokeNodes() async throws {
        let fixture = try Fixture(manifest: manifest())
        _ = await fixture.host.bootstrap()
        let candidate = try declarativeManifest()
        let source = fixture.directory.appendingPathComponent("source")
        try writePackage(candidate, at: source)
        try await fixture.handler().installPackage(from: source, confirmTrust: { _ in true })
        _ = try fixture.store.setEnabledIntent(true, for: candidate.id)
        do {
            _ = try await fixture.host.invokeCommand(commandID: candidate.contributions.commands[0].id,
                input: .object([:]), options: CallOptions(requestedTotalBudgetMs: 1_000))
            XCTFail("Unapproved workflow command must be rejected")
        } catch let error as PluginError { XCTAssertEqual(error.kind, .permissionDenied) }
        await fixture.cleanup()
    }

    private func declarativeManifest() throws -> PluginManifest {
        let id = "com.example.installed-workflow"
        return try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)), "id": .string(id), "name": .string("Workflow test"),
            "version": .string("1.0.0"), "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object(["mode": .string("declarative"), "workflowInline": .object([
                "workflowVersion": .number(.int(1)), "id": .string(id + ".pipeline"),
                "nodes": .array([.object(["id": .string("echo"), "type": .string("command"),
                    "command": .string(commandID.rawValue), "params": .object(["text": .string("workflow")])])])
            ])]),
            "contributions": .object(["commands": .array([.object([
                "id": .string(id + ".run"), "title": .string("Run workflow"),
                "inputSchema": .object(["type": .string("object")]),
                "outputSchema": .object(["type": .string("object")])
            ])])])
        ]))
    }

    private func writePackage(_ manifest: PluginManifest, at directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = Data(StrictJSON.encode(manifest.jsonRepresentation))
        try bytes.write(to: directory.appendingPathComponent("manifest.json"))
        let integrity: JSONValue = .object([
            "pluginID": .string(manifest.id.rawValue), "packageVersion": .string(manifest.version.description),
            "declaredArchitectures": .array([.string(ProductionHostArchitecture.value)]),
            "files": .array([.object(["relativePath": .string("manifest.json"),
                "byteCount": .number(.int(Int64(bytes.count))), "sha256Hex": .string(ResourceObjectStore.sha256Hex(bytes)),
                "kind": .string("regularFile")])])
        ])
        try Data(StrictJSON.encode(integrity)).write(to: directory.appendingPathComponent("integrity.json"))
    }

    /// `current` 稳定软链随活动版本切换：指向相对版本目录、原子替换、
    /// 版本目录不存在时拒绝并保持原状、卸载清理移除软链。
    func testCurrentSymlinkTracksActiveVersion() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-current-link-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try PluginID("com.example.current-link")
        for version in ["1.2.3", "1.2.4"] {
            let dir = PluginPlatformPackageLayout.packageDirectory(
                platformDirectory: root, pluginID: id, version: try SemanticVersion(parsing: version))
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(version.utf8).write(to: dir.appendingPathComponent("marker.txt"))
        }
        let stable = PluginPlatformPackageLayout.stablePackageDirectory(
            platformDirectory: root, pluginID: id)

        XCTAssertTrue(PluginPlatformPackageLayout.updateCurrentSymlink(
            platformDirectory: root, pluginID: id, version: try SemanticVersion(parsing: "1.2.3")))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: stable.path), "1.2.3")
        XCTAssertEqual(
            try String(contentsOf: stable.appendingPathComponent("marker.txt"), encoding: .utf8),
            "1.2.3")

        XCTAssertTrue(PluginPlatformPackageLayout.updateCurrentSymlink(
            platformDirectory: root, pluginID: id, version: try SemanticVersion(parsing: "1.2.4")))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: stable.path), "1.2.4")

        // 不存在的版本：拒绝，且不破坏现有软链。
        XCTAssertFalse(PluginPlatformPackageLayout.updateCurrentSymlink(
            platformDirectory: root, pluginID: id, version: try SemanticVersion(parsing: "9.9.9")))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: stable.path), "1.2.4")

        PluginPlatformPackageLayout.removeCurrentSymlink(platformDirectory: root, pluginID: id)
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: stable.path))
    }

    /// MECH-8：无参调用预算——清单声明值原样生效、超上限夹紧、缺省回退 30 秒。
    func testNoArgBudgetMsFollowsDeclaredTimeout() async {
        let missing = await ProductionPluginActivator.noArgBudgetMs(declaredTimeoutMs: nil)
        let declared = await ProductionPluginActivator.noArgBudgetMs(declaredTimeoutMs: 1_800_000)
        let clamped = await ProductionPluginActivator.noArgBudgetMs(declaredTimeoutMs: 99_000_000)
        let floored = await ProductionPluginActivator.noArgBudgetMs(declaredTimeoutMs: 0)
        XCTAssertEqual(missing, 30_000)
        XCTAssertEqual(declared, 1_800_000)
        XCTAssertEqual(clamped, 3_600_000)
        XCTAssertEqual(floored, 1)
    }
}

private struct TestDiagnostics: PluginPlatformDiagnosticsSink {
    func record(_ event: PluginPlatformDiagnosticEvent) {}
}

@MainActor
private final class EchoModule: PluginModule, NativePlugin {
    let command: CommandDefinition<JSONValue, JSONValue>
    let service: ServiceDefinition<JSONValue, JSONValue>
    var starts = 0
    var stops = 0
    var services: (any ServiceClients)?
    init(manifest: PluginManifest) throws {
        let declared = try XCTUnwrap(manifest.contributions.commands.first)
        command = CommandDefinition(id: declared.id, inputSchema: declared.inputSchema,
            outputSchema: declared.outputSchema, effect: .pure)
        service = ServiceDefinition(contractID: try ServiceContractID(manifest.id.rawValue + ".service"),
            contractVersion: try SemanticVersion(parsing: "1.0.0"), methodID: try MethodID("echo"),
            inputSchema: declared.inputSchema, outputSchema: declared.outputSchema, effect: .pure)
    }

    func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(command, handler: EchoHandler())
        try registrar.service(service, provider: EchoHandler())
    }

    func activate(context: any PluginContext) async throws { starts += 1; services = context.services }
    func deactivate(reason: DeactivationReason) async { stops += 1 }
}

private struct EchoHandler: CommandHandler, ServiceProvider {
    func execute(_ input: JSONValue, context: any OperationContext) async throws -> JSONValue { input }
    func invoke(_ input: JSONValue, context: any OperationContext) async throws -> JSONValue { input }
}

private struct CrashAfterRecordSwitch: PluginUpdateCrashCheckpointing {
    func reachedUpdateCheckpoint(_ checkpoint: PluginUpdateCrashCheckpoint) throws {
        if checkpoint == .afterRecordSwitch { throw PluginUpdateCrashSignal(checkpoint: checkpoint) }
    }
}
