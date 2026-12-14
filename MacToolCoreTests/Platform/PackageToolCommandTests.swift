//
// PackageToolCommandTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T36 创建校验与打包工具单元测试（docs/plugin-implementation-tasks.md T36）：
// - new 两模板：文件清单精确、manifest 被 ManifestValidator 接受、版本
//   锁定值与 SDK 常量相等、非空目录拒绝、Swift 入口源含声明符号；
// - validate：合法包通过、清单非法（schema 不符）、入口缺失、包外引用，
//   及命令成功/失败两态；
// - package→verify 往返：篡改/新增/删除均失败；integrity.json 不含源
//   绝对路径与假签名以外的凭据样例；签名闭包注入确定性；
// - 参数错误：未知子命令、缺参、--arch 空值均结构化失败；--help 成功。
// 全部用临时目录与确定性假签名，严禁真实 Task.sleep；每用例以
// ResourceCounter 断言结尾资源计数归零。
//

import CoreTypes
import CryptoKit
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// 接线说明：本文件由独立的 MacToolPluginToolTests 目标承载（工具核心
// 源文件直编入该测试束），并已从 MacToolPlatformTests 源码中排除，
// 故此处不再需要 canImport 守卫（见 oc-t36-pkgtool-report.md 第 5 节）。

// MARK: - 测试替身（确定性假签名，与 T30 假签名同口径）

/// 假签名生成器：签名 = `valid-signature:<SHA-256(被签名字节)>`，确定性。
private enum T36FakeSigner {
    static let algorithm = "fake-ed25519"

    static func sign(_ signedBytes: Data) -> PackagePublisherSignature? {
        PackagePublisherSignature(
            algorithm: algorithm,
            signature: Data("valid-signature:\(ResourceObjectStore.sha256Hex(signedBytes))".utf8)
        )
    }
}

/// 假验签器：仅当算法匹配且签名为确定性期望值时通过。
private struct T36FakeSignatureVerifier: PackageSignatureVerifier {
    func verifyPackageSignature(
        _ signature: PackagePublisherSignature,
        signedBytes: Data
    ) -> PackageSignatureVerificationResult {
        let expected = T36FakeSigner.sign(signedBytes)
        if signature.algorithm == T36FakeSigner.algorithm, let expected,
            signature.signature == expected.signature {
            return .valid(algorithm: signature.algorithm)
        }
        return .invalid(algorithm: signature.algorithm, reason: "fake signature mismatch")
    }
}

// MARK: - 测试

final class PackageToolCommandTests: XCTestCase {
    private let hostArchitecture = "macos-arm64"

    private func makeTool() -> PackageTool {
        PackageTool(
            hostArchitecture: hostArchitecture,
            signer: T36FakeSigner.sign,
            signatureVerifier: T36FakeSignatureVerifier()
        )
    }

    // MARK: 辅助

    private func rootURL(_ storage: TemporaryPluginStorage, _ relativePath: String) -> URL {
        var url = storage.rootDirectoryURL
        for component in relativePath.split(separator: "/") {
            url = url.appendingPathComponent(String(component))
        }
        return url
    }

    private func writeText(_ storage: TemporaryPluginStorage, _ relativePath: String, _ text: String) throws {
        try storage.write(Data(text.utf8), to: relativePath)
    }

    private func readText(_ storage: TemporaryPluginStorage, _ relativePath: String) throws -> String {
        String(decoding: try storage.read(from: relativePath), as: UTF8.self)
    }

    private func decodeManifest(_ text: String) throws -> PluginManifest {
        try PluginManifest(json: try StrictJSON.parse(text), path: .root)
    }

    private func enumeratedPaths(at url: URL) throws -> [String] {
        try DirectoryPackageFileSystemBackend(rootURL: url)
            .enumeratePackageEntries().map(\.relativePath).sorted()
    }

    /// 标准 process 源包：清单（T04 正例）+ 双架构入口 + 资源文件。
    private func writeProcessSource(_ storage: TemporaryPluginStorage, in directory: String) throws {
        try writeText(storage, "\(directory)/manifest.json", ManifestFixtures.processManifestJSON)
        try writeText(storage, "\(directory)/bin/macos-arm64/text-tools", "arm64-binary")
        try writeText(storage, "\(directory)/bin/macos-x86_64/text-tools", "x86-binary")
        try writeText(storage, "\(directory)/resources/readme.txt", "hello package")
    }

    private func packageStandard(
        _ storage: TemporaryPluginStorage, tool: PackageTool, output: String
    ) throws -> URL {
        try writeProcessSource(storage, in: "src")
        let outputURL = rootURL(storage, output)
        _ = try tool.package(
            sourceDirectory: rootURL(storage, "src"), outputDirectory: outputURL, architecture: nil
        )
        return outputURL
    }

    /// 未签名（开发口径）工具：signer 恒为 nil，verify 报告开发未签名。
    private func makeUnsignedTool() -> PackageTool {
        PackageTool(
            hostArchitecture: hostArchitecture,
            signer: { _ in nil },
            signatureVerifier: T36FakeSignatureVerifier()
        )
    }

    /// 以 ditto --keepParent 打 ZIP（与构建脚本同口径）。
    private func makeZipArchive(
        _ storage: TemporaryPluginStorage, packageRelativePath: String, zipRelativePath: String
    ) throws -> URL {
        let packageURL = rootURL(storage, packageRelativePath)
        let zipURL = rootURL(storage, zipRelativePath)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--keepParent", packageURL.path, zipURL.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return zipURL
    }

    /// 每次新建存储实例读盘（避免同实例快照缓存掩盖 install 落盘结果）。
    private func freshManagementStore(at dataDirectory: URL) -> PluginManagementStore {
        PluginManagementStore(directory: dataDirectory, clock: SystemMonotonicOperationClock())
    }

    private func installDestination(dataDirectory: URL) throws -> URL {
        try PluginPlatformPackageLayout.packageDirectory(
            platformDirectory: dataDirectory,
            pluginID: PluginID("com.example.text-tools"),
            version: SemanticVersion(parsing: "1.0.0")
        )
    }

    private func assertThrowsToolError<T>(
        _ expectedCategory: String,
        file: StaticString = #filePath, line: UInt = #line,
        _ body: () throws -> T
    ) {
        do {
            _ = try body()
            XCTFail("期望结构化失败（\(expectedCategory)）但调用成功", file: file, line: line)
        } catch let error as PackageToolError {
            XCTAssertEqual(error.category, expectedCategory, "错误类别不符：\(error)", file: file, line: line)
        } catch {
            XCTFail("应抛 PackageToolError（\(expectedCategory)），实际：\(error)", file: file, line: line)
        }
    }

    private func assertLockValues(in lockText: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(PackageToolVersionLock.protocolVersion, ProtocolVersion.v1, file: file, line: line)
        XCTAssertEqual(PackageToolVersionLock.manifestVersion, ManifestSpecVersion.v1, file: file, line: line)
        XCTAssertEqual(PackageToolVersionLock.workflowVersion, WorkflowSpecVersion.v1, file: file, line: line)
        XCTAssertTrue(
            lockText.contains("protocolVersion: \(ProtocolVersion.v1.major)"),
            "plugin.lock 协议版本须锁定为 SDK 常量：\(lockText)", file: file, line: line
        )
        XCTAssertTrue(
            lockText.contains("hostAPI: \(PackageToolVersionLock.hostAPI.description)"),
            "plugin.lock hostAPI 须锁定为派生常量：\(lockText)", file: file, line: line
        )
        XCTAssertTrue(
            lockText.contains("manifestVersion: \(ManifestSpecVersion.v1)"),
            "plugin.lock 清单版本须锁定为 SDK 常量：\(lockText)", file: file, line: line
        )
    }

    // MARK: new 两模板

    func testNewSwiftTemplateExactFilesManifestAndLock() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let output = rootURL(storage, "tpl-swift")

        let result = try tool.createTemplate(at: output, template: .swift)

        let expected = ["README.md", "Sources/ExamplePlugin.swift", "manifest.json", "plugin.lock"].sorted()
        XCTAssertEqual(result.files, expected)
        XCTAssertEqual(try enumeratedPaths(at: output), expected)

        let manifestText = try readText(storage, "tpl-swift/manifest.json")
        XCTAssertTrue(
            ManifestValidator.validateManifest(manifestText).isEmpty,
            "Swift 模板 manifest 应被 ManifestValidator 接受"
        )
        let manifest = try decodeManifest(manifestText)
        XCTAssertEqual(manifest.manifestVersion, ManifestSpecVersion.v1)
        XCTAssertEqual(manifest.hostAPI, PackageToolVersionLock.hostAPI)
        XCTAssertEqual(manifest.hostAPI.description, ">=1.0.0 <2.0.0")

        if case .inProcess(let execution) = manifest.execution {
            XCTAssertEqual(execution.module, "ExamplePluginModule")
            XCTAssertEqual(execution.entrySymbol, "mactool_example_entry")
            let sourceText = try readText(storage, "tpl-swift/Sources/ExamplePlugin.swift")
            XCTAssertTrue(sourceText.contains(execution.module ?? ""), "入口源须声明 manifest 的模块")
            XCTAssertTrue(sourceText.contains(execution.entrySymbol ?? ""), "入口源须含声明的入口符号")
        } else {
            XCTFail("Swift 模板执行方式应为 inProcess")
        }

        assertLockValues(in: try readText(storage, "tpl-swift/plugin.lock"))
    }

    func testNewDeclarativeTemplateExactFilesManifestAndLock() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let output = rootURL(storage, "tpl-declarative")

        let result = try tool.createTemplate(at: output, template: .declarative)

        let expected = ["README.md", "manifest.json", "plugin.lock", "workflows/main.json"].sorted()
        XCTAssertEqual(result.files, expected)
        XCTAssertEqual(try enumeratedPaths(at: output), expected)

        let manifestText = try readText(storage, "tpl-declarative/manifest.json")
        let workflowData = try storage.read(from: "tpl-declarative/workflows/main.json")
        let workflowText = String(decoding: workflowData, as: UTF8.self)
        XCTAssertTrue(
            ManifestValidator.validateManifest(manifestText).isEmpty,
            "声明式模板 manifest 应被 ManifestValidator 接受"
        )
        XCTAssertTrue(
            ManifestValidator.validateDeclarativeManifest(
                [UInt8](manifestText.utf8),
                workflowFiles: ["workflows/main.json": [UInt8](workflowData)]
            ).isEmpty,
            "声明式模板（清单 + 工作流文件）应通过联合校验"
        )
        XCTAssertTrue(WorkflowValidator.validate(workflowText).isEmpty, "模板工作流定义应合法")
        XCTAssertTrue(workflowText.contains("\"workflowVersion\""), "工作流须声明 workflowVersion")
        // workflowVersion 的值由上面的 WorkflowValidator 空结果锁定为 WorkflowSpecVersion.v1。

        let manifest = try decodeManifest(manifestText)
        XCTAssertEqual(manifest.manifestVersion, ManifestSpecVersion.v1)
        XCTAssertEqual(manifest.hostAPI, PackageToolVersionLock.hostAPI)
        if case .declarative(let execution) = manifest.execution {
            XCTAssertEqual(execution.workflowPath, "workflows/main.json")
        } else {
            XCTFail("声明式模板执行方式应为 declarative")
        }

        assertLockValues(in: try readText(storage, "tpl-declarative/plugin.lock"))
    }

    func testNewSwiftProcessTemplateExactFilesManifestAndLock() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let output = rootURL(storage, "tpl-swift-process")
        let executable = "ExampleProcessPlugin.app/Contents/MacOS/ExampleProcessPlugin"
        let pluginID = "com.example.swift-process-template"

        // CLI 解析：--template swift-process（空格与等号两种形态）。
        XCTAssertEqual(
            try PackageTool.parseArguments(["new", "out", "--template", "swift-process"]),
            .create(template: .swiftProcess, outputDirectory: "out")
        )
        XCTAssertEqual(
            try PackageTool.parseArguments(["new", "out", "--template=swift-process"]),
            .create(template: .swiftProcess, outputDirectory: "out")
        )

        let result = try tool.createTemplate(at: output, template: .swiftProcess)

        let expected = [
            "README.md",
            "Sources/Contracts/ExampleCatalog.swift",
            "Sources/Runner/ExampleMain.swift",
            "Sources/Runtime/ExampleInstance.swift",
            "manifest.json",
            "plugin.lock"
        ].sorted()
        XCTAssertEqual(result.files, expected)
        XCTAssertEqual(try enumeratedPaths(at: output), expected)

        let manifestText = try readText(storage, "tpl-swift-process/manifest.json")
        XCTAssertTrue(
            ManifestValidator.validateManifest(manifestText).isEmpty,
            "Swift Process 模板 manifest 应被 ManifestValidator 接受"
        )
        let manifest = try decodeManifest(manifestText)
        XCTAssertEqual(manifest.manifestVersion, ManifestSpecVersion.v1)
        XCTAssertEqual(manifest.hostAPI, PackageToolVersionLock.hostAPI)
        XCTAssertEqual(manifest.id.rawValue, pluginID)
        XCTAssertEqual(manifest.version.description, "0.1.0")
        XCTAssertTrue(
            manifestText.contains("onCommand:\(pluginID).status"),
            "激活事件应为 onCommand:<id>.status"
        )
        XCTAssertEqual(
            manifest.contributions.commands.map(\.id.rawValue),
            ["\(pluginID).status", "\(pluginID).open"]
        )
        XCTAssertEqual(manifest.contributions.menus.count, 1)
        XCTAssertEqual(manifest.contributions.menus.first?.location, "native-example")
        XCTAssertEqual(manifest.contributions.menus.first?.command.rawValue, "\(pluginID).open")
        XCTAssertTrue(manifest.capabilities.isEmpty, "模板骨架不申请宿主能力")
        if case .process(let execution) = manifest.execution {
            XCTAssertEqual(execution.protocolVersion, ProtocolVersion.v1)
            XCTAssertEqual(execution.entrypoints, [
                "macos-arm64": executable,
                "macos-x86_64": executable
            ])
        } else {
            XCTFail("Swift Process 模板执行方式应为 process")
        }

        let catalogText = try readText(storage, "tpl-swift-process/Sources/Contracts/ExampleCatalog.swift")
        XCTAssertTrue(catalogText.contains("public enum ExampleCatalog"))
        XCTAssertTrue(catalogText.contains(pluginID))
        XCTAssertTrue(catalogText.contains(executable))
        XCTAssertTrue(catalogText.contains(#"onCommand:\(pluginID).status"#))
        XCTAssertTrue(catalogText.contains("menuCommandIDs"))

        let runnerText = try readText(storage, "tpl-swift-process/Sources/Runner/ExampleMain.swift")
        XCTAssertTrue(runnerText.contains("\"--mcp\""))
        XCTAssertTrue(runnerText.contains("DispatchSemaphore"))
        XCTAssertTrue(runnerText.contains("Task.detached"))
        XCTAssertTrue(runnerText.contains("printManifestIfRequested"))
        XCTAssertTrue(runnerText.contains("ignoreSIGPIPE()"))
        XCTAssertTrue(runnerText.contains("setActivationPolicy(.accessory)"))
        XCTAssertTrue(runnerText.contains("runStandardIO"))
        XCTAssertTrue(runnerText.contains("ExternalPluginMCP.run"))
        XCTAssertTrue(runnerText.contains("name: \"echo\""), "MCP 须提供 echo 示例工具")

        let instanceText = try readText(storage, "tpl-swift-process/Sources/Runtime/ExampleInstance.swift")
        XCTAssertTrue(instanceText.contains("final class ExampleInstance: PluginModule, NativePlugin"))
        XCTAssertTrue(instanceText.contains("\"status\""))
        XCTAssertTrue(instanceText.contains("\"running\""))
        XCTAssertTrue(instanceText.contains("窗口尚未实现（模板骨架）"), "open 须为明确的骨架桩错误")

        assertLockValues(in: try readText(storage, "tpl-swift-process/plugin.lock"))

        // 构建产物就位后（.app 入口文件存在）validatePackage 方可通过；
        // 与 README 的 staging 流程一致。
        try writeText(storage, "tpl-swift-process/\(executable)", "built-binary-placeholder")
        let validated = try tool.validatePackage(at: output)
        XCTAssertEqual(validated.pluginID, pluginID)
        XCTAssertEqual(validated.executionMode, "process")
        XCTAssertEqual(validated.entrypointPaths, [executable])
    }

    func testNewRejectsNonEmptyDirectory() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        try writeText(storage, "existing/readme.txt", "keep me")
        let tool = makeTool()
        let output = rootURL(storage, "existing")

        assertThrowsToolError("destinationNotEmpty") {
            try tool.createTemplate(at: output, template: .swift)
        }
        assertThrowsToolError("destinationNotEmpty") {
            try tool.run(arguments: ["new", output.path, "--template", "declarative"])
        }
        XCTAssertEqual(try readText(storage, "existing/readme.txt"), "keep me", "拒绝时不得覆盖既有文件")
    }

    func testNewViaRunArgumentsSummaryHasNoAbsolutePath() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let output = rootURL(storage, "tpl-run")
        let summary = try makeTool().run(arguments: ["new", output.path, "--template", "swift"])
        XCTAssertTrue(summary.contains("new: ok template=swift"), summary)
        XCTAssertTrue(summary.contains("manifest.json"), summary)
        XCTAssertFalse(summary.contains(storage.rootDirectoryURL.path), "成功输出不得夹带绝对路径：\(summary)")
    }

    // MARK: validate

    func testValidateLegalProcessPackagePasses() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        try writeProcessSource(storage, in: "src")

        let result = try makeTool().validatePackage(at: rootURL(storage, "src"))
        XCTAssertEqual(result.pluginID, "com.example.text-tools")
        XCTAssertEqual(result.version, "1.0.0")
        XCTAssertEqual(result.executionMode, "process")
        XCTAssertEqual(result.entrypointPaths, [
            "bin/macos-arm64/text-tools", "bin/macos-x86_64/text-tools"
        ])
    }

    func testValidateIllegalManifestSchemaFails() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        // 删除必需字段 id：冻结 Schema 层拒绝。
        let broken = ManifestFixtures.replacing(
            ManifestFixtures.processManifestJSON, "\"id\": \"com.example.text-tools\",", ""
        )
        try writeText(storage, "src/manifest.json", broken)
        try writeText(storage, "src/bin/macos-arm64/text-tools", "arm64-binary")
        try writeText(storage, "src/bin/macos-x86_64/text-tools", "x86-binary")

        assertThrowsToolError("invalidManifest") {
            try makeTool().validatePackage(at: rootURL(storage, "src"))
        }
    }

    func testValidateMissingEntrypointFails() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        try writeText(storage, "src/manifest.json", ManifestFixtures.processManifestJSON)
        try writeText(storage, "src/bin/macos-arm64/text-tools", "arm64-binary")
        // 缺少 macos-x86_64 入口文件。

        do {
            _ = try makeTool().validatePackage(at: rootURL(storage, "src"))
            XCTFail("入口缺失应被拒绝")
        } catch let error as PackageToolError {
            XCTAssertEqual(error.category, "missingEntrypoint")
            XCTAssertTrue(error.description.contains("bin/macos-x86_64/text-tools"), "\(error)")
        }
    }

    func testValidatePackageOutsideReferenceFails() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        // 入口声明为包外路径（目录穿越）：清单解码层拒绝。
        let escaping = ManifestFixtures.replacing(
            ManifestFixtures.processManifestJSON, "bin/macos-arm64/text-tools", "../evil"
        )
        try writeText(storage, "src/manifest.json", escaping)
        try writeText(storage, "src/bin/macos-x86_64/text-tools", "x86-binary")

        assertThrowsToolError("invalidManifest") {
            try makeTool().validatePackage(at: rootURL(storage, "src"))
        }
    }

    func testRunValidateSuccessAndFailureStates() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        try writeProcessSource(storage, in: "src")
        let tool = makeTool()

        let summary = try tool.run(arguments: ["validate", rootURL(storage, "src").path])
        XCTAssertTrue(summary.contains("validate: ok com.example.text-tools@1.0.0"), summary)
        XCTAssertFalse(summary.contains(storage.rootDirectoryURL.path), "成功输出不得夹带绝对路径：\(summary)")

        try writeText(storage, "bad/manifest.json", "{\"manifestVersion\": 1}")
        assertThrowsToolError("invalidManifest") {
            try tool.run(arguments: ["validate", rootURL(storage, "bad").path])
        }
    }

    // MARK: package → verify 往返

    func testPackageVerifyRoundTripAndIntegrityHygiene() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        try writeProcessSource(storage, in: "src")
        let output = rootURL(storage, "pkg")

        let result = try tool.package(
            sourceDirectory: rootURL(storage, "src"), outputDirectory: output, architecture: "macos-arm64"
        )
        XCTAssertEqual(result.pluginID, "com.example.text-tools")
        XCTAssertEqual(result.architecture, "macos-arm64")
        XCTAssertEqual(result.signatureAlgorithm, T36FakeSigner.algorithm)
        XCTAssertEqual(result.files, [
            "bin/macos-arm64/text-tools", "bin/macos-x86_64/text-tools",
            "manifest.json", "resources/readme.txt"
        ])

        let integrityText = try readText(storage, "pkg/integrity.json")
        XCTAssertTrue(integrityText.contains("com.example.text-tools"))
        XCTAssertTrue(integrityText.contains(T36FakeSigner.algorithm))
        XCTAssertFalse(
            integrityText.contains(storage.rootDirectoryURL.path),
            "integrity.json 不得夹带源目录绝对开发路径"
        )
        XCTAssertFalse(integrityText.contains(output.path), "integrity.json 不得夹带输出绝对路径")
        XCTAssertFalse(integrityText.lowercased().contains("token"), "不得夹带凭据样例")

        let report = try tool.verifyPackage(at: output)
        XCTAssertEqual(report.pluginID.rawValue, "com.example.text-tools")
        XCTAssertEqual(report.fileCount, 4)
        XCTAssertEqual(report.hostArchitecture, hostArchitecture)
        XCTAssertEqual(report.signatureStatus, .verified(algorithm: T36FakeSigner.algorithm))
        XCTAssertEqual(report.mode, .release, "签名存在须按发布口径验签")
    }

    func testUniversalPackageDeclaresBothArchitectures() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup(); assertNoLeaks(counter) }
        let tool = makeTool()
        try writeProcessSource(storage, in: "src")
        let output = rootURL(storage, "pkg")
        _ = try tool.package(sourceDirectory: rootURL(storage, "src"), outputDirectory: output,
                             architecture: "macos-universal")
        let data = try Data(contentsOf: output.appendingPathComponent("integrity.json"))
        let integrity = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(integrity["declaredArchitectures"] as? [String])), ["macos-arm64", "macos-x86_64"])
        _ = try tool.verifyPackage(at: output)
    }

    func testPackageVerifyTamperedByteFails() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let output = try packageStandard(storage, tool: tool, output: "pkg")
        // 同长异字节篡改一字节。
        try writeText(storage, "pkg/resources/readme.txt", "hello packagX")

        assertThrowsToolError("verificationFailed") {
            try tool.verifyPackage(at: output)
        }
    }

    func testPackageVerifyExtraFileFails() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let output = try packageStandard(storage, tool: tool, output: "pkg")
        try writeText(storage, "pkg/resources/extra.txt", "unlisted")

        assertThrowsToolError("verificationFailed") {
            try tool.verifyPackage(at: output)
        }
    }

    func testPackageVerifyMissingFileFails() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let output = try packageStandard(storage, tool: tool, output: "pkg")
        try storage.removeItem(at: "pkg/resources/readme.txt")

        assertThrowsToolError("verificationFailed") {
            try tool.verifyPackage(at: output)
        }
    }

    func testPackageSignatureDeterministicForSameInput() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        try writeProcessSource(storage, in: "src")
        _ = try tool.package(
            sourceDirectory: rootURL(storage, "src"),
            outputDirectory: rootURL(storage, "pkg-a"), architecture: nil
        )
        _ = try tool.package(
            sourceDirectory: rootURL(storage, "src"),
            outputDirectory: rootURL(storage, "pkg-b"), architecture: nil
        )
        XCTAssertEqual(
            try storage.read(from: "pkg-a/integrity.json"),
            try storage.read(from: "pkg-b/integrity.json"),
            "同输入同签名：两次打包 integrity.json 须逐字节一致"
        )
        XCTAssertEqual(
            T36FakeSigner.sign(Data("fixed".utf8)),
            T36FakeSigner.sign(Data("fixed".utf8)),
            "签名闭包注入确定性（同输入同签名）"
        )
    }

    func testVerifyUnsignedPackageReportsDevelopmentUnsigned() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let unsignedTool = PackageTool(
            hostArchitecture: hostArchitecture,
            signer: { _ in nil },
            signatureVerifier: T36FakeSignatureVerifier()
        )
        let output = try packageStandard(storage, tool: unsignedTool, output: "pkg")

        let report = try unsignedTool.verifyPackage(at: output)
        XCTAssertEqual(report.mode, .development)
        XCTAssertEqual(report.signatureStatus, .unsignedDevelopment)
        XCTAssertFalse(report.signatureStatus.isVerified, "未签名绝不冒充已验证签名")
    }

    func testPackageInvalidSourceWritesNothing() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        try writeText(storage, "src/manifest.json", "{\"manifestVersion\": 1}")
        let output = rootURL(storage, "pkg-out")

        assertThrowsToolError("invalidManifest") {
            try makeTool().package(
                sourceDirectory: rootURL(storage, "src"), outputDirectory: output, architecture: nil
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), "校验失败不得写出部分包")
    }

    // MARK: install（MECH-9）

    func testInstallFromDirectoryCreatesLayoutRecordAndPreservesOtherRecords() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup(); assertNoLeaks(counter) }
        let tool = makeTool()
        let package = try packageStandard(storage, tool: tool, output: "pkg")
        let dataDirectory = rootURL(storage, "data")

        // 预置一条无关记录：install 后其全部字段须原样保留。
        let otherID = try PluginID("com.example.other")
        let storedOther = try freshManagementStore(at: dataDirectory).upsert(
            try ManagedPluginRecord(
                pluginID: otherID,
                activeVersion: try SemanticVersion(parsing: "2.0.0"),
                enabledIntent: true,
                grantedCapabilities: [try CapabilityID("clipboard.read")],
                configurationMetadata: .object(["label": .string("keep-me")]),
                updatedAtMilliseconds: 0
            )
        )

        let summary = try tool.run(arguments: ["install", package.path, "--data-dir", dataDirectory.path])
        XCTAssertEqual(
            summary, "install: ok com.example.text-tools@1.0.0 -> packages/com.example.text-tools/1.0.0"
        )
        XCTAssertFalse(summary.contains(storage.rootDirectoryURL.path), "成功输出不得夹带绝对路径：\(summary)")

        let destination = try installDestination(dataDirectory: dataDirectory)
        XCTAssertEqual(try enumeratedPaths(at: destination), [
            "bin/macos-arm64/text-tools", "bin/macos-x86_64/text-tools",
            "integrity.json", "manifest.json", "resources/readme.txt"
        ])
        // 目录输入经暂存复制安装，原包目录保持不动。
        XCTAssertTrue(FileManager.default.fileExists(atPath: package.appendingPathComponent("manifest.json").path))
        // 不创建 current 软链（由宿主启动/激活时对齐）。
        let current = PluginPlatformPackageLayout.stablePackageDirectory(
            platformDirectory: dataDirectory, pluginID: try PluginID("com.example.text-tools")
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: current.path))
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: current.path))

        let store = freshManagementStore(at: dataDirectory)
        let record = try XCTUnwrap(try store.record(for: PluginID("com.example.text-tools")))
        XCTAssertEqual(record.activeVersion.description, "1.0.0")
        XCTAssertFalse(record.enabledIntent, "全新安装启用意图恒为 false")
        XCTAssertTrue(record.grantedCapabilities.isEmpty)
        XCTAssertEqual(record.configurationMetadata, .object([:]))
        XCTAssertEqual(record.schemaVersion, ManagedPluginRecord.currentSchemaVersion)
        XCTAssertGreaterThan(record.updatedAtMilliseconds, 0)
        XCTAssertEqual(try XCTUnwrap(try store.record(for: otherID)), storedOther)
        XCTAssertEqual(try store.allRecords().count, 2)
    }

    func testInstallFromZipCreatesLayoutAndRecord() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup(); assertNoLeaks(counter) }
        let tool = makeTool()
        _ = try packageStandard(storage, tool: tool, output: "pkg")
        let zipURL = try makeZipArchive(storage, packageRelativePath: "pkg", zipRelativePath: "pkg.zip")
        let dataDirectory = rootURL(storage, "data")

        let result = try tool.installPackage(at: zipURL, dataDirectory: dataDirectory, trustDevelopment: false)
        XCTAssertEqual(result.pluginID, "com.example.text-tools")
        XCTAssertEqual(result.version, "1.0.0")
        XCTAssertEqual(result.destinationRelativePath, "packages/com.example.text-tools/1.0.0")
        XCTAssertEqual(result.signatureStatus, "已验证签名（\(T36FakeSigner.algorithm)）")

        let destination = try installDestination(dataDirectory: dataDirectory)
        XCTAssertEqual(try enumeratedPaths(at: destination), [
            "bin/macos-arm64/text-tools", "bin/macos-x86_64/text-tools",
            "integrity.json", "manifest.json", "resources/readme.txt"
        ])
        let record = try XCTUnwrap(
            try freshManagementStore(at: dataDirectory).record(for: PluginID("com.example.text-tools"))
        )
        XCTAssertEqual(record.activeVersion.description, "1.0.0")
        XCTAssertFalse(record.enabledIntent)
    }

    func testInstallDuplicateRejectedAndOriginalUntouched() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup(); assertNoLeaks(counter) }
        let tool = makeTool()
        let package = try packageStandard(storage, tool: tool, output: "pkg")
        let dataDirectory = rootURL(storage, "data")
        _ = try tool.installPackage(at: package, dataDirectory: dataDirectory, trustDevelopment: false)

        let destination = try installDestination(dataDirectory: dataDirectory)
        let manifestBefore = try Data(contentsOf: destination.appendingPathComponent("manifest.json"))
        let recordBefore = try XCTUnwrap(
            try freshManagementStore(at: dataDirectory).record(for: PluginID("com.example.text-tools"))
        )

        assertThrowsToolError("installDestinationExists") {
            try tool.installPackage(at: package, dataDirectory: dataDirectory, trustDevelopment: false)
        }
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("manifest.json")), manifestBefore
        )
        let store = freshManagementStore(at: dataDirectory)
        XCTAssertEqual(try store.allRecords().count, 1)
        XCTAssertEqual(try XCTUnwrap(try store.record(for: PluginID("com.example.text-tools"))), recordBefore)
    }

    func testInstallTamperedPackageRejectedAndLeavesNoDestination() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup(); assertNoLeaks(counter) }
        let tool = makeTool()
        let package = try packageStandard(storage, tool: tool, output: "pkg")
        // 打包后篡改一字节：install 须以 verify 同口径拒绝且不落任何文件。
        try writeText(storage, "pkg/resources/readme.txt", "hello packagX")
        let dataDirectory = rootURL(storage, "data")

        assertThrowsToolError("verificationFailed") {
            try tool.installPackage(at: package, dataDirectory: dataDirectory, trustDevelopment: false)
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: try installDestination(dataDirectory: dataDirectory).path)
        )
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dataDirectory.appendingPathComponent(FilePluginManagementBackend.fileName).path
        ))
    }

    func testInstallDevelopmentWithoutTrustRejectedThenTrustedSucceeds() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup(); assertNoLeaks(counter) }
        let unsignedTool = makeUnsignedTool()
        let package = try packageStandard(storage, tool: unsignedTool, output: "pkg")
        let dataDirectory = rootURL(storage, "data")

        assertThrowsToolError("installTrustRequired") {
            try unsignedTool.installPackage(
                at: package, dataDirectory: dataDirectory, trustDevelopment: false
            )
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: try installDestination(dataDirectory: dataDirectory).path)
        )
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dataDirectory.appendingPathComponent(FilePluginManagementBackend.fileName).path
        ))

        // 显式 --trust-development 后同一开发包可安装，签名状态如实报告未签名。
        let result = try unsignedTool.installPackage(
            at: package, dataDirectory: dataDirectory, trustDevelopment: true
        )
        XCTAssertEqual(result.signatureStatus, "开发模式未签名")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: try installDestination(dataDirectory: dataDirectory).path
        ))
        let record = try XCTUnwrap(
            try freshManagementStore(at: dataDirectory).record(for: PluginID("com.example.text-tools"))
        )
        XCTAssertFalse(record.enabledIntent)
    }

    func testInstallArgumentParsingAndHelpText() throws {
        XCTAssertEqual(
            try PackageTool.parseArguments(["install", "pkg", "--data-dir", "data"]),
            .install(package: "pkg", dataDirectory: "data", trustDevelopment: false)
        )
        XCTAssertEqual(
            try PackageTool.parseArguments(["install", "pkg.zip", "--trust-development", "--data-dir=data"]),
            .install(package: "pkg.zip", dataDirectory: "data", trustDevelopment: true)
        )
        XCTAssertEqual(try PackageTool.parseArguments(["install", "--help"]), .help)

        let tool = makeTool()
        let cases: [[String]] = [
            ["install"],
            ["install", "pkg"],
            ["install", "pkg", "--data-dir"],
            ["install", "pkg", "--data-dir", "d", "--data-dir", "e"],
            ["install", "pkg", "--bogus", "--data-dir", "d"],
            ["install", "a", "b", "--data-dir", "d"]
        ]
        for arguments in cases {
            assertThrowsToolError("argumentError") {
                try tool.run(arguments: arguments)
            }
        }

        let help = try tool.run(arguments: ["--help"])
        XCTAssertTrue(help.contains("install"), help)
        XCTAssertTrue(help.contains("--data-dir"), help)
        XCTAssertTrue(help.contains("--trust-development"), help)
        XCTAssertTrue(help.contains("current"), "帮助须说明不创建 current 软链：\(help)")
    }

    // MARK: 参数错误与帮助

    func testArgumentErrorsAreStructured() {
        let tool = makeTool()
        let cases: [([String], String)] = [
            ([], "argumentError"),
            (["bogus-command"], "unknownCommand"),
            (["validate"], "argumentError"),
            (["validate", "a", "b"], "argumentError"),
            (["verify"], "argumentError"),
            (["package", "only-src"], "argumentError"),
            (["package", "src", "out", "--arch"], "argumentError"),
            (["package", "src", "out", "--arch", ""], "argumentError"),
            (["new", "out"], "argumentError"),
            (["new", "out", "--template", "bogus"], "argumentError"),
            (["new", "out", "--template"], "argumentError")
        ]
        for (arguments, category) in cases {
            assertThrowsToolError(category) {
                try tool.run(arguments: arguments)
            }
        }
    }

    /// Ed25519 真实签名往返：正确公钥 verify 通过；错误公钥与篡改均拒绝。
    func testEd25519SignedPackageVerifiesAndTamperFails() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        // 固定测试种子（32 字节），仅测试夹具，绝不用于发布签名。
        let seed = Data((0 ..< 32).map { UInt8($0) })
        let signer = try XCTUnwrap(PackageSigning.signer(seed: seed))
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let verifier = try XCTUnwrap(PackageSigning.verifier(publicKeyRaw: privateKey.publicKey.rawRepresentation))
        let tool = PackageTool(
            hostArchitecture: hostArchitecture,
            signer: signer,
            signatureVerifier: verifier
        )
        let outputURL = try packageStandard(storage, tool: tool, output: "pkg-signed")

        let integrityText = try readText(storage, "pkg-signed/integrity.json")
        XCTAssertTrue(integrityText.contains(PackageSigning.algorithm), integrityText)

        let summary = try tool.run(arguments: ["verify", outputURL.path])
        XCTAssertTrue(summary.contains("ok"), summary)

        // 错误公钥（另一测试种子派生）必须拒绝同一签名包。
        let otherSeed = Data((0 ..< 32).map { UInt8(255 - $0) })
        let otherKey = try Curve25519.Signing.PrivateKey(rawRepresentation: otherSeed)
        let wrongVerifier = try XCTUnwrap(
            PackageSigning.verifier(publicKeyRaw: otherKey.publicKey.rawRepresentation)
        )
        let wrongTool = PackageTool(
            hostArchitecture: hostArchitecture,
            signer: signer,
            signatureVerifier: wrongVerifier
        )
        XCTAssertThrowsError(try wrongTool.run(arguments: ["verify", outputURL.path]))

        // 篡改已包文件后（正确公钥）同样必须拒绝。
        try storage.write(Data("tampered".utf8), to: "pkg-signed/resources/readme.txt")
        XCTAssertThrowsError(try tool.run(arguments: ["verify", outputURL.path]))
    }

    func testHelpOutputsUsage() throws {
        let tool = makeTool()
        XCTAssertEqual(try PackageTool.parseArguments(["--help"]), .help)
        XCTAssertEqual(try PackageTool.parseArguments(["help"]), .help)
        for arguments in [["--help"], ["help"]] {
            let output = try tool.run(arguments: arguments)
            XCTAssertEqual(output, PackageTool.usageText)
            XCTAssertTrue(output.contains("validate"), output)
            XCTAssertTrue(output.contains("package"), output)
            XCTAssertTrue(output.contains("verify"), output)
            XCTAssertTrue(output.contains("new"), output)
        }
    }
}

// （全文无条件编译：由 MacToolPluginToolTests 目标承载，见文件头接线说明。）
