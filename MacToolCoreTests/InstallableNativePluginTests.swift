import AppKit
import Foundation
@testable import MacTool
import NativeFeatureContracts
import PlatformServices
import PluginKernel
import PluginSDK
import XCTest

@MainActor
final class InstallableNativePluginTests: XCTestCase {
    func testFourManifestsDeclareIndependentProcessesAndCommands() throws {
        let manifests = try NativeFeatureKind.allCases.map { try NativeFeatureCatalog.manifest(for: $0) }
        XCTAssertEqual(Set(manifests.map(\.id)).count, 4)
        for manifest in manifests {
            XCTAssertTrue(ManifestValidator.validateManifest(json: manifest.jsonRepresentation).isEmpty)
            guard case .process(let execution) = manifest.execution else { return XCTFail("A feature must be a standalone process") }
            XCTAssertEqual(Set(execution.entrypoints.keys), ["macos-arm64", "macos-x86_64"])
            XCTAssertTrue(manifest.contributions.commands.allSatisfy { $0.id.rawValue.hasPrefix(manifest.id.rawValue + ".") })
        }
    }

    func testEmptyHostHasNoFeaturesBeforeInstallation() async throws {
        let fixture = try makeFixture()
        let report = await fixture.host.bootstrap()
        XCTAssertTrue(report.activatedPluginIDs.isEmpty)
        XCTAssertTrue(fixture.catalog.allManifests.isEmpty)
        let entries = try await fixture.handler.loadEntries()
        XCTAssertTrue(entries.isEmpty)
        _ = await fixture.host.shutdown(deadlineMilliseconds: 1_000)
        try FileManager.default.removeItem(at: fixture.root)
    }

    /// Set TEST_RUNNER_MACTOOL_NATIVE_PLUGIN_PRODUCTS to a built products folder
    /// for the real install/process/remove test. Ordinary unit runs can skip it.
    func testInstallAllFourRunInOwnProcessesThenDisableAndUninstall() async throws {
        guard let productsPath = ProcessInfo.processInfo.environment["MACTOOL_NATIVE_PLUGIN_PRODUCTS"] else {
            throw XCTSkip("Build native plugin apps and set TEST_RUNNER_MACTOOL_NATIVE_PLUGIN_PRODUCTS")
        }
        let products = URL(fileURLWithPath: productsPath, isDirectory: true)
        let fixture = try makeFixture()
        _ = await fixture.host.bootstrap()
        var processIDs: Set<Int64> = []
        do {
            for kind in NativeFeatureKind.allCases {
                let source = fixture.root.appendingPathComponent("source-" + kind.rawValue + (ProcessInfo.processInfo.environment["MACTOOL_NATIVE_PLUGIN_PACKAGES"] == nil ? "" : ".zip"), isDirectory: false)
                let manifest = try NativeFeatureCatalog.manifest(for: kind)
                if let packagesPath = ProcessInfo.processInfo.environment["MACTOOL_NATIVE_PLUGIN_PACKAGES"] {
                    let package = URL(fileURLWithPath: packagesPath).appendingPathComponent(kind.rawValue + ".mactool-plugin.zip")
                    try FileManager.default.copyItem(at: package, to: source)
                } else {
                    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
                    let app = products.appendingPathComponent(kind.productName + ".app", isDirectory: true)
                    XCTAssertTrue(FileManager.default.fileExists(atPath: app.path), "Missing native app: \(app.path)")
                    try FileManager.default.copyItem(at: app, to: source.appendingPathComponent(app.lastPathComponent))
                    try Data(StrictJSON.encode(manifest.jsonRepresentation)).write(to: source.appendingPathComponent("manifest.json"))
                    try writeIntegrity(manifest: manifest, source: source)
                }
                try await fixture.handler.installPackage(from: source, confirmTrust: { _ in true })
                let record = try XCTUnwrap(fixture.store.record(for: manifest.id))
                XCTAssertFalse(record.enabledIntent)
                try await fixture.handler.enable(pluginID: manifest.id)
                let activatedAfterEnable = await fixture.host.activatedPluginIDs()
                XCTAssertTrue(activatedAfterEnable.contains(manifest.id), "Enabling must also start the plugin")
                let output = try await fixture.host.invokeCommand(commandID: CommandID(manifest.id.rawValue + ".open"),
                    input: .object([:]), options: CallOptions(requestedTotalBudgetMs: 5_000))
                guard case .object(let result) = output,
                      case .number(let number)? = result["processID"], let pid = number.intValue else {
                    return XCTFail("Native process must return its identity")
                }
                XCTAssertNotEqual(pid, Int64(ProcessInfo.processInfo.processIdentifier))
                XCTAssertEqual(result["feature"], .string(kind.rawValue))
                XCTAssertEqual(result["testMode"], .bool(true))
                processIDs.insert(pid)
            }
            XCTAssertEqual(processIDs.count, 4, "All four plugins must be separate live processes")
            let active = await fixture.host.activatedPluginIDs()
            XCTAssertEqual(active.count, 4)
            for kind in NativeFeatureKind.allCases {
                let id = try kind.pluginID
                try await fixture.handler.disable(pluginID: id)
                do {
                    _ = try await fixture.host.invokeCommand(commandID: CommandID(id.rawValue + ".open"), input: .object([:]),
                        options: CallOptions(requestedTotalBudgetMs: 1_000))
                    XCTFail("A disabled plugin must not execute")
                } catch let error as PluginError { XCTAssertEqual(error.kind, .invalidState) }
                try await fixture.handler.uninstall(pluginID: id, disposition: .retainData)
                XCTAssertNil(try fixture.store.record(for: id))
                XCTAssertNil(fixture.catalog.manifest(for: id))
            }
            let entries = try await fixture.handler.loadEntries()
            XCTAssertTrue(entries.allSatisfy { !$0.hasManagementRecord && $0.hasRetainedData })
            XCTAssertTrue(fixture.catalog.allManifests.isEmpty)
        } catch {
            _ = await fixture.host.shutdown(deadlineMilliseconds: 5_000)
            try? FileManager.default.removeItem(at: fixture.root)
            throw error
        }
        _ = await fixture.host.shutdown(deadlineMilliseconds: 5_000)
        try FileManager.default.removeItem(at: fixture.root)
    }

    private func writeIntegrity(manifest: PluginManifest, source: URL) throws {
        let backend = DirectoryPackageFileSystemBackend(rootURL: source)
        let entries = try backend.enumeratePackageEntries().map { entry -> JSONValue in
            let bytes = try backend.readPackageFileBytes(relativePath: entry.relativePath)
            return .object(["relativePath": .string(entry.relativePath), "kind": .string(entry.kind.rawValue),
                "byteCount": .number(.int(Int64(bytes.count))), "sha256Hex": .string(ResourceObjectStore.sha256Hex(bytes))])
        }
        let json: JSONValue = .object(["pluginID": .string(manifest.id.rawValue), "packageVersion": .string(manifest.version.description),
            "declaredArchitectures": .array([.string("macos-arm64"), .string("macos-x86_64")]), "files": .array(entries)])
        try Data(StrictJSON.encode(json)).write(to: source.appendingPathComponent("integrity.json"))
    }

    private func makeFixture() throws -> (root: URL, catalog: PluginCatalog, store: PluginManagementStore,
                                         host: PluginPlatformHost, handler: ProductionPluginManagementPageHandler) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mactool-clean-install-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let catalog = PluginCatalog()
        let clock = SystemMonotonicOperationClock()
        let store = PluginManagementStore(directory: root, clock: clock)
        let activator = try ProductionPluginActivator(catalog: catalog, platformDirectory: root, operationClock: clock,
            managementStore: store, processEnvironment: ["MACTOOL_PLUGIN_TEST_MODE": "1"])
        let host = PluginPlatformHost(platformDirectory: root, catalog: catalog, managementStore: store,
            dependencyResolver: DependencyResolver(catalog: catalog),
            packageVerifier: ProductionPluginPackageVerifier(hostArchitecture: ProductionHostArchitecture.value),
            verificationMode: .development, activator: activator, diagnostics: EmptyHostDiagnostics(),
            clock: ProductionPluginPlatformClock(monotonicClock: clock))
        let handler = ProductionPluginManagementPageHandler(catalog: catalog, managementStore: store, activator: activator,
            host: host, diagnosticsCenter: PluginDiagnosticsCenter(), platformDirectory: root, clock: clock,
            environment: PluginManagementEnvironment(authorize: { _, _ in true }))
        return (root, catalog, store, host, handler)
    }
}

private struct EmptyHostDiagnostics: PluginPlatformDiagnosticsSink {
    func record(_ event: PluginPlatformDiagnosticEvent) {}
}
