//
// TSPluginToolTests.swift
// MacTool 插件平台 · MacToolPluginToolTests
//
// W1 Track F TS 插件工具闭环单测：
// - new --template ts/ts-webview 骨架（文件清单精确、manifest 为
//   extensionHost 且被 ManifestValidator 接受、版本派生自锁定常量）；
// - validate（构建产物就位后）与 package 自动 noarch + verify 往返；
// - install --dev：等价信任开发未签名包且覆盖同版本已存在目录，
//   无 --dev 时信任/重复安装拒绝与旧安装保留；
// - mcp 参数解析与 runProxy 逐行转发到本地真实 MCPGatewayServer；
// - TSPluginDevSession：构建→校验→重载回调，失败保留旧代次。
//

import CoreTypes
import CryptoKit
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 确定性假签名（与 T36 同口径）

private enum TSFakeSigner {
    static let algorithm = "fake-ed25519"

    static func sign(_ signedBytes: Data) -> PackagePublisherSignature? {
        PackagePublisherSignature(
            algorithm: algorithm,
            signature: Data("valid-signature:\(ResourceObjectStore.sha256Hex(signedBytes))".utf8)
        )
    }
}

private struct TSFakeSignatureVerifier: PackageSignatureVerifier {
    func verifyPackageSignature(
        _ signature: PackagePublisherSignature,
        signedBytes: Data
    ) -> PackageSignatureVerificationResult {
        let expected = TSFakeSigner.sign(signedBytes)
        if signature.algorithm == TSFakeSigner.algorithm, let expected,
            signature.signature == expected.signature {
            return .valid(algorithm: signature.algorithm)
        }
        return .invalid(algorithm: signature.algorithm, reason: "fake signature mismatch")
    }
}

private struct TSProxyEchoError: Error, LocalizedError {
    var errorDescription: String? { "proxy echo 参数错误（测试）" }
}

/// 假 TS 构建器：记录次数、成功时落盘 dist 构建产物、失败时抛结构化错误。
private final class FakeTSBuilder: TSPluginBuilding, @unchecked Sendable {
    private let lock = NSLock()
    private var builds = 0
    var shouldFail = false

    var buildCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return builds
    }

    func build(packageDirectory: URL) throws {
        lock.lock()
        builds += 1
        let count = builds
        let failing = shouldFail
        lock.unlock()
        if failing {
            throw TSPluginBuildError.commandFailed(exitCode: 1)
        }
        let distURL = packageDirectory.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(at: distURL, withIntermediateDirectories: true)
        try Data("built-\(count)".utf8).write(to: distURL.appendingPathComponent("index.mjs"))
        let webDistURL = distURL.appendingPathComponent("web", isDirectory: true)
        if FileManager.default.fileExists(
            atPath: packageDirectory.appendingPathComponent("vite.config.ts").path
        ) {
            try FileManager.default.createDirectory(
                at: webDistURL, withIntermediateDirectories: true
            )
            try Data("web-\(count)".utf8).write(
                to: webDistURL.appendingPathComponent("index.html")
            )
        }
    }
}

/// 手动目录监听替身：start 保存回调，fire 同步触发，stop 清回调。
private final class FakeTSWatcher: DevDirectoryWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (Set<String>) -> Void)?
    private var runningFlag = false

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return runningFlag
    }

    func start(onChange: @escaping @Sendable (Set<String>) -> Void) {
        lock.lock()
        handler = onChange
        runningFlag = true
        lock.unlock()
    }

    func stop() {
        lock.lock()
        handler = nil
        runningFlag = false
        lock.unlock()
    }

    func fire(_ changedPaths: Set<String>) {
        lock.lock()
        let current = handler
        lock.unlock()
        current?(changedPaths)
    }
}

/// 重载事件记录盒。
private final class TSReloadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TSPluginDevRecord] = []

    func append(_ record: TSPluginDevRecord) {
        lock.lock()
        recorded.append(record)
        lock.unlock()
    }

    var events: [TSPluginDevRecord] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

final class TSPluginToolTests: XCTestCase {
    private let hostArchitecture = "macos-arm64"

    private func makeTool() -> PackageTool {
        PackageTool(
            hostArchitecture: hostArchitecture,
            signer: TSFakeSigner.sign,
            signatureVerifier: TSFakeSignatureVerifier()
        )
    }

    private func makeUnsignedTool() -> PackageTool {
        PackageTool(
            hostArchitecture: hostArchitecture,
            signer: { _ in nil },
            signatureVerifier: TSFakeSignatureVerifier()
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

    private func assertToolErrorCategory(
        _ expectedCategory: String,
        file: StaticString = #filePath, line: UInt = #line,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            XCTFail("期望结构化失败（\(expectedCategory)）但调用成功", file: file, line: line)
        } catch let error as PackageToolError {
            XCTAssertEqual(error.category, expectedCategory, "错误类别不符：\(error)", file: file, line: line)
        } catch {
            XCTFail("应抛 PackageToolError（\(expectedCategory)），实际：\(error)", file: file, line: line)
        }
    }

    /// 为模板生成的源包写入构建产物占位（模拟 esbuild/vite 输出）。
    private func writeBuiltOutput(_ storage: TemporaryPluginStorage, in directory: String, dir: String = "dist/index.mjs") throws {
        try writeText(storage, "\(directory)/\(dir)", "built-placeholder")
    }

    // MARK: new --template ts

    func testNewTSTemplateFilesManifestAndLock() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let output = rootURL(storage, "tpl-ts")

        XCTAssertEqual(
            try PackageTool.parseArguments(["new", "out", "--template", "ts"]),
            .create(template: .ts, outputDirectory: "out")
        )
        XCTAssertEqual(
            try PackageTool.parseArguments(["new", "out", "--template=ts"]),
            .create(template: .ts, outputDirectory: "out")
        )

        let result = try tool.createTemplate(at: output, template: .ts)
        XCTAssertEqual(result.files, [
            "README.md", "manifest.json", "package.json",
            "plugin.lock", "src/index.ts", "tsconfig.json"
        ])

        let manifestText = try readText(storage, "tpl-ts/manifest.json")
        XCTAssertTrue(
            ManifestValidator.validateManifest(manifestText).isEmpty,
            "ts 模板 manifest 应被 ManifestValidator 接受：\(ManifestValidator.validateManifest(manifestText))"
        )
        let manifest = try decodeManifest(manifestText)
        XCTAssertEqual(manifest.id.rawValue, "com.example.ts-template")
        XCTAssertEqual(manifest.hostAPI, PackageToolVersionLock.hostAPI)
        XCTAssertEqual(manifest.contributions.mcpTools.map(\.name), ["example_echo"])
        if case .extensionHost(let execution) = manifest.execution {
            XCTAssertEqual(execution.entry, "dist/index.mjs")
            XCTAssertNil(execution.webviewRoot)
        } else {
            XCTFail("ts 模板执行方式应为 extensionHost")
        }

        let packageText = try readText(storage, "tpl-ts/package.json")
            .replacingOccurrences(of: "\\/", with: "/")
        XCTAssertTrue(packageText.contains("@mactool/sdk"), packageText)
        XCTAssertTrue(
            packageText.contains("^\(PackageToolVersionLock.protocolVersion.major).0.0"),
            "sdk 版本须派生自版本锁定主版本：\(packageText)"
        )
        XCTAssertTrue(packageText.contains("esbuild"), packageText)
        let tsconfigText = try readText(storage, "tpl-ts/tsconfig.json")
        XCTAssertTrue(tsconfigText.contains("ES2022"), tsconfigText)
        let sourceText = try readText(storage, "tpl-ts/src/index.ts")
        XCTAssertTrue(sourceText.contains("com.example.ts-template"), sourceText)
        XCTAssertTrue(sourceText.contains("@mactool/sdk"), sourceText)
        XCTAssertTrue(sourceText.contains("definePlugin"), sourceText)
        let lockText = try readText(storage, "tpl-ts/plugin.lock")
        XCTAssertTrue(lockText.contains("protocolVersion: \(PackageToolVersionLock.protocolVersion.major)"), lockText)
        XCTAssertTrue(lockText.contains("hostAPI: \(PackageToolVersionLock.hostAPI.description)"), lockText)

        // 未构建（无 dist/index.mjs）时 validate 以 missingEntrypoint 拒绝；
        // 构建产物就位后 validate 通过且回报 extensionHost 入口。
        assertToolErrorCategory("missingEntrypoint") {
            _ = try tool.validatePackage(at: output)
        }
        try writeBuiltOutput(storage, in: "tpl-ts")
        let validated = try tool.validatePackage(at: output)
        XCTAssertEqual(validated.pluginID, "com.example.ts-template")
        XCTAssertEqual(validated.executionMode, "extensionHost")
        XCTAssertEqual(validated.entrypointPaths, ["dist/index.mjs"])
    }

    func testNewTSWebviewTemplateFilesManifestAndLock() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let output = rootURL(storage, "tpl-ts-webview")

        XCTAssertEqual(
            try PackageTool.parseArguments(["new", "out", "--template", "ts-webview"]),
            .create(template: .tsWebview, outputDirectory: "out")
        )

        let result = try tool.createTemplate(at: output, template: .tsWebview)
        XCTAssertEqual(result.files, [
            "README.md", "manifest.json", "package.json", "plugin.lock",
            "src/index.ts", "tsconfig.json", "vite.config.ts",
            "web/index.html", "web/main.ts"
        ])

        let manifestText = try readText(storage, "tpl-ts-webview/manifest.json")
        XCTAssertTrue(
            ManifestValidator.validateManifest(manifestText).isEmpty,
            "ts-webview 模板 manifest 应被 ManifestValidator 接受：\(ManifestValidator.validateManifest(manifestText))"
        )
        let manifest = try decodeManifest(manifestText)
        XCTAssertEqual(manifest.id.rawValue, "com.example.ts-webview-template")
        if case .extensionHost(let execution) = manifest.execution {
            XCTAssertEqual(execution.entry, "dist/index.mjs")
            XCTAssertEqual(execution.webviewRoot, "dist/web")
        } else {
            XCTFail("ts-webview 模板执行方式应为 extensionHost")
        }
        XCTAssertEqual(manifest.contributions.views.count, 1)
        XCTAssertEqual(manifest.contributions.views.first?.kind, .webview)
        XCTAssertEqual(manifest.contributions.views.first?.entry, "index.html")
        XCTAssertEqual(
            manifest.contributions.views.first?.command.rawValue,
            "com.example.ts-webview-template.open"
        )

        let viteText = try readText(storage, "tpl-ts-webview/vite.config.ts")
        XCTAssertTrue(viteText.contains("dist/web"), viteText)
        XCTAssertTrue(viteText.contains("base:"), viteText)
        let htmlText = try readText(storage, "tpl-ts-webview/web/index.html")
        XCTAssertTrue(htmlText.contains("main.ts"), htmlText)
        let webMainText = try readText(storage, "tpl-ts-webview/web/main.ts")
        XCTAssertTrue(webMainText.contains("com.example.ts-webview-template.run"), webMainText)
        let packageText = try readText(storage, "tpl-ts-webview/package.json")
        XCTAssertTrue(packageText.contains("vite"), packageText)

        try writeBuiltOutput(storage, in: "tpl-ts-webview")
        try writeText(storage, "tpl-ts-webview/dist/web/index.html", "<html>built</html>")
        let validated = try tool.validatePackage(at: output)
        XCTAssertEqual(validated.executionMode, "extensionHost")
        XCTAssertEqual(validated.entrypointPaths, ["dist/index.mjs"])
    }

    // MARK: package 自动 noarch + verify

    func testTSPackageDefaultsToNoarchAndVerifies() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let source = rootURL(storage, "src")
        _ = try tool.createTemplate(at: source, template: .ts)
        try writeBuiltOutput(storage, in: "src")
        let output = rootURL(storage, "pkg")

        let summary = try tool.run(arguments: ["package", source.path, output.path])
        XCTAssertTrue(summary.contains("arch=noarch"), summary)

        let result = try tool.package(
            sourceDirectory: source, outputDirectory: rootURL(storage, "pkg2"), architecture: nil
        )
        XCTAssertEqual(result.architecture, "noarch")

        let integrityText = try readText(storage, "pkg/integrity.json")
        XCTAssertTrue(integrityText.contains("noarch"), integrityText)
        XCTAssertFalse(integrityText.contains(storage.rootDirectoryURL.path))

        let report = try tool.verifyPackage(at: output)
        XCTAssertEqual(report.declaredArchitectures, ["noarch"])
        XCTAssertEqual(report.pluginID.rawValue, "com.example.ts-template")
    }

    // MARK: install --dev

    func testInstallDevTrustsUnsignedAndOverwritesSameVersion() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let unsignedTool = makeUnsignedTool()
        let source = rootURL(storage, "src")
        _ = try unsignedTool.createTemplate(at: source, template: .ts)
        try writeText(storage, "src/dist/index.mjs", "dist-v1")
        let package1 = rootURL(storage, "pkg1")
        _ = try unsignedTool.package(sourceDirectory: source, outputDirectory: package1, architecture: nil)
        let dataDirectory = rootURL(storage, "data")

        // 参数兼容：无 --dev 时仍为既有三参数构造（dev 缺省 false）；
        // --dev 解析为 trustDevelopment=false + dev=true（运行期二者等效）。
        XCTAssertEqual(
            try PackageTool.parseArguments(["install", package1.path, "--data-dir", dataDirectory.path]),
            .install(package: package1.path, dataDirectory: dataDirectory.path, trustDevelopment: false)
        )
        XCTAssertEqual(
            try PackageTool.parseArguments([
                "install", package1.path, "--data-dir", dataDirectory.path, "--dev"
            ]),
            .install(
                package: package1.path, dataDirectory: dataDirectory.path,
                trustDevelopment: false, dev: true
            )
        )

        // 未签名开发包无显式信任时拒绝，且不落任何文件。
        assertToolErrorCategory("installTrustRequired") {
            _ = try unsignedTool.run(arguments: [
                "install", package1.path, "--data-dir", dataDirectory.path
            ])
        }
        let destinationRelative = "data/packages/com.example.ts-template/0.1.0"
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: rootURL(storage, destinationRelative).path
        ))

        // --dev 等价 --trust-development：首次安装成功且如实保留未签名状态。
        let summary = try unsignedTool.run(arguments: [
            "install", package1.path, "--data-dir", dataDirectory.path, "--dev"
        ])
        XCTAssertEqual(
            summary,
            "install: ok com.example.ts-template@0.1.0 -> packages/com.example.ts-template/0.1.0"
        )
        XCTAssertEqual(try readText(storage, "\(destinationRelative)/dist/index.mjs"), "dist-v1")

        // 同版本再次安装（仅 --trust-development，无 --dev）：信任通过
        // 后仍以 installDestinationExists 拒绝且旧安装原样保留，证明
        // 覆盖能力只属于 --dev。
        assertToolErrorCategory("installDestinationExists") {
            _ = try unsignedTool.run(arguments: [
                "install", package1.path, "--data-dir", dataDirectory.path, "--trust-development"
            ])
        }
        XCTAssertEqual(try readText(storage, "\(destinationRelative)/dist/index.mjs"), "dist-v1")

        // 迭代构建 v2 后 --dev 覆盖安装成功，目标内容已更新。
        try writeText(storage, "src/dist/index.mjs", "dist-v2")
        let package2 = rootURL(storage, "pkg2")
        _ = try unsignedTool.package(sourceDirectory: source, outputDirectory: package2, architecture: nil)
        _ = try unsignedTool.run(arguments: [
            "install", package2.path, "--data-dir", dataDirectory.path, "--dev"
        ])
        XCTAssertEqual(try readText(storage, "\(destinationRelative)/dist/index.mjs"), "dist-v2")
    }

    // MARK: mcp 参数解析

    func testMCPArgumentParsingAndHelp() throws {
        XCTAssertEqual(try PackageTool.parseArguments(["mcp"]), .mcp(socketPath: nil))
        XCTAssertEqual(
            try PackageTool.parseArguments(["mcp", "--socket", "/tmp/x.sock"]),
            .mcp(socketPath: "/tmp/x.sock")
        )
        XCTAssertEqual(
            try PackageTool.parseArguments(["mcp", "--socket=/tmp/x.sock"]),
            .mcp(socketPath: "/tmp/x.sock")
        )
        XCTAssertEqual(try PackageTool.parseArguments(["mcp", "--help"]), .help)

        let tool = makeTool()
        let badCases: [[String]] = [
            ["mcp", "--socket"],
            ["mcp", "--socket", ""],
            ["mcp", "--bogus"],
            ["mcp", "positional"],
            ["mcp", "--socket", "a", "--socket", "b"]
        ]
        for arguments in badCases {
            assertToolErrorCategory("argumentError") {
                _ = try tool.run(arguments: arguments)
            }
        }

        XCTAssertTrue(
            MCPProxyCLI.defaultSocketPath().hasSuffix(
                "Library/Application Support/MacTool-Data/mcp.sock"
            ),
            MCPProxyCLI.defaultSocketPath()
        )
        let help = try tool.run(arguments: ["--help"])
        XCTAssertTrue(help.contains("mcp"), help)
        XCTAssertTrue(help.contains("--socket"), help)
        XCTAssertTrue(help.contains("--dev"), help)
        XCTAssertTrue(help.contains("ts-webview"), help)
        XCTAssertTrue(help.contains("noarch"), help)
    }

    // MARK: mcp 代理转发到真实网关

    private func makeAlphaEchoRegistry() throws -> MCPGatewayRegistry {
        let schema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("text")]),
            "properties": .object([
                "text": .object(["type": .string("string")])
            ])
        ])
        let manifest = try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string("com.example.alpha"),
            "name": .string("Alpha"),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("inProcess"),
                "module": .string("TestModule"),
                "entrySymbol": .string("mactool_test_entry")
            ]),
            "activation": .array([.string("onStartup")]),
            "contributions": .object([
                "commands": .array([.object([
                    "id": .string("com.example.alpha.echo"),
                    "title": .string("回显"),
                    "inputSchema": schema,
                    "outputSchema": schema
                ])]),
                "mcpTools": .array([.object([
                    "name": .string("alpha_echo"),
                    "description": .string("回显文本"),
                    "command": .string("com.example.alpha.echo"),
                    "inputSchema": schema
                ])])
            ])
        ]), path: .root)
        let catalog = PluginCatalog()
        try catalog.register(manifest)
        return MCPGatewayRegistry(catalog: catalog) { _ in true }
    }

    func testMCPProxyForwardsLinesToGatewaySocket() throws {
        let registry = try makeAlphaEchoRegistry()
        // sun_path 上限：短临时路径。
        let directoryPath = "/tmp/mactool-proxy-\(UUID().uuidString.prefix(8))"
        let socketPath = "\(directoryPath)/mcp.sock"
        let directoryURL = URL(fileURLWithPath: directoryPath)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let server = MCPGatewayServer(socketPath: socketPath, registry: registry) { _, _, input in
            guard case .object(let object) = input, case .string(let text)? = object["text"] else {
                throw TSProxyEchoError()
            }
            return .string(text)
        }
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: directoryURL)
        }
        try server.start()

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let requests: [JSONValue] = [
            .object([
                "jsonrpc": .string("2.0"), "id": .number(.int(1)),
                "method": .string("initialize"),
                "params": .object(["protocolVersion": .string("2024-11-05")])
            ]),
            .object([
                "jsonrpc": .string("2.0"),
                "method": .string("notifications/initialized")
            ]),
            .object([
                "jsonrpc": .string("2.0"), "id": .number(.int(2)),
                "method": .string("tools/list")
            ]),
            .object([
                "jsonrpc": .string("2.0"), "id": .number(.int(3)),
                "method": .string("tools/call"),
                "params": .object([
                    "name": .string("alpha_echo"),
                    "arguments": .object(["text": .string("via proxy")])
                ])
            ])
        ]
        for request in requests {
            inputPipe.fileHandleForWriting.write(
                Data((StrictJSON.encodeString(request) + "\n").utf8)
            )
        }
        try inputPipe.fileHandleForWriting.close()

        try MCPProxyCLI.runProxy(
            socketPath: socketPath,
            input: inputPipe.fileHandleForReading,
            output: outputPipe.fileHandleForWriting
        )
        try outputPipe.fileHandleForWriting.close()
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let outputText = String(decoding: outputData, as: UTF8.self)
        let lines = outputText.split(separator: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 3, "通知不应产生响应行：\(outputText)")
        guard lines.count == 3 else {
            return XCTFail("期望 3 行响应，实际：\(outputText)")
        }

        let responses = try lines.map { try StrictJSON.parse(String($0)) }
        XCTAssertEqual(responses[0]["id"], .number(.int(1)))
        XCTAssertEqual(responses[0]["result"]?["protocolVersion"], .string("2024-11-05"))
        XCTAssertEqual(responses[1]["id"], .number(.int(2)))
        XCTAssertEqual(
            responses[1]["result"]?["tools"]?[0]?["name"], .string("alpha_echo")
        )
        XCTAssertEqual(responses[2]["id"], .number(.int(3)))
        XCTAssertEqual(responses[2]["result"]?["isError"], .bool(false))
        XCTAssertEqual(
            responses[2]["result"]?["content"]?[0]?["text"], .string("via proxy")
        )
    }

    // MARK: TS dev 会话

    func testTSDevSessionBuildsReloadsAndKeepsPreviousOnFailure() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let directory = rootURL(storage, "ts-dev")
        _ = try tool.createTemplate(at: directory, template: .ts)

        let builder = FakeTSBuilder()
        let watcher = FakeTSWatcher()
        let recorder = TSReloadRecorder()
        let session = TSPluginDevSession(
            packageDirectory: directory,
            tool: tool,
            builder: builder,
            watcher: watcher,
            onReload: { recorder.append($0) }
        )

        let started = try session.start()
        XCTAssertEqual(started.pluginID, "com.example.ts-template")
        XCTAssertEqual(started.generation, 1)
        XCTAssertEqual(builder.buildCount, 1)
        XCTAssertTrue(watcher.isRunning)
        XCTAssertEqual(recorder.events.map(\.generation), [1])
        XCTAssertEqual(session.activeRecord, started)

        watcher.fire(["src/index.ts"])
        XCTAssertEqual(session.activeRecord?.generation, 2)
        XCTAssertEqual(builder.buildCount, 2)
        XCTAssertEqual(recorder.events.map(\.generation), [1, 2])
        XCTAssertEqual(session.generationSwitchCount, 1)

        // 构建失败：保留代次 2、不回调、构建次数仍递增（尝试过）。
        builder.shouldFail = true
        let failedOutcome = session.reload()
        guard case .keptPreviousBuildFailure = failedOutcome else {
            return XCTFail("构建失败应保留旧代次，实际：\(failedOutcome)")
        }
        XCTAssertEqual(session.activeRecord?.generation, 2)
        XCTAssertEqual(recorder.events.map(\.generation), [1, 2])
        XCTAssertTrue(watcher.isRunning, "失败不得停止监听")

        builder.shouldFail = false
        watcher.fire(["src/index.ts"])
        XCTAssertEqual(session.activeRecord?.generation, 3)
        XCTAssertEqual(recorder.events.map(\.generation), [1, 2, 3])

        session.stop()
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(watcher.isRunning)
        let buildsAfterStop = builder.buildCount
        watcher.fire(["src/index.ts"])
        XCTAssertEqual(builder.buildCount, buildsAfterStop, "停止后变更不得触发构建")
        XCTAssertEqual(session.handleChange(["src/index.ts"]), .noActiveSession)
    }

    func testTSDevSessionRejectsNonExtensionHostPackage() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let tool = makeTool()
        let directory = rootURL(storage, "swift-dev")
        _ = try tool.createTemplate(at: directory, template: .swift)

        let builder = FakeTSBuilder()
        let watcher = FakeTSWatcher()
        let session = TSPluginDevSession(
            packageDirectory: directory,
            tool: tool,
            builder: builder,
            watcher: watcher
        )
        XCTAssertThrowsError(try session.start()) { error in
            XCTAssertEqual(error as? TSPluginDevError, .notExtensionHost)
        }
        XCTAssertEqual(builder.buildCount, 0, "非 extensionHost 不得触发构建")
        XCTAssertFalse(watcher.isRunning)
        XCTAssertFalse(session.isActive)
    }
}
