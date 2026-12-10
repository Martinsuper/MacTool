//
// FileNetworkCredentialCapabilityTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T26 文件网络与凭据能力单元测试（docs/plugin-implementation-tasks.md T26；
// docs/plugin-sdk-protocol.md 第 4、11、12 节）：
// - 路径穿越全表拒绝、符号链接逃逸拒绝、根内读写往返；
// - 单次超限拒绝且不触达后端；
// - 网络策略：公网 http、名单外主机、URL 用户信息拒绝；环回 http 与
//   名单内 https 由记录调用的假后端放行；
// - 凭据隔离：异插件/异账户/撤销后取用拒绝；取消检查点生效；
//   全部输出与错误文本不含明文秘密；
// - 结尾 ResourceCounter.assertNoLeaks() 归零。
//
// 自动测试默认离线：全部后端为内存/临时目录假实现，无真实网络、
// 无真实 Task.sleep、无轮询。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import XCTest

// MARK: - 假后端

/// 记录调用的假文件后端：只在测试临时目录内读写，不触碰生产数据。
/// 使用 actor 保证异步调用安全，不依赖真实睡眠或轮询。
private actor T26FileBackend: FileAccessBackend {
    private var readURLs: [URL] = []
    private var writtenURLs: [URL] = []

    func readFile(at resolvedURL: URL, maximumBytes: Int) async throws -> Data {
        readURLs.append(resolvedURL)
        let data = try Data(contentsOf: resolvedURL)
        guard data.count <= maximumBytes else {
            throw PluginError.quotaExceeded("假后端读取超限")
        }
        return data
    }

    func writeFile(_ data: Data, to resolvedURL: URL) async throws -> Int {
        writtenURLs.append(resolvedURL)
        try FileManager.default.createDirectory(
            at: resolvedURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: resolvedURL, options: .atomic)
        return data.count
    }

    func counts() -> (reads: Int, writes: Int) {
        (readURLs.count, writtenURLs.count)
    }

    func lastWrittenURL() -> URL? {
        writtenURLs.last
    }
}

/// 假网络调用记录：只记录事实，秘密是否匹配由后端在受限闭包内判定。
private struct T26NetworkCall: Sendable {
    let url: String
    let host: String
    let method: String
    let credentialWasPresent: Bool
    let secretMatched: Bool
}

/// 离线假网络出口后端：绝不发起真实连接。
private actor T26NetworkBackend: NetworkEgressBackend {
    private var calls: [T26NetworkCall] = []
    private var expectedSecret: String?

    func setExpectedSecret(_ value: String?) {
        expectedSecret = value
    }

    func send(
        _ request: NetworkEgressRequest,
        context: FileNetworkBackendContext?
    ) async throws -> NetworkEgressResponse {
        var matched = false
        if let expectedSecret, let credential = request.credential {
            credential.withSecret { matched = ($0 == expectedSecret) }
        }
        calls.append(T26NetworkCall(
            url: request.url,
            host: request.host,
            method: request.method,
            credentialWasPresent: request.credential != nil,
            secretMatched: matched
        ))
        return NetworkEgressResponse(statusCode: 200, byteCount: request.body.count)
    }

    func recorded() -> [T26NetworkCall] { calls }
}

/// 协作取消标志：由测试直接置位，不依赖真实睡眠或任务调度。
private final class T26CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func cancel() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

// MARK: - 夹具

private enum T26Fixture {
    static func plugin(_ raw: String) -> PluginID { try! PluginID(raw) }
    static func account(_ raw: String) -> PluginAccountID { try! PluginAccountID(raw) }
    static func reference(_ raw: String) -> CredentialReference { try! CredentialReference(raw) }

    static func context(
        plugin: PluginID? = nil,
        flag: T26CancelFlag? = nil,
        childSuffix: String = "1"
    ) -> FileNetworkBackendContext {
        FileNetworkBackendContext(
            callerPluginID: plugin ?? Self.plugin("plugin.alpha"),
            generation: try! GenerationID("gen-t26"),
            parentOperationID: try! OperationID("op-t26-parent"),
            childOperationID: try! OperationID("op-t26-\(childSuffix)"),
            remainingBudgetMs: 30_000,
            cancellationChecker: { flag?.isCancelled ?? false }
        )
    }
}

// MARK: - 测试

final class FileNetworkCredentialCapabilityTests: XCTestCase {
    // MARK: 路径穿越

    func testPathTraversalRejectedBeforeBackend() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }

        let backend = T26FileBackend()
        let access = ManagedFileAccess(backend: backend)
        let plugin = T26Fixture.plugin("plugin.alpha")
        let account = T26Fixture.account("acct-1")
        access.setRoot(storage.rootDirectoryURL, for: plugin, account: account)
        try storage.write(Data("inside".utf8), to: "inside.txt")

        let invalidPaths = [
            "../outside.txt",
            "sub/../../outside.txt",
            "/etc/passwd",
            "",
            "a//b.txt",
            "/",
            "a/./b.txt",
            "a/../inside.txt",
            "a/\u{01}b.txt",
            "a\nb.txt",
            "a\\b.txt",
            "https://example.com/x"
        ]
        for path in invalidPaths {
            await assertDenied(file: #filePath, line: #line) {
                _ = try await access.read(
                    plugin: plugin, account: account, relativePath: path
                )
            }
        }
        let counts = await backend.counts()
        XCTAssertEqual(counts.reads, 0, "越界路径绝不触达后端")
        XCTAssertEqual(counts.writes, 0)
    }

    func testSymlinkEscapeRejectedBeforeBackend() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }

        // 在根目录之外（同测试临时命名空间内）准备目标文件。
        let outsideDirectory = storage.rootDirectoryURL
            .deletingLastPathComponent()
            .appendingPathComponent("t26-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outsideDirectory, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: outsideDirectory) }
        let outsideFile = outsideDirectory.appendingPathComponent("secret.txt")
        try Data("outside-secret".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(
            at: storage.rootDirectoryURL.appendingPathComponent("escape.txt"),
            withDestinationURL: outsideFile
        )

        let backend = T26FileBackend()
        let access = ManagedFileAccess(backend: backend)
        let plugin = T26Fixture.plugin("plugin.alpha")
        let account = T26Fixture.account("acct-1")
        access.setRoot(storage.rootDirectoryURL, for: plugin, account: account)

        await assertDenied {
            _ = try await access.read(
                plugin: plugin, account: account, relativePath: "escape.txt"
            )
        }
        let countsAfterEscape = await backend.counts()
        XCTAssertEqual(countsAfterEscape.reads, 0, "符号链接逃逸不得触达后端")
    }

    // MARK: 根内往返与额度

    func testReadWriteRoundTripInsideRoot() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }

        let backend = T26FileBackend()
        let access = ManagedFileAccess(backend: backend)
        let plugin = T26Fixture.plugin("plugin.alpha")
        let account = T26Fixture.account("acct-1")
        access.setRoot(storage.rootDirectoryURL, for: plugin, account: account)

        let payload = Data("hello-t26".utf8)
        let written = try await access.write(
            plugin: plugin, account: account,
            relativePath: "nested/file.txt", data: payload
        )
        XCTAssertEqual(written.byteCount, payload.count)
        XCTAssertEqual(written.normalizedRelativePath, "nested/file.txt")

        let read = try await access.read(
            plugin: plugin, account: account, relativePath: "nested/file.txt"
        )
        XCTAssertEqual(read.data, payload)
        XCTAssertEqual(read.normalizedRelativePath, "nested/file.txt")
        let counts = await backend.counts()
        XCTAssertEqual(counts.writes, 1)
        XCTAssertEqual(counts.reads, 1)
        let lastURL = await backend.lastWrittenURL()
        XCTAssertTrue(lastURL?.path.hasPrefix(storage.rootDirectoryURL.path + "/") ?? false)
    }

    func testOverLimitRejectedWithoutBackendCall() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }

        let backend = T26FileBackend()
        let access = ManagedFileAccess(backend: backend, maximumBytesPerOperation: 4)
        let plugin = T26Fixture.plugin("plugin.alpha")
        let account = T26Fixture.account("acct-1")
        access.setRoot(storage.rootDirectoryURL, for: plugin, account: account)

        await assertQuota {
            _ = try await access.write(
                plugin: plugin, account: account,
                relativePath: "big.txt", data: Data("12345".utf8)
            )
        }
        await assertQuota {
            _ = try await access.read(
                plugin: plugin, account: account,
                relativePath: "x.txt", maximumBytes: 5
            )
        }
        let counts = await backend.counts()
        XCTAssertEqual(counts.writes, 0, "超限写入不得触达后端")
        XCTAssertEqual(counts.reads, 0, "超限读取不得触达后端")
    }

    // MARK: 网络策略

    func testNetworkPolicyEnforcedBeforeBackend() async throws {
        let counter = ResourceCounter()
        defer { assertNoLeaks(counter) }

        let backend = T26NetworkBackend()
        let network = NetworkEgress(
            policy: NetworkDestinationPolicy(
                allowedHosts: ["example.com", "localhost", "127.0.0.1"]
            ),
            backend: backend
        )
        let context = T26Fixture.context()

        await assertDenied {
            _ = try await network.send(url: "http://example.com/p", context: context)
        }
        await assertDenied {
            _ = try await network.send(url: "https://evil.example/p", context: context)
        }
        await assertDenied {
            _ = try await network.send(url: "https://user:pass@example.com/p", context: context)
        }
        await assertDenied {
            _ = try await network.send(url: "ftp://example.com/p", context: context)
        }
        await assertDenied {
            _ = try await network.send(url: "https:///missing-host", context: context)
        }
        let callsBeforeAllowed = await backend.recorded()
        XCTAssertEqual(callsBeforeAllowed.count, 0, "违规目的地不得触达后端")

        let loopback = try await network.send(
            url: "http://localhost:8080/p", context: context
        )
        XCTAssertEqual(loopback.0.host, "localhost")
        XCTAssertEqual(loopback.0.scheme, "http")
        XCTAssertTrue(loopback.0.isLoopback)

        let publicHTTPS = try await network.send(
            url: "https://example.com/p", context: context
        )
        XCTAssertEqual(publicHTTPS.0.host, "example.com")
        XCTAssertFalse(publicHTTPS.0.isLoopback)

        let loopbackIP = try await network.send(
            url: "http://127.0.0.1/p", context: context
        )
        XCTAssertTrue(loopbackIP.0.isLoopback)

        let calls = await backend.recorded()
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.map(\.host), ["localhost", "example.com", "127.0.0.1"])
    }

    // MARK: 凭据隔离

    func testCredentialIsolationAndRevocation() throws {
        let counter = ResourceCounter()
        defer { assertNoLeaks(counter) }

        let vault = InMemoryCredentialVault()
        let secret = "sk-t26-vault-secret-1234567890"
        let reference = T26Fixture.reference("cred-t26-1")
        let pluginA = T26Fixture.plugin("plugin.alpha")
        let pluginB = T26Fixture.plugin("plugin.beta")
        let account1 = T26Fixture.account("acct-1")
        let account2 = T26Fixture.account("acct-2")
        try vault.store(secret, reference: reference, plugin: pluginA, account: account1)

        let use = try vault.resolve(reference, plugin: pluginA, account: account1)
        var matched = false
        use.withSecret { matched = ($0 == secret) }
        XCTAssertTrue(matched, "正确归属可通过受限闭包使用秘密")

        assertDeniedSync {
            _ = try vault.resolve(reference, plugin: pluginB, account: account1)
        }
        assertDeniedSync {
            _ = try vault.resolve(reference, plugin: pluginA, account: account2)
        }
        XCTAssertTrue(vault.revoke(reference, plugin: pluginA, account: account1))
        assertDeniedSync {
            _ = try vault.resolve(reference, plugin: pluginA, account: account1)
        }
        XCTAssertFalse(vault.revoke(reference, plugin: pluginA, account: account1))

        XCTAssertFalse(String(describing: reference).contains(secret))
        XCTAssertFalse(String(describing: use).contains(secret))
        XCTAssertFalse(vault.redactedSummary().contains(secret))
    }

    // MARK: 取消检查点

    func testCancellationCheckpointStopsBeforeBackend() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }

        let flag = T26CancelFlag()
        flag.cancel()
        let context = T26Fixture.context(flag: flag)

        let fileBackend = T26FileBackend()
        let files = ManagedFileAccess(backend: fileBackend)
        files.setRoot(
            storage.rootDirectoryURL,
            for: T26Fixture.plugin("plugin.alpha"),
            account: T26Fixture.account("acct-1")
        )
        let networkBackend = T26NetworkBackend()
        let network = NetworkEgress(
            policy: NetworkDestinationPolicy(allowedHosts: ["example.com"]),
            backend: networkBackend
        )
        let handler = FileNetworkCapabilityHandler(
            files: files, network: network, credentials: InMemoryCredentialVault()
        )

        let accountValue = "acct-1"
        await assertCancelled {
            _ = try await handler.handle(
                capability: FileNetworkCapability.fileRead,
                input: .object([
                    "account": .string(accountValue), "path": .string("file.txt")
                ]),
                context: context
            )
        }
        await assertCancelled {
            _ = try await handler.handle(
                capability: FileNetworkCapability.fileWrite,
                input: .object([
                    "account": .string(accountValue),
                    "path": .string("file.txt"),
                    "dataBase64": .string(Data("x".utf8).base64EncodedString())
                ]),
                context: context
            )
        }
        await assertCancelled {
            _ = try await handler.handle(
                capability: FileNetworkCapability.networkEgress,
                input: .object([
                    "account": .string(accountValue),
                    "url": .string("https://example.com/p")
                ]),
                context: context
            )
        }
        let counts = await fileBackend.counts()
        XCTAssertEqual(counts.reads, 0)
        XCTAssertEqual(counts.writes, 0)
        let networkCalls = await networkBackend.recorded()
        XCTAssertEqual(networkCalls.count, 0)
    }

    // MARK: 输出脱敏

    func testHandlerNetworkOutputNeverContainsSecret() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }

        let secret = "sk-t26-handler-secret-9876543210"
        let plugin = T26Fixture.plugin("plugin.alpha")
        let account = T26Fixture.account("acct-1")
        let vault = InMemoryCredentialVault()
        try vault.store(
            secret, reference: T26Fixture.reference("cred-handler"),
            plugin: plugin, account: account
        )

        let networkBackend = T26NetworkBackend()
        await networkBackend.setExpectedSecret(secret)
        let files = ManagedFileAccess(backend: T26FileBackend())
        files.setRoot(storage.rootDirectoryURL, for: plugin, account: account)
        let handler = FileNetworkCapabilityHandler(
            files: files,
            network: NetworkEgress(
                policy: NetworkDestinationPolicy(allowedHosts: ["example.com"]),
                backend: networkBackend
            ),
            credentials: vault
        )
        let context = T26Fixture.context(plugin: plugin)

        do {
            _ = try await handler.handle(
                capability: FileNetworkCapability.networkEgress,
                input: .object([
                    "account": .string("acct-1"),
                    "url": .string("https://user:pass@example.com/p"),
                    "credentialRef": .string("cred-handler"),
                    "bodyBase64": .string(Data("payload".utf8).base64EncodedString())
                ]),
                context: context
            )
            XCTFail("含用户信息的目的地应在校验阶段被拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied, "含用户信息的目的地拒绝")
            XCTAssertFalse(error.message.contains(secret), "错误文本不得含明文秘密")
            XCTAssertFalse(
                String(describing: error).contains("user:pass"),
                "错误文本不得含 URL 用户信息"
            )
        }

        let calls = await networkBackend.recorded()
        XCTAssertEqual(calls.count, 0, "含用户信息的目的地在校验阶段拒绝")

        let accepted = try await handler.handle(
            capability: FileNetworkCapability.networkEgress,
            input: .object([
                "account": .string("acct-1"),
                "url": .string("https://example.com/p"),
                "credentialRef": .string("cred-handler"),
                "bodyBase64": .string(Data("payload".utf8).base64EncodedString())
            ]),
            context: context
        )
        XCTAssertFalse(String(describing: accepted).contains(secret))
        let acceptedCalls = await networkBackend.recorded()
        XCTAssertEqual(acceptedCalls.count, 1)
        XCTAssertTrue(acceptedCalls[0].credentialWasPresent)
        XCTAssertTrue(acceptedCalls[0].secretMatched, "秘密仅在后端边界内被使用")

        await assertDeniedWithoutSecret(secret) {
            _ = try await handler.handle(
                capability: FileNetworkCapability.networkEgress,
                input: .object([
                    "account": .string("acct-1"),
                    "url": .string("https://example.com/p"),
                    "credentialRef": .string("cred-missing")
                ]),
                context: context
            )
        }
    }

    func testHandlerFileRoundTripAndUnsupportedCapability() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }

        let backend = T26FileBackend()
        let files = ManagedFileAccess(backend: backend)
        let plugin = T26Fixture.plugin("plugin.alpha")
        let account = T26Fixture.account("acct-1")
        files.setRoot(storage.rootDirectoryURL, for: plugin, account: account)
        let handler = FileNetworkCapabilityHandler(
            files: files,
            network: NetworkEgress(
                policy: NetworkDestinationPolicy(allowedHosts: []),
                backend: T26NetworkBackend()
            ),
            credentials: InMemoryCredentialVault()
        )
        let context = T26Fixture.context(plugin: plugin)
        let payload = Data("round-trip".utf8)

        let written = try await handler.handle(
            capability: FileNetworkCapability.fileWrite,
            input: .object([
                "account": .string("acct-1"),
                "path": .string("out/result.txt"),
                "dataBase64": .string(payload.base64EncodedString())
            ]),
            context: context
        )
        XCTAssertEqual(written["path"], JSONValue.string("out/result.txt"))
        XCTAssertEqual(
            written["byteCount"], JSONValue.number(.int(Int64(payload.count)))
        )

        let read = try await files.read(
            plugin: plugin, account: account, relativePath: "out/result.txt"
        )
        XCTAssertEqual(read.data, payload)

        await assertDenied {
            _ = try await handler.handle(
                capability: try! CapabilityID("clipboard.write"),
                input: .object(["account": .string("acct-1")]),
                context: context
            )
        }
    }

    // MARK: 断言助手

    private func assertDenied(
        file: StaticString = #filePath, line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("预期 permissionDenied，实际成功", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied, file: file, line: line)
        } catch {
            XCTFail("预期 PluginError，实际 \(error)", file: file, line: line)
        }
    }

    private func assertQuota(
        file: StaticString = #filePath, line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("预期 quotaExceeded，实际成功", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .quotaExceeded, file: file, line: line)
        } catch {
            XCTFail("预期 PluginError，实际 \(error)", file: file, line: line)
        }
    }

    private func assertCancelled(
        file: StaticString = #filePath, line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("预期 cancelled，实际成功", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled, file: file, line: line)
        } catch {
            XCTFail("预期 PluginError，实际 \(error)", file: file, line: line)
        }
    }

    private func assertDeniedWithoutSecret(
        _ secret: String,
        file: StaticString = #filePath, line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("预期 permissionDenied，实际成功", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied, file: file, line: line)
            XCTAssertFalse(error.message.contains(secret), "错误文本不得含秘密", file: file, line: line)
            XCTAssertFalse(
                String(describing: error.details).contains(secret),
                "错误细节不得含秘密", file: file, line: line
            )
        } catch {
            XCTFail("预期 PluginError，实际 \(error)", file: file, line: line)
        }
    }

    private func assertDeniedSync(
        file: StaticString = #filePath, line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        do {
            try operation()
            XCTFail("预期 permissionDenied，实际成功", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied, file: file, line: line)
        } catch {
            XCTFail("预期 PluginError，实际 \(error)", file: file, line: line)
        }
    }
}
