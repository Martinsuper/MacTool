//
// TSPluginPlatformEndToEndTests.swift
// MacToolCoreTests（宿主集成测试面）
//
// W4 真实全链路：TSPlugins/passvault 本地 dist 经
// CryptoKit SHA-256 生成 integrity.json（noarch）并以 /usr/bin/zip
// 打成真实 .mactool-plugin.zip，经管理页 installPackage(from:)
// 走 PluginArchiveInstaller 解压 + 完整性验证安装；同一 Node
// Extension Host 内单插件全链路（命令面板/热键/WebView 根/MCP 网关）。
// （MarkReview 已于 2026-12-15 拆回独立 mark-review 项目，本机 MCP
// 改走 /Applications/mark-review.app；其全链路覆盖现由 PassVault
// 的真实插件承担，WebView 打开走下方 passvault open 断言。）
// PassVault 为纯 TS 独立加密内核（engine=pure-ts）：经
// MACTOOL_PASSVAULT_DATA_DIR 注入临时隔离数据目录，宿主侧以
// InMemoryPluginSecretStore + StubBiometricAuthenticator 注入
// 测试缝隙（零钥匙串弹窗、不依赖任何外部守护进程）。前提：先构建
// 本地 dist（SDK/Runtime/TSPlugins，--no-package-lock，产物不入库）。
//

import CryptoKit
import Darwin
import ExtensionTransport
import Foundation
@testable import MacTool
import PlatformServices
import PluginKernel
import PluginSDK
import PluginUI
import XCTest

/// 前置产物缺失等夹具失败（以错误失败而非 skip，保证门禁可感知）。
private struct E2EFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// 极简 Unix Socket 行客户端（MCP 网关调用，15 秒超时）。
private final class E2EUnixSocketLineClient: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    private let fd: Int32
    private var buffer: [UInt8] = []

    init(socketPath: String) throws {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < pathCapacity else { throw Failure(message: "socket 路径过长") }
        withUnsafeMutableBytes(of: &address) { raw in
            let pathOffset = raw.count - pathCapacity
            for (index, byte) in bytes.enumerated() { raw[pathOffset + index] = byte }
            raw[pathOffset + bytes.count] = 0
        }
        let socketFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw Failure(message: "socket 创建失败 errno \(Darwin.errno)") }
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        _ = Darwin.setsockopt(
            socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)
        )
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                Darwin.connect(socketFD, rebound, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let errorNumber = Darwin.errno
            Darwin.close(socketFD)
            throw Failure(message: "connect 失败 errno \(errorNumber)")
        }
        fd = socketFD
    }

    func send(_ value: JSONValue) throws {
        let data = Data((StrictJSON.encodeString(value) + "\n").utf8)
        var offset = data.startIndex
        while offset < data.endIndex {
            let written = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return Darwin.write(fd, base.advanced(by: offset), data.endIndex - offset)
            }
            guard written > 0 else { throw Failure(message: "write 失败 errno \(Darwin.errno)") }
            offset += written
        }
    }

    func receive() throws -> JSONValue {
        while let newlineIndex = buffer.firstIndex(of: 10) {
            let line = Array(buffer[..<newlineIndex])
            buffer.removeFirst(newlineIndex + 1)
            return try StrictJSON.parse(line)
        }
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = chunk.withUnsafeMutableBufferPointer { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { throw Failure(message: "read 结束/失败 errno \(Darwin.errno)") }
            buffer.append(contentsOf: chunk[..<count])
            if let newlineIndex = buffer.firstIndex(of: 10) {
                let line = Array(buffer[..<newlineIndex])
                buffer.removeFirst(newlineIndex + 1)
                return try StrictJSON.parse(line)
            }
        }
    }

    func close() { Darwin.close(fd) }
}

@MainActor
final class TSPluginPlatformEndToEndTests: XCTestCase {
    private let passVaultID = try! PluginID("com.mactool.ts.passvault")

    private struct Fixture {
        let platform: ProductionPluginPlatform
        let tempRoot: URL
        let socketDirectory: URL
        let mcpSocketPath: String
        /// 纯 TS PassVault 隔离数据目录（tempRoot/passvault-data）。
        let passVaultDataDir: URL
        /// fs 同步中继目录（tempRoot/passvault-relay）。
        let syncRelayDir: URL
        let clipboard: InMemoryClipboardPasteboard
    }

    private var repoRootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: 夹具装配

    /// 真实 ZIP 打包单插件并经管理页安装、启用、bootstrap 同 host 激活。
    private func makeFixture(startMCP: Bool) async throws -> Fixture {
        guard let nodeURL = NodeRuntimeLocator.locate() else {
            throw E2EFailure(message: "未定位 Node.js（NodeRuntimeLocator.locate() 为 nil）")
        }
        guard let scriptURL = ExtensionHostScriptLocator.locate() else {
            throw E2EFailure(message: "未找到 Runtime/ExtensionHost/dist/host.mjs，请先构建本地 dist")
        }
        let passSource = repoRootURL.appendingPathComponent("TSPlugins/passvault", isDirectory: true)
        for source in [passSource] {
            for required in ["dist/index.mjs", "dist/web/index.html", "manifest.json"] {
                let url = source.appendingPathComponent(required)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw E2EFailure(message: "插件构建产物缺失：\(url.path)，请先构建本地 dist")
                }
            }
        }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactool-ts-e2e-\(UUID().uuidString)", isDirectory: true)
        let baseDirectory = tempRoot.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        // 纯 TS PassVault：隔离数据目录（经环境变量注入子进程）与 fs 同步中继目录，
        // 均位于 tempRoot 下，随夹具回收一并删除；不依赖外部守护进程。
        let passVaultDataDir = tempRoot.appendingPathComponent("passvault-data", isDirectory: true)
        let syncRelayDir = tempRoot.appendingPathComponent("passvault-relay", isDirectory: true)
        try FileManager.default.createDirectory(at: passVaultDataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: syncRelayDir, withIntermediateDirectories: true)
        // sun_path < 104：MCP socket 使用 /tmp 短路径。
        let socketDirectory = URL(
            fileURLWithPath: "/tmp/mactool-mcp-\(UUID().uuidString.prefix(8))", isDirectory: true
        )
        try FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: true)
        let mcpSocketPath = socketDirectory.appendingPathComponent("mcp.sock").path
        let clipboard = InMemoryClipboardPasteboard()
        let platform = try XCTUnwrap(ProductionPluginPlatform.makeIfAvailable(
            baseDirectory: baseDirectory,
            extensionHostOptions: ExtensionHostComposition.Options(
                hostScriptPath: scriptURL.path,
                nodeExecutableURL: nodeURL,
                clipboardAdapter: clipboard,
                mcpSocketPath: mcpSocketPath,
                presentsPanels: false,
                additionalEnvironment: ["MACTOOL_PASSVAULT_DATA_DIR": passVaultDataDir.path],
                secretStore: InMemoryPluginSecretStore(),
                biometricAuthenticator: StubBiometricAuthenticator(
                    outcome: .init(authenticated: true)
                )
            ),
            startBackgroundServices: startMCP
        ))
        let packagingRoot = tempRoot.appendingPathComponent("packaging", isDirectory: true)
        let handler = platform.makePluginManagementPageHandler()
        for source in [passSource] {
            let zipURL = try makePluginZip(
                sourceDirectory: source, packagingRoot: packagingRoot
            )
            try await handler.installPackage(from: zipURL) { _ in true }
        }
        _ = try platform.managementStore.setEnabledIntent(true, for: passVaultID)
        let report = await platform.host.bootstrap()
        XCTAssertEqual(
            Set(report.activatedPluginIDs), [passVaultID],
            "bootstrap 应在同一 Extension Host 激活 PassVault：\(report.activatedPluginIDs)"
        )
        platform.extensionHostComposition.refreshCommandPalette()
        return Fixture(
            platform: platform, tempRoot: tempRoot,
            socketDirectory: socketDirectory, mcpSocketPath: mcpSocketPath,
            passVaultDataDir: passVaultDataDir, syncRelayDir: syncRelayDir,
            clipboard: clipboard
        )
    }

    private func shutdown(_ fixture: Fixture) async {
        await fixture.platform.shutdown()
        // passvault-data / passvault-relay 均在 tempRoot 下，一并回收。
        try? FileManager.default.removeItem(at: fixture.tempRoot)
        try? FileManager.default.removeItem(at: fixture.socketDirectory)
    }

    private func invoke(
        _ fixture: Fixture, pluginID: PluginID, suffix: String, input: JSONValue
    ) async throws -> JSONValue {
        let commandID = try CommandID("\(pluginID.rawValue).\(suffix)")
        return try await fixture.platform.host.invokeCommand(
            commandID: commandID, input: input,
            options: CallOptions(requestedTotalBudgetMs: 60_000)
        )
    }

    /// 并发命令执行（review/resolve 挂起期间主流程继续推进）：仅捕获宿主
    /// actor 引用与可发送值，避免 async let 发送 MainActor-isolated self。
    private func detachedInvoke(
        _ fixture: Fixture, pluginID: PluginID, suffix: String, input: JSONValue
    ) -> Task<JSONValue, Error> {
        let host = fixture.platform.host
        let commandID = try! CommandID("\(pluginID.rawValue).\(suffix)")
        return Task.detached {
            try await host.invokeCommand(
                commandID: commandID, input: input,
                options: CallOptions(requestedTotalBudgetMs: 60_000)
            )
        }
    }

    private func stringValue(_ json: JSONValue?, _ key: String) -> String? {
        guard let json, case .string(let value)? = json[key] else { return nil }
        return value
    }

    // MARK: 真实 ZIP 打包夹具

    /// 排除 node_modules 复制插件树、按暂存树逐文件算 SHA-256 生成 integrity.json、zip 打包。
    private func makePluginZip(sourceDirectory: URL, packagingRoot: URL) throws -> URL {
        let name = sourceDirectory.lastPathComponent
        let stage = packagingRoot.appendingPathComponent("\(name)-stage", isDirectory: true)
        try copyPluginTree(from: sourceDirectory, to: stage)
        let manifestData = try Data(
            contentsOf: stage.appendingPathComponent("manifest.json")
        )
        let manifest = try PluginManifest(json: StrictJSON.parse(manifestData))
        var fileEntries: [JSONValue] = []
        for file in try collectPackageFiles(at: stage) where file.relativePath != "integrity.json" {
            let bytes = try Data(contentsOf: file.url)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            fileEntries.append(.object([
                "relativePath": .string(file.relativePath),
                "byteCount": .number(.int(Int64(bytes.count))),
                "sha256Hex": .string(digest),
                "kind": .string("regularFile")
            ]))
        }
        let integrity: JSONValue = .object([
            "pluginID": .string(manifest.id.rawValue),
            "packageVersion": .string("\(manifest.version)"),
            "declaredArchitectures": .array([.string("noarch")]),
            "files": .array(fileEntries)
        ])
        try Data(StrictJSON.encode(integrity))
            .write(to: stage.appendingPathComponent("integrity.json"))
        let zipURL = packagingRoot.appendingPathComponent("\(name).mactool-plugin.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-rq", zipURL.path, "."]
        process.currentDirectoryURL = stage
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw E2EFailure(message: "/usr/bin/zip 打包失败（\(name)，status=\(process.terminationStatus)）")
        }
        return zipURL
    }

    private func copyPluginTree(from source: URL, to destination: URL) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let children = try FileManager.default.contentsOfDirectory(
            at: source,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        for child in children {
            if child.lastPathComponent == "node_modules" { continue }
            let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw E2EFailure(message: "插件树含符号链接，拒绝打包：\(child.path)")
            }
            let target = destination.appendingPathComponent(child.lastPathComponent)
            if values.isDirectory == true {
                try copyPluginTree(from: child, to: target)
            } else {
                try FileManager.default.copyItem(at: child, to: target)
            }
        }
    }

    private func collectPackageFiles(
        at root: URL
    ) throws -> [(relativePath: String, url: URL)] {
        var result: [(relativePath: String, url: URL)] = []
        func walk(_ directory: URL, _ prefix: String) throws {
            let children = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }
            for child in children {
                let relative = prefix.isEmpty
                    ? child.lastPathComponent
                    : "\(prefix)/\(child.lastPathComponent)"
                let values = try child.resourceValues(
                    forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
                )
                if values.isSymbolicLink == true {
                    throw E2EFailure(message: "插件树含符号链接，拒绝打包：\(child.path)")
                }
                if values.isDirectory == true {
                    try walk(child, relative)
                } else {
                    result.append((relativePath: relative, url: child))
                }
            }
        }
        try walk(root, "")
        return result.sorted { $0.relativePath < $1.relativePath }
    }

    // MARK: 用例 1：PassVault ZIP 安装 + WebView 打开 + 全流程

    func testRealPassVaultZipInstallAndLifecycle() async throws {
        let fixture = try await makeFixture(startMCP: true)
        do {
            let composition = fixture.platform.extensionHostComposition
            XCTAssertNotNil(
                composition.webViewRoots[passVaultID.rawValue], "PassVault webviewRoot 应注册"
            )
            XCTAssertEqual(
                composition.hotkeyRegistry.matchingBinding(
                    keyCode: 35, modifiers: [.option, .command]
                )?.commandID.rawValue,
                "com.mactool.ts.passvault.open", "Option+Command+P 应绑定 PassVault.open"
            )
            let palettePluginIDs = Set(composition.commandPaletteModel.entries.compactMap(\.pluginID))
            XCTAssertTrue(palettePluginIDs.contains(passVaultID.rawValue), "命令面板应含 PassVault")

            // PassVault：open（托管 WebView 窗口 + 980×680 standard 配置）。
            let windowCountBeforeOpen = composition.uiResponder.webViewControllers.count
            let opened = try await invoke(
                fixture, pluginID: passVaultID, suffix: "open", input: .object([:])
            )
            XCTAssertEqual(opened["tab"], .string("vault"))
            XCTAssertEqual(
                composition.uiResponder.webViewControllers.count, windowCountBeforeOpen + 1,
                "open 应新增托管 WebView 窗口"
            )
            let openedWindowID = try XCTUnwrap(stringValue(opened, "windowID"))
            let openedController = try XCTUnwrap(
                composition.uiResponder.webViewControllers[openedWindowID]
            )
            XCTAssertEqual(openedController.spec.width, 980)
            XCTAssertEqual(openedController.spec.height, 680)
            XCTAssertEqual(openedController.spec.style, .standard)
            XCTAssertFalse(openedController.spec.pinnable)

            // PassVault（纯 TS 独立内核全链路，见 runPureTSPassVaultFlow）。
            try await runPureTSPassVaultFlow(fixture, composition: composition)
        } catch {
            await shutdown(fixture)
            throw error
        }
        await shutdown(fixture)
    }

    // MARK: 纯 TS PassVault 全链路（建库→条目→搜索→披露→同步→锁定）

    /// 纯 TS 独立 PassVault 端到端：vault-init/item-add/search/quick-search/
    /// interactive resolve（宿主审批+隐秘剪贴板）/fs 同步中继密文/lock/unlock。
    /// 全程断言明文口令绝不出现在回执、搜索结果与中继磁盘文件中。
    private func runPureTSPassVaultFlow(
        _ fixture: Fixture, composition: ExtensionHostComposition
    ) async throws {
        // 1) 未建库：status 应为 needsSetup 的纯 TS 独立引擎。
        let statusBeforeInit = try await invoke(
            fixture, pluginID: passVaultID, suffix: "status", input: .object([:])
        )
        XCTAssertEqual(statusBeforeInit["running"], .bool(true))
        XCTAssertEqual(statusBeforeInit["engine"], .string("pure-ts"))
        XCTAssertEqual(statusBeforeInit["standalone"], .bool(true))
        XCTAssertEqual(statusBeforeInit["needsSetup"], .bool(true))

        // 2) vault-init 后：needsSetup=false、locked=false（DEK 经秘密缝隙存替身）。
        _ = try await invoke(
            fixture, pluginID: passVaultID, suffix: "vault-init", input: .object([:])
        )
        let statusAfterInit = try await invoke(
            fixture, pluginID: passVaultID, suffix: "status", input: .object([:])
        )
        XCTAssertEqual(statusAfterInit["needsSetup"], .bool(false))
        XCTAssertEqual(statusAfterInit["locked"], .bool(false))

        // 3) item-add 新增条目（口令仅入加密库，回执绝不回显明文）。
        let added = try await invoke(
            fixture, pluginID: passVaultID, suffix: "item-add",
            input: .object([
                "title": .string("Example Vault"),
                "username": .string("alice"),
                "url": .string("https://example.com"),
                "tags": .array([.string("test")]),
                "password": .string("top-secret-w4")
            ])
        )
        XCTAssertEqual(added["title"], .string("Example Vault"))
        XCTAssertFalse(
            StrictJSON.encodeString(added).contains("top-secret-w4"),
            "item-add 回执不应回显明文口令"
        )

        // 4) search：命中 1 项、无 password 键、结果不含明文。
        let searchResult = try await invoke(
            fixture, pluginID: passVaultID, suffix: "search",
            input: .object(["query": .string("Example")])
        )
        guard case .array(let items) = searchResult else {
            return XCTFail("PassVault.search 应回数组：\(searchResult)")
        }
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0]["title"], .string("Example Vault"))
        XCTAssertNil(items[0]["password"], "search 结果不应含 password 键")
        XCTAssertFalse(
            StrictJSON.encodeString(searchResult).contains("top-secret-w4"),
            "search 结果不应含明文口令"
        )

        // 5) quick-search：推入 InteractiveListView 且 count==1。
        let quickSearch = try await invoke(
            fixture, pluginID: passVaultID, suffix: "quick-search", input: .object([:])
        )
        XCTAssertEqual(quickSearch["count"], .number(.int(1)))
        guard case .list(let listView)? = composition.commandPaletteModel.currentView else {
            return XCTFail("quick-search 应推入 InteractiveListView")
        }
        XCTAssertEqual(listView.id, "passvault-quick-search")

        // 6) 并发 interactive resolve → 宿主审批 → 隐秘剪贴板投放（回执无明文）。
        let resolveTask = detachedInvoke(
            fixture, pluginID: passVaultID, suffix: "resolve",
            input: .object([
                "interactive": .bool(true),
                "ref": .string("pv://1#password"),
                "destination": .string("clipboard")
            ])
        )
        let approvalDeadline = Date().addingTimeInterval(15)
        while composition.approvalController.state.currentVisible == nil,
            Date() < approvalDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotNil(
            composition.approvalController.state.currentVisible, "resolve 应产生待审批项"
        )
        XCTAssertNotNil(composition.approvalController.approveCurrent())
        let resolved = try await resolveTask.value
        XCTAssertEqual(resolved["delivered"], .bool(true))
        XCTAssertNil(resolved["secret"], "resolve 回执不应含明文 secret")
        XCTAssertFalse(
            StrictJSON.encodeString(resolved).contains("top-secret-w4"),
            "resolve 回执不应回显明文"
        )
        XCTAssertEqual(fixture.clipboard.currentText, "top-secret-w4", "凭据应投放内存剪贴板")
        XCTAssertTrue(fixture.clipboard.isConcealed, "凭据应以 concealed 模式写入剪贴板")

        // 7) fs 中继同步：sync-enable + sync-now 后中继只落密文。
        let syncEnabled = try await invoke(
            fixture, pluginID: passVaultID, suffix: "sync-enable",
            input: .object([
                "device_name": .string("TestMac"),
                "relays": .array([
                    .object([
                        "kind": .string("fs"),
                        "path": .string(fixture.syncRelayDir.path)
                    ])
                ])
            ])
        )
        XCTAssertEqual(
            syncEnabled["enabled"], .bool(true), "sync-enable 应启用同步：\(syncEnabled)"
        )
        let syncNow = try await invoke(
            fixture, pluginID: passVaultID, suffix: "sync-now", input: .object([:])
        )
        XCTAssertEqual(syncNow["rollback_detected"], .bool(false))
        XCTAssertEqual(syncNow["seq_reuse_detected"], .bool(false))
        XCTAssertFalse(
            StrictJSON.encodeString(syncNow).contains("top-secret-w4"),
            "sync-now 回执不应含明文口令"
        )
        assertRelayCiphertexts(in: fixture.syncRelayDir)

        // 8) lock 后 search 抛错；unlock（替身生物识别通过）后搜索恢复。
        // 默认偏好已改免锁（自动解锁），本段显式开启生物识别要求以验证锁定语义。
        _ = try await invoke(
            fixture, pluginID: passVaultID, suffix: "vault-settings",
            input: .object([
                "requireBiometricOnUnlock": .bool(true),
                "autoLockMinutes": .number(.int(15))
            ])
        )
        _ = try await invoke(
            fixture, pluginID: passVaultID, suffix: "lock", input: .object([:])
        )
        var lockedSearchThrew = false
        do {
            _ = try await invoke(
                fixture, pluginID: passVaultID, suffix: "search",
                input: .object(["query": .string("Example")])
            )
        } catch {
            lockedSearchThrew = true
        }
        XCTAssertTrue(lockedSearchThrew, "lock 后 search 应抛错（vault is locked）")
        _ = try await invoke(
            fixture, pluginID: passVaultID, suffix: "unlock", input: .object([:])
        )
        let unlockedSearch = try await invoke(
            fixture, pluginID: passVaultID, suffix: "search",
            input: .object(["query": .string("Example")])
        )
        guard case .array(let unlockedItems) = unlockedSearch, unlockedItems.count == 1 else {
            return XCTFail("unlock 后 search 应恢复并返回 1 项：\(unlockedSearch)")
        }
        XCTAssertEqual(unlockedItems[0]["title"], .string("Example Vault"))
    }

    /// 中继目录断言：meta.enc.json 与 snapshots/*.enc.json 存在且无任何明文口令。
    private func assertRelayCiphertexts(in relayDir: URL) {
        var relayFiles: [URL] = []
        if let enumerator = FileManager.default.enumerator(
            at: relayDir, includingPropertiesForKeys: [.isDirectoryKey]
        ) {
            while let candidate = enumerator.nextObject() as? URL {
                if candidate.path.hasSuffix(".enc.json") {
                    relayFiles.append(candidate)
                }
            }
        }
        XCTAssertTrue(
            relayFiles.contains { $0.lastPathComponent == "meta.enc.json" },
            "中继应产生 meta.enc.json：\(relayFiles.map(\.path))"
        )
        XCTAssertTrue(
            relayFiles.contains { $0.path.contains("/snapshots/") },
            "中继应产生 snapshots/*.enc.json：\(relayFiles.map(\.path))"
        )
        for file in relayFiles {
            let content = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            XCTAssertFalse(
                content.contains("top-secret-w4"),
                "中继密文不应含明文口令：\(file.path)"
            )
        }
    }

    // MARK: 用例 2：统一 MCP 网关路由 PassVault + 热重载 + 生命周期收缩

    func testUnifiedMCPGatewayRoutesRealPassVaultAndReloadCleanup() async throws {
        let fixture = try await makeFixture(startMCP: true)
        do {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: fixture.mcpSocketPath),
                "MCP 网关应在 startBackgroundServices 后监听临时 socket"
            )
            let client = try E2EUnixSocketLineClient(socketPath: fixture.mcpSocketPath)
            defer { client.close() }
            // 同步 socket 收发必须在后台线程：测试运行于 MainActor，tools/call 需占用主线程。
            func send(_ value: JSONValue) async throws {
                try await Task.detached { try client.send(value) }.value
            }
            func receive() async throws -> JSONValue {
                try await Task.detached { try client.receive() }.value
            }
            try await send(.object([
                "jsonrpc": .string("2.0"), "id": .number(.int(1)),
                "method": .string("initialize"),
                "params": .object(["protocolVersion": .string("2024-11-05")])
            ]))
            let initResponse = try await receive()
            XCTAssertEqual(initResponse["result"]?["protocolVersion"], .string("2024-11-05"))
            try await send(.object([
                "jsonrpc": .string("2.0"), "id": .number(.int(2)), "method": .string("tools/list")
            ]))
            let listResponse = try await receive()
            guard case .array(let entries)? = listResponse["result"]?["tools"] else {
                return XCTFail("tools/list 应回数组：\(listResponse)")
            }
            let toolNames = Set(entries.compactMap { stringValue($0, "name") })
            for required in [
                "passvault_status", "passvault_search", "passvault_resolve",
                "passvault_item_list", "passvault_audit_tail", "passvault_add_item",
                "passvault_update_item"
            ] {
                XCTAssertTrue(toolNames.contains(required), "tools/list 应含 \(required)：\(toolNames)")
            }

            try await send(.object([
                "jsonrpc": .string("2.0"), "id": .number(.int(3)),
                "method": .string("tools/call"),
                "params": .object([
                    "name": .string("passvault_status"),
                    "arguments": .object([:])
                ])
            ]))
            let statusCall = try await receive()
            XCTAssertEqual(statusCall["result"]?["isError"], .bool(false))
            let statusText = try XCTUnwrap(
                stringValue(
                    statusCall["result"]?["content"]?[0], "text"
                )
            )
            let statusDecoded = try StrictJSON.parse(Data(statusText.utf8))
            XCTAssertEqual(statusDecoded["running"], .bool(true))
            XCTAssertEqual(statusDecoded["engine"], .string("pure-ts"))
            XCTAssertEqual(statusDecoded["standalone"], .bool(true))

            client.close()

            // PassVault 热重载后 status 仍正常（同代次全新导入）。
            try await fixture.platform.extensionHostComposition
                .reloadExtensionHostPlugin(pluginID: passVaultID)
            let statusAfterReload = try await invoke(
                fixture, pluginID: passVaultID, suffix: "status", input: .object([:])
            )
            XCTAssertEqual(statusAfterReload["running"], .bool(true))
            XCTAssertEqual(statusAfterReload["engine"], .string("pure-ts"))
            XCTAssertEqual(statusAfterReload["standalone"], .bool(true))

            // 生命周期收缩：停用 PassVault → MCP 工具应为空；卸载后仍为空。
            let handler = fixture.platform.makePluginManagementPageHandler()
            try await handler.disable(pluginID: passVaultID)
            XCTAssertTrue(
                fixture.platform.extensionHostComposition.mcpRegistry.listTools().isEmpty,
                "停用 PassVault 后 MCP 工具应为空"
            )
            try await handler.uninstall(
                pluginID: passVaultID, disposition: .purgeData
            )
            XCTAssertTrue(
                fixture.platform.extensionHostComposition.mcpRegistry.listTools().isEmpty,
                "卸载 PassVault 后 MCP 工具应为空"
            )
        } catch {
            await shutdown(fixture)
            throw error
        }
        await shutdown(fixture)
    }
}
