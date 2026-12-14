//
// CapabilityBackendsTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// W1 Track D 标准能力后端与外部能力桥接测试（design 第 3.2、4 节）：
// - Clipboard：文本/PNG 往返、concealed 双标记、TTL 到期清理（不覆盖
//   其后用户复制）、pasteToFrontmost 钩子（内存替身 + 手册调度确定性）；
// - KV：按插件隔离落盘、单值/总量配额超限拒绝且不落盘；
// - Secrets/Biometric：按插件 service 隔离、生物识别替身成功/失败；
// - System：frontmost/selected-text 替身、危险 scheme 拒绝不触达打开；
// - Process：echo/cat/python3 真实直启、stdin、非白名单拒绝、
//   超时强杀、协作取消、输出有界截断；
// - Suite 路由（含 file/network 与 UI 委托）、ExternalCapabilityBridge
//   经 router 的权威身份/未声明/未授权/代次伪造/短操作绑定全链路。
//

import Foundation
import PlatformServices
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 夹具助手（TD 前缀，文件内私有）

/// 协作取消测试标志：由测试直接置位，不依赖真实睡眠。
private final class TDCancelFlag: @unchecked Sendable {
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

/// 手册 TTL 调度器：捕获延时任务，由测试确定性触发。
private final class TDMaualTTLScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(interval: TimeInterval, work: @Sendable () -> Void)] = []

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    func schedule(_ interval: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        lock.lock()
        pending.append((interval: interval, work: work))
        lock.unlock()
    }

    /// 触发并清空全部待定清理任务。
    func fireAll() {
        lock.lock()
        let jobs = pending
        pending.removeAll()
        lock.unlock()
        for job in jobs { job.work() }
    }
}

/// 粘贴钩子调用计数器。
private final class TDPasteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

/// 系统能力替身：记录打开的 URL，返回固定前台应用/选中文本。
private final class TDStubSystemService: SystemCapabilityService, @unchecked Sendable {
    private let lock = NSLock()
    private var openedURLs: [URL] = []
    private let frontmost: FrontmostAppSnapshot?
    private let selected: String?

    init(frontmost: FrontmostAppSnapshot?, selected: String?) {
        self.frontmost = frontmost
        self.selected = selected
    }

    var recordedOpenedURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return openedURLs
    }

    func openURL(_ url: URL) async throws -> Bool {
        recordOpened(url)
    }

    private func recordOpened(_ url: URL) -> Bool {
        lock.lock()
        openedURLs.append(url)
        lock.unlock()
        return true
    }

    func frontmostApp() async throws -> FrontmostAppSnapshot? { frontmost }

    func selectedText() async throws -> String? { selected }
}

/// 临时目录文件后端（仅测试临时根内读写）。
private actor TDTempFileBackend: FileAccessBackend {
    private var writes = 0

    func readFile(at resolvedURL: URL, maximumBytes: Int) async throws -> Data {
        let data = try Data(contentsOf: resolvedURL)
        guard data.count <= maximumBytes else {
            throw PluginError.quotaExceeded("TD 假后端读取超限")
        }
        return data
    }

    func writeFile(_ data: Data, to resolvedURL: URL) async throws -> Int {
        try FileManager.default.createDirectory(
            at: resolvedURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: resolvedURL, options: .atomic)
        writes += 1
        return data.count
    }

    func writeCount() -> Int { writes }
}

/// 离线假网络后端：不发起真实连接。
private actor TDNetworkBackend: NetworkEgressBackend {
    private var calls = 0

    func send(
        _ request: NetworkEgressRequest, context: FileNetworkBackendContext?
    ) async throws -> NetworkEgressResponse {
        calls += 1
        return NetworkEgressResponse(statusCode: 200, byteCount: request.body.count)
    }

    func callCount() -> Int { calls }
}

/// TD 虚拟时钟期限句柄。
private struct TDDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle
    func cancel() { timer.cancel() }
}

/// TD VirtualClock → OperationClock 适配器（同 T25 口径）。
private struct TDVirtualOperationClock: OperationClock {
    let clock: VirtualClock
    var nowMilliseconds: Int64 { clock.currentMilliseconds }
    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        TDDeadlineHandle(timer: clock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

/// TD 操作 ID 工厂。
private final class TDOperationIDFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() throws -> OperationID {
        let n: Int = lock.withLock {
            count += 1
            return count
        }
        return try OperationID("op-td-child-\(n)")
    }
}

/// TD 假系统授权策略：内存批准集合。
private actor TDFakeSystemPolicy: SystemPermissionPolicy {
    private var approved: Set<String> = []

    private func key(_ capability: CapabilityID, _ caller: PluginID) -> String {
        "\(caller.rawValue)|\(capability.rawValue)"
    }

    func grant(_ capability: CapabilityID, for caller: PluginID) {
        approved.insert(key(capability, caller))
    }

    func isApproved(_ capability: CapabilityID, for caller: PluginID) async -> Bool {
        approved.contains(key(capability, caller))
    }
}

/// TD 清单夹具：最小有效 inProcess 清单 + 能力声明（可带 destinations）。
private enum TDManifests {
    static func make(
        pluginID: String,
        capabilities: [(id: String, purpose: String, destinations: [String]?)]
    ) throws -> PluginManifest {
        let capsJSON = capabilities.map { cap -> String in
            var fragments = "\"id\": \"\(cap.id)\", \"purpose\": \"\(cap.purpose)\""
            if let destinations = cap.destinations {
                let list = destinations.map { "\"\($0)\"" }.joined(separator: ", ")
                fragments += ", \"destinations\": [\(list)]"
            }
            return "{\(fragments)}"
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
            "module": "TDTestModule",
            "entrySymbol": "td_test_entry"
          },
          "capabilities": [\(capsJSON)]
        }
        """
        let issues = ManifestValidator.validateManifest(json)
        XCTAssertTrue(issues.isEmpty, "TD 夹具清单应通过校验：\(issues)")
        return try PluginManifest(json: StrictJSON.parse(json), path: .root)
    }
}

// MARK: - 测试栈（桥接全链路）

private struct TDStack {
    let clockWindow: VirtualClock
    let coordinator: OperationCoordinator
    let catalog: PluginCatalog
    let policy: TDFakeSystemPolicy
    let backends: CapabilityBackendRegistry
    let router: CapabilityAuthorizationRouter
    let sessionID: SessionID
    let suite: PlatformCapabilitySuite
}

@MainActor
final class CapabilityBackendsTests: XCTestCase {
    // MARK: 夹具

    private func tdContext(
        plugin: PluginID,
        flag: TDCancelFlag? = nil,
        budgetMilliseconds: Int64 = 30_000
    ) throws -> PlatformCapabilityContext {
        PlatformCapabilityContext(
            callerPluginID: plugin,
            generation: try GenerationID("gen-td"),
            parentOperationID: try OperationID("op-td-parent"),
            childOperationID: try OperationID("op-td-child"),
            remainingBudgetMs: budgetMilliseconds,
            cancellationChecker: { flag?.isCancelled ?? false }
        )
    }

    private func makeTempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("td-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func removeTempRoot(_ root: URL) {
        try? FileManager.default.removeItem(at: root)
    }

    private func assertPluginError(
        _ kind: PlatformErrorKind,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("预期 \(kind.rawValue)，实际成功", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, kind, "\(error)", file: file, line: line)
        } catch {
            XCTFail("预期 PluginError，实际 \(error)", file: file, line: line)
        }
    }

    private func makeSuite(
        tempRoot: URL,
        pasteboard: InMemoryClipboardPasteboard,
        systemService: TDStubSystemService,
        fileNetwork: FileNetworkCapabilityHandler? = nil,
        uiDelegate: PlatformUICapabilityDelegate? = nil
    ) -> PlatformCapabilitySuite {
        PlatformCapabilitySuite(
            clipboard: ClipboardCapabilityHandler(pasteboard: pasteboard),
            kvStorage: KVStorageCapabilityHandler(dataRoot: tempRoot),
            secrets: BiometricSecretsCapabilityHandler(
                store: InMemoryPluginSecretStore(),
                biometric: StubBiometricAuthenticator(
                    outcome: BiometricAuthenticationOutcome(authenticated: true)
                )
            ),
            system: SystemCapabilityHandler(service: systemService),
            processExec: SafeProcessExecHandler(
                allowedExecutables: ["/bin/echo", "/bin/cat", "/bin/sleep", "/usr/bin/seq"]
            ),
            fileNetwork: fileNetwork,
            uiDelegate: uiDelegate
        )
    }

    // MARK: Clipboard

    func testClipboardTextImageConcealedTTLAndPasteHook() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let scheduler = TDMaualTTLScheduler()
        let pasteCounter = TDPasteCounter()
        let handler = ClipboardCapabilityHandler(
            pasteboard: pasteboard,
            pasteToFrontmostHook: { pasteCounter.increment() },
            ttlScheduler: { interval, work in scheduler.schedule(interval, work) }
        )
        let plugin = try PluginID("com.example.tdtool")
        let context = try tdContext(plugin: plugin)

        let pngData = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let written = try await handler.handle(
            capability: StandardCapabilityID.clipboardWrite,
            input: .object([
                "text": .string("td-secret-text"),
                "imageBase64": .string(pngData.base64EncodedString()),
                "concealed": .bool(true),
                "ttlSeconds": .number(.double(30)),
                "pasteToFrontmost": .bool(true)
            ]),
            context: context
        )
        XCTAssertEqual(written["written"], .bool(true))
        XCTAssertEqual(written["changeCount"], .number(.int(1)))
        XCTAssertEqual(pasteCounter.value, 1, "pasteToFrontmost 应触发钩子一次")
        XCTAssertTrue(pasteboard.isConcealed)
        XCTAssertTrue(pasteboard.declaredTypes.contains(
            ClipboardCapabilityHandler.concealedTypeIdentifier
        ))
        XCTAssertTrue(pasteboard.declaredTypes.contains(
            ClipboardCapabilityHandler.transientTypeIdentifier
        ))
        XCTAssertEqual(scheduler.pendingCount, 1, "TTL 清理应已调度")

        let read = try await handler.handle(
            capability: StandardCapabilityID.clipboardRead,
            input: .object([:]),
            context: context
        )
        XCTAssertEqual(read["text"], .string("td-secret-text"))
        XCTAssertEqual(read["imageBase64"], .string(pngData.base64EncodedString()))

        // TTL 到期且变更计数未被新写入覆盖时应清除。
        scheduler.fireAll()
        XCTAssertNil(pasteboard.currentText)
        XCTAssertNil(pasteboard.currentPNGData)
        XCTAssertFalse(pasteboard.isConcealed)
        XCTAssertEqual(pasteboard.clearCount, 1)

        // TTL 到期前用户新复制的内容不得被过期清理覆盖。
        _ = try await handler.handle(
            capability: StandardCapabilityID.clipboardWrite,
            input: .object([
                "text": .string("short-lived"),
                "ttlSeconds": .number(.double(10))
            ]),
            context: context
        )
        _ = pasteboard.write(text: "user-later-copy", pngData: nil, concealed: false)
        scheduler.fireAll()
        XCTAssertEqual(pasteboard.currentText, "user-later-copy")
        XCTAssertEqual(pasteCounter.value, 1, "未请求 pasteToFrontmost 时不应再触发钩子")

        await assertPluginError(.invalidState) {
            _ = try await handler.handle(
                capability: StandardCapabilityID.clipboardWrite,
                input: .object([:]),
                context: context
            )
        }
        await assertPluginError(.permissionDenied) {
            _ = try await handler.handle(
                capability: StandardCapabilityID.storageKVGet,
                input: .object([:]),
                context: context
            )
        }
    }

    // MARK: KV

    func testKVIsolationPersistenceAndQuotas() async throws {
        let root = try makeTempRoot()
        defer { removeTempRoot(root) }
        let handler = KVStorageCapabilityHandler(dataRoot: root)
        let pluginA = try PluginID("com.example.alpha")
        let pluginB = try PluginID("com.example.beta")
        let contextA = try tdContext(plugin: pluginA)
        let contextB = try tdContext(plugin: pluginB)

        _ = try await handler.handle(
            capability: StandardCapabilityID.storageKVSet,
            input: .object(["key": .string("alpha-key"), "value": .string("alpha-value")]),
            context: contextA
        )
        let got = try await handler.handle(
            capability: StandardCapabilityID.storageKVGet,
            input: .object(["key": .string("alpha-key")]),
            context: contextA
        )
        XCTAssertEqual(got["found"], .bool(true))
        XCTAssertEqual(got["value"], .string("alpha-value"))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: handler.fileURL(for: pluginA).path),
            "KV 应落盘在 <dataRoot>/<pluginID>/kv.json"
        )

        // 插件隔离：同 key 在另一插件下不可见。
        let gotByB = try await handler.handle(
            capability: StandardCapabilityID.storageKVGet,
            input: .object(["key": .string("alpha-key")]),
            context: contextB
        )
        XCTAssertEqual(gotByB["found"], .bool(false))
        XCTAssertNil(gotByB["value"])

        _ = try await handler.handle(
            capability: StandardCapabilityID.storageKVSet,
            input: .object([
                "key": .string("alpha-2"), "value": .object(["nested": .number(.int(2))])
            ]),
            context: contextA
        )
        let listed = try await handler.handle(
            capability: StandardCapabilityID.storageKVList,
            input: .object(["prefix": .string("alpha-")]),
            context: contextA
        )
        XCTAssertEqual(
            listed["keys"],
            .array([.string("alpha-2"), .string("alpha-key")])
        )

        let deleted = try await handler.handle(
            capability: StandardCapabilityID.storageKVDelete,
            input: .object(["key": .string("alpha-key")]),
            context: contextA
        )
        XCTAssertEqual(deleted["deleted"], .bool(true))
        let deletedAgain = try await handler.handle(
            capability: StandardCapabilityID.storageKVDelete,
            input: .object(["key": .string("alpha-key")]),
            context: contextA
        )
        XCTAssertEqual(deletedAgain["deleted"], .bool(false))

        // 默认单值配额：超过 256 KiB 应 quotaExceeded 且不落盘。
        let oversized = String(repeating: "x", count: 300_000)
        await assertPluginError(.quotaExceeded) {
            _ = try await handler.handle(
                capability: StandardCapabilityID.storageKVSet,
                input: .object([
                    "key": .string("oversized"), "value": .string(oversized)
                ]),
                context: contextA
            )
        }
        let oversizedGet = try await handler.handle(
            capability: StandardCapabilityID.storageKVGet,
            input: .object(["key": .string("oversized")]),
            context: contextA
        )
        XCTAssertEqual(oversizedGet["found"], .bool(false))

        // 总量配额（注入小上限确定性验证）：第二键使总量超限被拒。
        let tightHandler = KVStorageCapabilityHandler(
            dataRoot: root, maximumValueBytes: 200, maximumTotalBytes: 150
        )
        _ = try await handler.handle(
            capability: StandardCapabilityID.storageKVSet,
            input: .object([
                "key": .string("tight-1"),
                "value": .string(String(repeating: "y", count: 80))
            ]),
            context: contextB
        )
        await assertPluginError(.quotaExceeded) {
            _ = try await tightHandler.handle(
                capability: StandardCapabilityID.storageKVSet,
                input: .object([
                    "key": .string("tight-2"),
                    "value": .string(String(repeating: "z", count: 80))
                ]),
                context: contextB
            )
        }
    }

    // MARK: Secrets 与 Biometric

    func testSecretsIsolationAndBiometricStub() async throws {
        let store = InMemoryPluginSecretStore()
        let biometric = StubBiometricAuthenticator(
            outcome: BiometricAuthenticationOutcome(authenticated: true)
        )
        let handler = BiometricSecretsCapabilityHandler(store: store, biometric: biometric)
        let pluginA = try PluginID("com.example.alpha")
        let pluginB = try PluginID("com.example.beta")
        let contextA = try tdContext(plugin: pluginA)
        let contextB = try tdContext(plugin: pluginB)

        XCTAssertEqual(
            BiometricSecretsCapabilityHandler.serviceName(for: pluginA),
            "com.mactool.plugin.secret.com.example.alpha"
        )

        _ = try await handler.handle(
            capability: StandardCapabilityID.secretsSet,
            input: .object(["key": .string("api-token"), "value": .string("token-a")]),
            context: contextA
        )
        let got = try await handler.handle(
            capability: StandardCapabilityID.secretsGet,
            input: .object(["key": .string("api-token")]),
            context: contextA
        )
        XCTAssertEqual(got["found"], .bool(true))
        XCTAssertEqual(got["value"], .string("token-a"))

        // 异插件同 key 命中不同 service，不可见。
        let gotByB = try await handler.handle(
            capability: StandardCapabilityID.secretsGet,
            input: .object(["key": .string("api-token")]),
            context: contextB
        )
        XCTAssertEqual(gotByB["found"], .bool(false))

        let deleted = try await handler.handle(
            capability: StandardCapabilityID.secretsDelete,
            input: .object(["key": .string("api-token")]),
            context: contextA
        )
        XCTAssertEqual(deleted["deleted"], .bool(true))

        // 生物识别替身：成功透传原因且无 error；切换失败后返回 error 文本。
        let authOK = try await handler.handle(
            capability: StandardCapabilityID.authBiometric,
            input: .object(["reason": .string("解锁 TD 测试库")]),
            context: contextA
        )
        XCTAssertEqual(authOK["authenticated"], .bool(true))
        XCTAssertNil(authOK["error"])
        XCTAssertEqual(biometric.lastReasonText, "解锁 TD 测试库")

        biometric.setOutcome(BiometricAuthenticationOutcome(
            authenticated: false, errorMessage: "用户取消了验证"
        ))
        let authFailed = try await handler.handle(
            capability: StandardCapabilityID.authBiometric,
            input: .object(["reason": .string("解锁 TD 测试库")]),
            context: contextA
        )
        XCTAssertEqual(authFailed["authenticated"], .bool(false))
        XCTAssertEqual(authFailed["error"], .string("用户取消了验证"))
    }

    // MARK: System

    func testSystemOpenSchemeAllowlistAndStubFacts() async throws {
        let stub = TDStubSystemService(
            frontmost: FrontmostAppSnapshot(
                bundleID: "com.example.front", name: "FrontApp", pid: 4242
            ),
            selected: "selected words"
        )
        let handler = SystemCapabilityHandler(service: stub)
        let plugin = try PluginID("com.example.tdtool")
        let context = try tdContext(plugin: plugin)

        let opened = try await handler.handle(
            capability: StandardCapabilityID.systemOpen,
            input: .object(["target": .string("https://example.com/page")]),
            context: context
        )
        XCTAssertEqual(opened["opened"], .bool(true))
        let openedFile = try await handler.handle(
            capability: StandardCapabilityID.systemOpen,
            input: .object(["target": .string("file:///tmp/td-note.txt")]),
            context: context
        )
        XCTAssertEqual(openedFile["opened"], .bool(true))
        XCTAssertEqual(stub.recordedOpenedURLs.count, 2)

        let dangerousTargets = [
            "tel:12345",
            "javascript:alert(1)",
            "ftp://example.com/file",
            "ssh://example.com",
            "mailto:someone@example.com",
            "https:///missing-host",
            "//example.com/no-scheme",
            "example.com/page"
        ]
        for target in dangerousTargets {
            await assertPluginError(.permissionDenied) {
                _ = try await handler.handle(
                    capability: StandardCapabilityID.systemOpen,
                    input: .object(["target": .string(target)]),
                    context: context
                )
            }
        }
        XCTAssertEqual(
            stub.recordedOpenedURLs.count, 2, "危险 scheme 绝不触达打开服务"
        )

        let frontmost = try await handler.handle(
            capability: StandardCapabilityID.systemFrontmostApp,
            input: .object([:]),
            context: context
        )
        XCTAssertEqual(frontmost["bundleID"], .string("com.example.front"))
        XCTAssertEqual(frontmost["name"], .string("FrontApp"))
        XCTAssertEqual(frontmost["pid"], .number(.int(4242)))

        let selected = try await handler.handle(
            capability: StandardCapabilityID.systemSelectedText,
            input: .object([:]),
            context: context
        )
        XCTAssertEqual(selected["text"], .string("selected words"))
    }

    // MARK: Process

    func testProcessExecAllowlistIOTimeoutCancelAndTruncation() async throws {
        let plugin = try PluginID("com.example.tdtool")
        let context = try tdContext(plugin: plugin)
        let handler = SafeProcessExecHandler(
            allowedExecutablesProvider: { caller in
                caller == plugin
                    ? ["/bin/echo", "/bin/cat", "/bin/sleep", "/usr/bin/seq", "/usr/bin/python3"]
                    : []
            }
        )

        // 正常路径：echo 直启输出。
        let echoOut = try await handler.handle(
            capability: StandardCapabilityID.processExec,
            input: .object([
                "executable": .string("/bin/echo"),
                "args": .array([.string("hello"), .string("world")])
            ]),
            context: context
        )
        XCTAssertEqual(echoOut["exitCode"], .number(.int(0)))
        XCTAssertEqual(echoOut["stdout"], .string("hello world\n"))
        XCTAssertEqual(echoOut["timedOut"], .bool(false))

        // 基名输入命中绝对路径白名单条目（解析后路径精确匹配）。
        let echoByName = try await handler.handle(
            capability: StandardCapabilityID.processExec,
            input: .object([
                "executable": .string("echo"),
                "args": .array([.string("by-name")])
            ]),
            context: context
        )
        XCTAssertEqual(echoByName["stdout"], .string("by-name\n"))

        // stdin 原样透传给 cat；python3 验证 stderr 与非零退出码。
        let catOut = try await handler.handle(
            capability: StandardCapabilityID.processExec,
            input: .object([
                "executable": .string("/bin/cat"),
                "stdin": .string("ping-stdin\n")
            ]),
            context: context
        )
        XCTAssertEqual(catOut["stdout"], .string("ping-stdin\n"))

        let pythonOut = try await handler.handle(
            capability: StandardCapabilityID.processExec,
            input: .object([
                "executable": .string("/usr/bin/python3"),
                "args": .array([
                    .string("-c"),
                    .string(
                        "import sys; print('out-line'); "
                            + "sys.stderr.write('err-line\\n'); sys.exit(3)"
                    )
                ])
            ]),
            context: context
        )
        XCTAssertEqual(pythonOut["exitCode"], .number(.int(3)))
        XCTAssertEqual(pythonOut["stdout"], .string("out-line\n"))
        XCTAssertEqual(pythonOut["stderr"], .string("err-line\n"))

        // 非白名单：sleep 在异插件提供者下被拒（提供者对异插件返回空集），
        // 且白名单 handler 对清单外可执行文件同样 permissionDenied。
        let otherContext = try tdContext(plugin: try PluginID("com.example.other"))
        await assertPluginError(.permissionDenied) {
            _ = try await handler.handle(
                capability: StandardCapabilityID.processExec,
                input: .object([
                    "executable": .string("/bin/sleep"),
                    "args": .array([.string("0")])
                ]),
                context: otherContext
            )
        }
        await assertPluginError(.permissionDenied) {
            _ = try await handler.handle(
                capability: StandardCapabilityID.processExec,
                input: .object([
                    "executable": .string("/usr/bin/seq"),
                    "args": .array([.string("1")])
                ]),
                context: try tdContext(plugin: try PluginID("com.example.other"))
            )
        }

        // 清单 destinations 提取助手：基名与绝对路径混合声明原样成集。
        let manifest = try TDManifests.make(
            pluginID: "com.example.tdtool",
            capabilities: [(
                id: "process.exec", purpose: "运行 TD 工具",
                destinations: ["/bin/echo", "cat"]
            )]
        )
        XCTAssertEqual(
            SafeProcessExecHandler.allowedExecutables(from: manifest),
            ["/bin/echo", "cat"]
        )

        // 超时：sleep 5s 在 150ms 时被强杀，timedOut=true 且不等待满 5 秒。
        let timeoutContext = try tdContext(plugin: plugin)
        let timeoutOut = try await handler.handle(
            capability: StandardCapabilityID.processExec,
            input: .object([
                "executable": .string("/bin/sleep"),
                "args": .array([.string("5")]),
                "timeoutMs": .number(.int(150))
            ]),
            context: timeoutContext
        )
        XCTAssertEqual(timeoutOut["timedOut"], .bool(true))

        // 协作取消：context 取消标志置位后在入口检查/监督循环被终止并抛 cancelled。
        let flag = TDCancelFlag()
        let cancelContext = try tdContext(plugin: plugin, flag: flag)
        let cancelTask = Task<JSONValue, Error> {
            try await handler.handle(
                capability: StandardCapabilityID.processExec,
                input: .object([
                    "executable": .string("/bin/sleep"),
                    "args": .array([.string("5")]),
                    "timeoutMs": .number(.int(30_000))
                ]),
                context: cancelContext
            )
        }
        flag.cancel()
        do {
            _ = try await cancelTask.value
            XCTFail("取消后 process.exec 应抛 cancelled")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .cancelled)
        }

        // 输出有界截断：seq 大输出被截到上限内（保留前缀，不阻塞子进程）。
        let seqOut = try await handler.handle(
            capability: StandardCapabilityID.processExec,
            input: .object([
                "executable": .string("/usr/bin/seq"),
                "args": .array([.string("1"), .string("50000")])
            ]),
            context: context
        )
        XCTAssertEqual(seqOut["exitCode"], .number(.int(0)))
        XCTAssertEqual(seqOut["timedOut"], .bool(false))
        guard case .string(let stdout) = seqOut["stdout"] else {
            XCTFail("stdout 应为字符串")
            return
        }
        XCTAssertLessThanOrEqual(stdout.utf8.count, 65_536 + 3)
        XCTAssertGreaterThan(stdout.utf8.count, 60_000)
        XCTAssertTrue(stdout.hasPrefix("1\n2\n3\n"))
    }

    // MARK: Suite 路由

    func testSuiteRoutingFileNetworkAndUIDelegate() async throws {
        let root = try makeTempRoot()
        defer { removeTempRoot(root) }
        let plugin = try PluginID("com.example.tdtool")
        let account = try PluginAccountID("acct-td")
        let context = try tdContext(plugin: plugin)

        let fileBackend = TDTempFileBackend()
        let files = ManagedFileAccess(backend: fileBackend)
        files.setRoot(root, for: plugin, account: account)
        let networkBackend = TDNetworkBackend()
        let fileNetwork = FileNetworkCapabilityHandler(
            files: files,
            network: NetworkEgress(
                policy: NetworkDestinationPolicy(allowedHosts: ["example.com"]),
                backend: networkBackend
            ),
            credentials: InMemoryCredentialVault()
        )
        let pasteboard = InMemoryClipboardPasteboard()
        let systemStub = TDStubSystemService(frontmost: nil, selected: nil)
        let uiCalls = TDPasteCounter()
        let suite = makeSuite(
            tempRoot: root,
            pasteboard: pasteboard,
            systemService: systemStub,
            fileNetwork: fileNetwork,
            uiDelegate: { capability, _, _ in
                uiCalls.increment()
                if capability == StandardCapabilityID.uiHud {
                    return .object(["shown": .bool(true)])
                }
                return .object(["updated": .bool(true)])
            }
        )

        // 套件内剪贴板/KV 往返。
        _ = try await suite.handle(
            capability: StandardCapabilityID.clipboardWrite,
            input: .object(["text": .string("suite-clip")]),
            context: context
        )
        let clipRead = try await suite.handle(
            capability: StandardCapabilityID.clipboardRead,
            input: .object([:]),
            context: context
        )
        XCTAssertEqual(clipRead["text"], .string("suite-clip"))
        _ = try await suite.handle(
            capability: StandardCapabilityID.storageKVSet,
            input: .object(["key": .string("suite-key"), "value": .string("suite-value")]),
            context: context
        )

        // file.* / network.egress 路由到 FileNetwork 栈。
        let payload = Data("suite-file-body".utf8)
        let fileWritten = try await suite.handle(
            capability: StandardCapabilityID.fileWrite,
            input: .object([
                "account": .string("acct-td"),
                "path": .string("suite-dir/file.txt"),
                "dataBase64": .string(payload.base64EncodedString())
            ]),
            context: context
        )
        XCTAssertEqual(fileWritten["path"], .string("suite-dir/file.txt"))
        XCTAssertEqual(
            fileWritten["byteCount"], .number(.int(Int64(payload.count)))
        )
        let netOut = try await suite.handle(
            capability: StandardCapabilityID.networkEgress,
            input: .object([
                "account": .string("acct-td"),
                "url": .string("https://example.com/ping")
            ]),
            context: context
        )
        XCTAssertEqual(netOut["host"], .string("example.com"))
        XCTAssertEqual(netOut["statusCode"], .number(.int(200)))
        let networkCalls = await networkBackend.callCount()
        XCTAssertEqual(networkCalls, 1)
        let fileWrites = await fileBackend.writeCount()
        XCTAssertEqual(fileWrites, 1)

        // UI 委托：hud/status-bar 都转发给注入闭包。
        let hud = try await suite.handle(
            capability: StandardCapabilityID.uiHud,
            input: .object(["message": .string("done")]),
            context: context
        )
        XCTAssertEqual(hud["shown"], .bool(true))
        let statusUpdated = try await suite.handle(
            capability: StandardCapabilityID.statusBarUpdate,
            input: .object(["title": .string("TD")]),
            context: context
        )
        XCTAssertEqual(statusUpdated["updated"], .bool(true))
        XCTAssertEqual(uiCalls.value, 2)

        // 未注入 UI 委托与未知能力分别结构化拒绝。
        let suiteNoUI = makeSuite(
            tempRoot: root, pasteboard: pasteboard, systemService: systemStub
        )
        await assertPluginError(.dependencyUnavailable) {
            _ = try await suiteNoUI.handle(
                capability: StandardCapabilityID.uiHud,
                input: .object(["message": .string("x")]),
                context: context
            )
        }
        await assertPluginError(.permissionDenied) {
            _ = try await suite.handle(
                capability: try CapabilityID("unknown.cap"),
                input: .object([:]),
                context: context
            )
        }
    }

    // MARK: Adapter 直接适配

    func testAdapterConvertsBackendContextAndCancellation() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        _ = pasteboard.write(text: "adapter-text", pngData: nil, concealed: false)
        let adapter = PlatformCapabilityBackendAdapter(
            ClipboardCapabilityHandler(pasteboard: pasteboard)
        )
        let plugin = try PluginID("com.example.tdtool")
        let backendContext = CapabilityBackendContext(
            callerPluginID: plugin,
            generation: try GenerationID("gen-td"),
            parentOperationID: try OperationID("op-td-parent"),
            childOperationID: try OperationID("op-td-child"),
            remainingBudgetMs: 30_000,
            cancellationChecker: { false }
        )
        let out = try await adapter.handle(
            capability: StandardCapabilityID.clipboardRead,
            input: .object([:]),
            context: backendContext
        )
        XCTAssertEqual(out["text"], .string("adapter-text"))

        let flag = TDCancelFlag()
        flag.cancel()
        let cancelledContext = CapabilityBackendContext(
            callerPluginID: plugin,
            generation: try GenerationID("gen-td"),
            parentOperationID: try OperationID("op-td-parent"),
            childOperationID: try OperationID("op-td-child"),
            remainingBudgetMs: 30_000,
            cancellationChecker: { flag.isCancelled }
        )
        await assertPluginError(.cancelled) {
            _ = try await adapter.handle(
                capability: StandardCapabilityID.clipboardRead,
                input: .object([:]),
                context: cancelledContext
            )
        }
    }

    // MARK: Bridge 全链路

    private func makeBridgeStack(
        tempRoot: URL,
        pasteboard: InMemoryClipboardPasteboard
    ) throws -> TDStack {
        let toolManifest = try TDManifests.make(
            pluginID: "com.example.tdtool",
            capabilities: [
                (id: "storage.kv.get", purpose: "读取 TD KV", destinations: nil),
                (id: "storage.kv.set", purpose: "写入 TD KV", destinations: nil),
                (id: "clipboard.read", purpose: "读取剪贴板", destinations: nil),
                (
                    id: "process.exec", purpose: "运行 TD 工具",
                    destinations: ["/bin/echo"]
                )
            ]
        )
        let otherManifest = try TDManifests.make(
            pluginID: "com.example.other",
            capabilities: [
                (id: "secrets.get", purpose: "读取秘密", destinations: nil)
            ]
        )
        let catalog = try PluginCatalog(manifests: [toolManifest, otherManifest])
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let coordinator = OperationCoordinator(
            clock: TDVirtualOperationClock(clock: clock)
        )
        let policy = TDFakeSystemPolicy()
        let backends = CapabilityBackendRegistry()
        let factory = TDOperationIDFactory()
        let sessionID = try SessionID("session-td")
        let router = CapabilityAuthorizationRouter(
            catalog: catalog,
            operations: coordinator,
            sessionID: sessionID,
            operationIDFactory: { try factory.next() },
            systemPolicy: policy,
            backends: backends
        )
        let suite = makeSuite(
            tempRoot: tempRoot,
            pasteboard: pasteboard,
            systemService: TDStubSystemService(frontmost: nil, selected: nil)
        )
        PlatformCapabilityBackendAdapter.register(suite, into: backends)
        return TDStack(
            clockWindow: clock,
            coordinator: coordinator,
            catalog: catalog,
            policy: policy,
            backends: backends,
            router: router,
            sessionID: sessionID,
            suite: suite
        )
    }

    private func wireJSON(
        sessionID: String = "session-td",
        generation: String = "gen-td",
        operationID: String,
        capabilityID: String,
        input: JSONValue,
        selfReportedPluginID: String? = nil
    ) -> JSONValue {
        var object: [String: JSONValue] = [
            "context": .object([
                "sessionID": .string(sessionID),
                "generation": .string(generation),
                "operationID": .string(operationID),
                "remainingBudgetMs": .number(.int(10_000))
            ]),
            "capabilityID": .string(capabilityID),
            "input": input
        ]
        if let selfReportedPluginID {
            object["pluginID"] = .string(selfReportedPluginID)
        }
        return .object(object)
    }

    func testExternalBridgeExplicitContextAndRejections() async throws {
        let root = try makeTempRoot()
        defer { removeTempRoot(root) }
        let pasteboard = InMemoryClipboardPasteboard()
        let stack = try makeBridgeStack(tempRoot: root, pasteboard: pasteboard)
        let tool = try PluginID("com.example.tdtool")
        let generation = try GenerationID("gen-td")
        await stack.policy.grant(StandardCapabilityID.storageKVSet, for: tool)
        await stack.policy.grant(StandardCapabilityID.storageKVGet, for: tool)
        // clipboard.read 已声明但策略未批准：应被系统授权层拒绝。

        let parent: ManagedOperation<JSONValue> = try stack.coordinator.start(
            operationID: try OperationID("op-td-1"),
            pluginID: tool,
            generation: generation,
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        let bridge = ExternalCapabilityBridge(router: stack.router)
        let handler = bridge.makeHandler(
            for: tool,
            sessionID: stack.sessionID,
            generationProvider: { generation }
        )

        // 显式上下文正常路径（含自报异插件 ID 被剥离忽略）。
        let setResult = try await handler(wireJSON(
            operationID: "op-td-1",
            capabilityID: "storage.kv.set",
            input: .object(["key": .string("bridge-key"), "value": .string("bridge-value")]),
            selfReportedPluginID: "com.example.other"
        ))
        XCTAssertEqual(setResult["output"]?["saved"], .bool(true))

        let getResult = try await handler(wireJSON(
            operationID: "op-td-1",
            capabilityID: "storage.kv.get",
            input: .object(["key": .string("bridge-key")])
        ))
        XCTAssertEqual(getResult["output"]?["found"], .bool(true))
        XCTAssertEqual(getResult["output"]?["value"], .string("bridge-value"))

        // 未声明能力（secrets.get 仅 other 声明）：宿主身份裁决拒绝。
        await assertPluginError(.permissionDenied) {
            _ = try await handler(wireJSON(
                operationID: "op-td-1",
                capabilityID: "secrets.get",
                input: .object(["key": .string("api-token")]),
                selfReportedPluginID: "com.example.other"
            ))
        }
        // 已声明但系统未批准：拒绝且不触达后端。
        await assertPluginError(.permissionDenied) {
            _ = try await handler(wireJSON(
                operationID: "op-td-1",
                capabilityID: "clipboard.read",
                input: .object([:])
            ))
        }
        // 代次伪造：staleGeneration。
        await assertPluginError(.staleGeneration) {
            _ = try await handler(wireJSON(
                generation: "gen-forged",
                operationID: "op-td-1",
                capabilityID: "storage.kv.get",
                input: .object(["key": .string("bridge-key")])
            ))
        }
        // 未知标准能力：目录查询失败即拒绝。
        await assertPluginError(.permissionDenied) {
            _ = try await handler(wireJSON(
                operationID: "op-td-1",
                capabilityID: "unknown.cap",
                input: .object([:])
            ))
        }

        XCTAssertTrue(parent.complete(.null))
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0)
        XCTAssertEqual(stack.router.inflightCount, 0)
    }

    func testExternalBridgeOperationBinderForUICallback() async throws {
        let root = try makeTempRoot()
        defer { removeTempRoot(root) }
        let pasteboard = InMemoryClipboardPasteboard()
        let stack = try makeBridgeStack(tempRoot: root, pasteboard: pasteboard)
        let tool = try PluginID("com.example.tdtool")
        let generation = try GenerationID("gen-td")
        await stack.policy.grant(StandardCapabilityID.storageKVSet, for: tool)
        await stack.policy.grant(StandardCapabilityID.storageKVGet, for: tool)

        let writeParent: ManagedOperation<JSONValue> = try stack.coordinator.start(
            operationID: try OperationID("op-td-write"),
            pluginID: tool,
            generation: generation,
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        let uiParent: ManagedOperation<JSONValue> = try stack.coordinator.start(
            operationID: try OperationID("op-td-ui"),
            pluginID: tool,
            generation: generation,
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 10_000
        )
        let bridge = ExternalCapabilityBridge(router: stack.router)
        let boundOperation = try OperationID("op-td-ui")
        let handler = bridge.makeHandler(
            for: tool,
            sessionID: stack.sessionID,
            generationProvider: { generation },
            operationBinder: { _ in
                ExternalCapabilityOperationBinding(
                    operationID: boundOperation,
                    generation: generation,
                    remainingBudgetMs: 5_000
                )
            }
        )

        // UI 回调请求携带不存在的名义操作，由绑定器替换为宿主短操作后执行；
        // 先经显式路径写入同一 KV（绑定同一 UI 父操作亦可），此处直接绑定写入。
        let setResult = try await handler(wireJSON(
            operationID: "op-not-exist",
            capabilityID: "storage.kv.set",
            input: .object(["key": .string("ui-key"), "value": .string("ui-value")])
        ))
        XCTAssertEqual(setResult["output"]?["saved"], .bool(true))

        let getResult = try await handler(wireJSON(
            generation: "gen-whatever",
            operationID: "op-not-exist",
            capabilityID: "storage.kv.get",
            input: .object(["key": .string("ui-key")])
        ))
        XCTAssertEqual(getResult["output"]?["value"], .string("ui-value"))

        // 绑定器给出异代次时拒绝（不经 router 子操作）。
        let staleBinding = try OperationID("op-td-ui")
        let staleGeneration = try GenerationID("gen-other")
        let staleHandler = bridge.makeHandler(
            for: tool,
            sessionID: stack.sessionID,
            generationProvider: { generation },
            operationBinder: { _ in
                ExternalCapabilityOperationBinding(
                    operationID: staleBinding,
                    generation: staleGeneration,
                    remainingBudgetMs: 5_000
                )
            }
        )
        await assertPluginError(.staleGeneration) {
            _ = try await staleHandler(wireJSON(
                operationID: "op-not-exist",
                capabilityID: "storage.kv.get",
                input: .object(["key": .string("ui-key")])
            ))
        }

        XCTAssertTrue(writeParent.complete(.null))
        XCTAssertTrue(uiParent.complete(.null))
        XCTAssertEqual(stack.coordinator.activeOperationCount, 0)
    }
}
