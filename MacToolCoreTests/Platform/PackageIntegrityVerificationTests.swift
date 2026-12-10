//
// PackageIntegrityVerificationTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T30 包完整性与发布者验证单元测试（docs/plugin-implementation-tasks.md
// T30；docs/plugin-architecture.md 第 10 节）：
// - 合法包开发签名 / 发布签名两路通过且报告字段准确；
// - 篡改字节、大小不符、清单外新增、清单缺失分别拒绝，错误注明
//   相对路径且不回显文件正文；
// - 路径穿越、重复路径、符号链接逃逸（相对/绝对）拒绝；根内符号
//   链接放行；符号链接成环拒绝；
// - 架构不符、声明入口路径缺失（process 与 declarative 两型）拒绝；
// - 发布模式无签名/坏签名拒绝；开发模式无签名通过但明确标记
//   未签名、坏签名同样拒绝；
// - 真实临时目录（TemporaryPluginStorage + 真实符号链接）与可注入
//   的内存假后端双轨；严禁真实 Task.sleep，宿主架构与验签均注入、
//   确定性；每用例以 ResourceCounter 断言结尾资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身（本地最小实现，避免跨文件耦合）

/// 假签名验证器：仅当算法匹配且签名等于按被签名字节确定性派生的
/// 期望值时通过；其余（含 bogus 签名）返回结构化失败。本波次不验
/// 真实密码学，签名本身即测试夹具。
private struct T30FakeSignatureVerifier: PackageSignatureVerifier {
    static let algorithm = "fake-ed25519"

    /// 夹具签名：`valid-signature:<SHA-256(signedBytes)>`。
    static func expectedSignature(for signedBytes: Data) -> Data {
        Data("valid-signature:\(ResourceObjectStore.sha256Hex(signedBytes))".utf8)
    }

    func verifyPackageSignature(
        _ signature: PackagePublisherSignature,
        signedBytes: Data
    ) -> PackageSignatureVerificationResult {
        if signature.algorithm == Self.algorithm,
            signature.signature == Self.expectedSignature(for: signedBytes) {
            return .valid(algorithm: signature.algorithm)
        }
        return .invalid(algorithm: signature.algorithm, reason: "fake signature mismatch")
    }
}

/// 内存假文件系统后端：枚举条目与文件字节均由测试注入，
/// 证明验证器接口可注入、不依赖真实文件系统。
private struct T30InMemoryPackageBackend: PackageFileSystemBackend {
    let entries: [PackageEnumeratedEntry]
    let files: [String: Data]

    func enumeratePackageEntries() throws -> [PackageEnumeratedEntry] {
        entries
    }

    func readPackageFileBytes(relativePath: String) throws -> Data {
        guard let data = files[relativePath] else {
            throw PluginError.invalidState("假后端缺失文件：\(relativePath)")
        }
        return data
    }
}

// MARK: - 测试

final class PackageIntegrityVerificationTests: XCTestCase {
    private let hostArchitecture = "macos-arm64"

    // MARK: 夹具辅助

    /// 标准 process 包文件（相对路径 → 文本内容）：两个架构入口 + 资源。
    private var standardFiles: [(path: String, contents: String)] {
        [
            ("bin/macos-arm64/text-tools", "arm64-binary"),
            ("bin/macos-x86_64/text-tools", "x86-binary"),
            ("resources/readme.txt", "hello package")
        ]
    }

    private var standardTotalBytes: Int64 {
        standardFiles.reduce(Int64(0)) { $0 + Int64($1.contents.utf8.count) }
    }

    private func decodeManifest(_ text: String) throws -> PluginManifest {
        try PluginManifest(json: try StrictJSON.parse(text), path: .root)
    }

    private func processManifest() throws -> PluginManifest {
        try decodeManifest(ManifestFixtures.processManifestJSON)
    }

    private func declarativeManifest() throws -> PluginManifest {
        try decodeManifest(ManifestFixtures.declarativePathManifestJSON)
    }

    private func makeEntries(
        files: [(path: String, contents: String)]
    ) -> [PackageFileEntry] {
        files.map {
            .regularFile(relativePath: $0.path, contents: Data($0.contents.utf8))
        }
    }

    private func writeFiles(
        _ storage: TemporaryPluginStorage,
        files: [(path: String, contents: String)]
    ) throws {
        for file in files {
            try storage.write(Data(file.contents.utf8), to: file.path)
        }
    }

    private func makeSymlink(
        in storage: TemporaryPluginStorage, relativePath: String, target: String
    ) throws {
        var url = storage.rootDirectoryURL
        for component in relativePath.split(separator: "/") {
            url = url.appendingPathComponent(String(component))
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: url.path, withDestinationPath: target
        )
    }

    /// 构造完整性清单；signed=true 时以假签名算法的确定性夹具签名。
    private func makeIntegrityManifest(
        pluginManifest: PluginManifest,
        files: [PackageFileEntry],
        architectures: [String]? = nil,
        signed: Bool
    ) -> PackageIntegrityManifest {
        let declared = architectures ?? [hostArchitecture, "macos-x86_64"]
        let base = PackageIntegrityManifest(
            pluginID: pluginManifest.id,
            packageVersion: pluginManifest.version,
            declaredArchitectures: declared,
            files: files,
            publisherSignature: nil
        )
        guard signed else { return base }
        let signature = PackagePublisherSignature(
            algorithm: T30FakeSignatureVerifier.algorithm,
            signature: T30FakeSignatureVerifier.expectedSignature(
                for: base.canonicalSignedBytes
            )
        )
        return replacingSignature(base, with: signature)
    }

    private func replacingSignature(
        _ manifest: PackageIntegrityManifest, with signature: PackagePublisherSignature
    ) -> PackageIntegrityManifest {
        PackageIntegrityManifest(
            pluginID: manifest.pluginID,
            packageVersion: manifest.packageVersion,
            declaredArchitectures: manifest.declaredArchitectures,
            files: manifest.files,
            publisherSignature: signature
        )
    }

    private func makeVerifier(storage: TemporaryPluginStorage) -> PackageIntegrityVerifier {
        PackageIntegrityVerifier(
            fileSystem: DirectoryPackageFileSystemBackend(rootURL: storage.rootDirectoryURL),
            signatureVerifier: T30FakeSignatureVerifier(),
            hostArchitecture: hostArchitecture
        )
    }

    /// 断言验证被以指定类别的结构化 PluginError 拒绝，且错误信息
    /// 含期望子串、不含禁止子串（如被篡改文件正文、绝对链接目标）。
    private func assertVerifyThrows(
        kind: PlatformErrorKind,
        containing substring: String,
        forbidden: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> PackageVerificationReport
    ) {
        do {
            _ = try body()
            XCTFail("应被拒绝但验证成功通过", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, kind, "错误类别应为 \(kind)：\(error)", file: file, line: line)
            XCTAssertTrue(
                error.message.contains(substring),
                "错误信息应含「\(substring)」：\(error.message)",
                file: file, line: line
            )
            if let forbidden {
                XCTAssertFalse(
                    error.message.contains(forbidden),
                    "错误信息绝不回显「\(forbidden)」：\(error.message)",
                    file: file, line: line
                )
            }
        } catch {
            XCTFail("应抛 PluginError，实际：\(error)", file: file, line: line)
        }
    }

    // MARK: 合法包通过（开发签名 / 发布签名）

    func testValidPackageDevelopmentSignedPassesWithAccurateReport() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: true
        )
        let report = try makeVerifier(storage: storage).verify(
            integrityManifest: integrity, pluginManifest: manifest, mode: .development
        )

        XCTAssertEqual(report.pluginID, manifest.id)
        XCTAssertEqual(report.packageVersion, manifest.version)
        XCTAssertEqual(report.fileCount, 3)
        XCTAssertEqual(report.totalByteCount, standardTotalBytes)
        XCTAssertEqual(report.mode, .development)
        XCTAssertEqual(
            report.signatureStatus, .verified(algorithm: T30FakeSignatureVerifier.algorithm)
        )
        XCTAssertTrue(report.signatureStatus.isVerified)
        XCTAssertEqual(report.hostArchitecture, hostArchitecture)
        XCTAssertEqual(report.declaredArchitectures, [hostArchitecture, "macos-x86_64"])
    }

    func testValidPackageReleaseSignedPasses() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: true
        )
        let report = try makeVerifier(storage: storage).verify(
            integrityManifest: integrity, pluginManifest: manifest, mode: .release
        )

        XCTAssertEqual(report.mode, .release)
        XCTAssertEqual(
            report.signatureStatus, .verified(algorithm: T30FakeSignatureVerifier.algorithm)
        )
        XCTAssertEqual(report.fileCount, 3)
        XCTAssertEqual(report.totalByteCount, standardTotalBytes)
    }

    // MARK: 内容篡改与大小不符

    func testTamperedFileBytesRejectedWithoutEchoingContents() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)
        // 同长异字节篡改：仅 SHA-256 不符，尺寸不变。
        try storage.write(Data("arm64-hacked".utf8), to: "bin/macos-arm64/text-tools")

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: true
        )
        assertVerifyThrows(
            kind: .invalidState, containing: "bin/macos-arm64/text-tools",
            forbidden: "arm64-hacked"
        ) {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .release
            )
        }
    }

    func testSizeMismatchRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)
        try storage.write(Data("hello package!!".utf8), to: "resources/readme.txt")

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: true
        )
        assertVerifyThrows(
            kind: .invalidState, containing: "resources/readme.txt",
            forbidden: "hello package!!"
        ) {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    // MARK: 清单与实际枚举不一致

    func testExtraUnlistedFileRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)
        try storage.write(Data("extra".utf8), to: "resources/extra.txt")

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: false
        )
        assertVerifyThrows(kind: .invalidState, containing: "resources/extra.txt") {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    func testMissingListedFileRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        // 磁盘上缺 resources/readme.txt，但清单内登记。
        try writeFiles(storage, files: Array(standardFiles.dropLast()))

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: false
        )
        assertVerifyThrows(kind: .invalidState, containing: "resources/readme.txt") {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    // MARK: 路径约束与重复

    func testPathTraversalEntryRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)

        var entries = makeEntries(files: standardFiles)
        entries.insert(
            .regularFile(relativePath: "../evil.txt", contents: Data("evil".utf8)), at: 0
        )
        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: entries, signed: false
        )
        assertVerifyThrows(kind: .invalidState, containing: "../evil.txt") {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    func testDuplicatePathRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)

        var entries = makeEntries(files: standardFiles)
        entries.append(entries[0])
        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: entries, signed: false
        )
        assertVerifyThrows(
            kind: .invalidState, containing: "bin/macos-arm64/text-tools"
        ) {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    // MARK: 符号链接

    func testRelativeSymlinkEscapeRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)
        try makeSymlink(in: storage, relativePath: "escape-link", target: "../outside.txt")

        var entries = makeEntries(files: standardFiles)
        entries.append(.symbolicLink(relativePath: "escape-link", linkTarget: "../outside.txt"))
        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: entries, signed: true
        )
        assertVerifyThrows(
            kind: .invalidState, containing: "escape-link", forbidden: "../outside.txt"
        ) {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    func testAbsoluteSymlinkEscapeRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)
        try makeSymlink(in: storage, relativePath: "abs-link", target: "/etc/hosts")

        var entries = makeEntries(files: standardFiles)
        entries.append(.symbolicLink(relativePath: "abs-link", linkTarget: "/etc/hosts"))
        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: entries, signed: true
        )
        assertVerifyThrows(
            kind: .invalidState, containing: "abs-link", forbidden: "/etc/hosts"
        ) {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    func testInternalSymlinkAllowed() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)
        try makeSymlink(
            in: storage, relativePath: "links/readme-link", target: "../resources/readme.txt"
        )

        var entries = makeEntries(files: standardFiles)
        entries.append(
            .symbolicLink(
                relativePath: "links/readme-link", linkTarget: "../resources/readme.txt"
            )
        )
        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: entries, signed: true
        )
        let report = try makeVerifier(storage: storage).verify(
            integrityManifest: integrity, pluginManifest: manifest, mode: .development
        )

        XCTAssertEqual(report.fileCount, 4)
        XCTAssertEqual(
            report.totalByteCount,
            standardTotalBytes + Int64("../resources/readme.txt".utf8.count)
        )
        XCTAssertTrue(report.signatureStatus.isVerified)
    }

    func testSymlinkCycleRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)
        try makeSymlink(in: storage, relativePath: "cycle-a", target: "cycle-b")
        try makeSymlink(in: storage, relativePath: "cycle-b", target: "cycle-a")

        var entries = makeEntries(files: standardFiles)
        entries.append(.symbolicLink(relativePath: "cycle-a", linkTarget: "cycle-b"))
        entries.append(.symbolicLink(relativePath: "cycle-b", linkTarget: "cycle-a"))
        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: entries, signed: false
        )
        assertVerifyThrows(kind: .invalidState, containing: "cycle-a") {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    // MARK: 架构与声明入口

    func testArchitectureMismatchRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles),
            architectures: ["macos-x86_64"], signed: true
        )
        assertVerifyThrows(kind: .invalidState, containing: hostArchitecture) {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    func testProcessEntrypointMissingFromManifestRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        let presentFiles = [standardFiles[0], standardFiles[2]]
        try writeFiles(storage, files: presentFiles)

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: presentFiles), signed: true
        )
        assertVerifyThrows(
            kind: .invalidState, containing: "bin/macos-x86_64/text-tools"
        ) {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    func testDeclarativeWorkflowPathMissingFromManifestRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try declarativeManifest()
        let files = [("resources/readme.txt", "flow readme")]
        try writeFiles(storage, files: files)

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: files), signed: false
        )
        assertVerifyThrows(kind: .invalidState, containing: "workflows/main.json") {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    func testDeclarativeWorkflowPathPresentPasses() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try declarativeManifest()
        let files = [
            ("workflows/main.json", "{}"),
            ("resources/readme.txt", "flow readme")
        ]
        try writeFiles(storage, files: files)

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: files), signed: false
        )
        let report = try makeVerifier(storage: storage).verify(
            integrityManifest: integrity, pluginManifest: manifest, mode: .development
        )

        XCTAssertEqual(report.pluginID.rawValue, "com.example.flowfile")
        XCTAssertEqual(report.packageVersion.description, "2.0.0")
        XCTAssertEqual(
            report.signatureStatus, .unsignedDevelopment,
            "未签名状态必须明确标记，绝不冒充已验证签名"
        )
    }

    // MARK: 签名与模式

    func testReleaseModeWithoutSignatureRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: false
        )
        assertVerifyThrows(kind: .permissionDenied, containing: "签名缺失") {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .release
            )
        }
    }

    func testReleaseModeInvalidSignatureRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)

        let base = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: false
        )
        let integrity = replacingSignature(
            base,
            with: PackagePublisherSignature(
                algorithm: T30FakeSignatureVerifier.algorithm,
                signature: Data("bogus-signature".utf8)
            )
        )
        assertVerifyThrows(
            kind: .permissionDenied, containing: "签名验证失败",
            forbidden: "bogus-signature"
        ) {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .release
            )
        }
    }

    func testDevelopmentModeWithoutSignaturePassesButMarkedUnsigned() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)

        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: false
        )
        let report = try makeVerifier(storage: storage).verify(
            integrityManifest: integrity, pluginManifest: manifest, mode: .development
        )

        XCTAssertEqual(report.signatureStatus, .unsignedDevelopment)
        XCTAssertTrue(report.signatureStatus.isUnsignedDevelopment)
        XCTAssertFalse(
            report.signatureStatus.isVerified,
            "开发模式未签名绝不混淆为已验证签名"
        )
        XCTAssertEqual(report.mode, .development)
    }

    func testDevelopmentModeInvalidSignatureRejected() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer {
            storage.cleanup()
            assertNoLeaks(counter)
        }
        let manifest = try processManifest()
        try writeFiles(storage, files: standardFiles)

        let base = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: false
        )
        let integrity = replacingSignature(
            base,
            with: PackagePublisherSignature(
                algorithm: T30FakeSignatureVerifier.algorithm,
                signature: Data("bogus-signature".utf8)
            )
        )
        assertVerifyThrows(kind: .permissionDenied, containing: "签名验证失败") {
            try makeVerifier(storage: storage).verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: .development
            )
        }
    }

    // MARK: 可注入假后端与身份一致性

    func testInMemoryFakeBackendInjectablePasses() throws {
        // 本用例不使用临时存储，资源计数不适用（无登记资源）。
        let manifest = try processManifest()
        let filesDict = Dictionary(
            uniqueKeysWithValues: standardFiles.map { ($0.path, Data($0.contents.utf8)) }
        )
        let backend = T30InMemoryPackageBackend(
            entries: standardFiles.map {
                PackageEnumeratedEntry(
                    relativePath: $0.path,
                    byteCount: Int64($0.contents.utf8.count),
                    kind: .regularFile,
                    linkTarget: nil
                )
            },
            files: filesDict
        )
        let verifier = PackageIntegrityVerifier(
            fileSystem: backend,
            signatureVerifier: T30FakeSignatureVerifier(),
            hostArchitecture: hostArchitecture
        )
        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: true
        )

        let report = try verifier.verify(
            integrityManifest: integrity, pluginManifest: manifest, mode: .development
        )
        XCTAssertEqual(report.fileCount, 3)
        XCTAssertEqual(report.totalByteCount, standardTotalBytes)
        XCTAssertTrue(report.signatureStatus.isVerified)
    }

    func testIdentityMismatchRejected() throws {
        let manifest = try processManifest()
        let other = try declarativeManifest()
        let backend = T30InMemoryPackageBackend(entries: [], files: [:])
        let verifier = PackageIntegrityVerifier(
            fileSystem: backend,
            signatureVerifier: T30FakeSignatureVerifier(),
            hostArchitecture: hostArchitecture
        )
        // 完整性清单属于 process 插件，却与 declarative 清单配对验证。
        let integrity = makeIntegrityManifest(
            pluginManifest: manifest, files: makeEntries(files: standardFiles), signed: false
        )
        assertVerifyThrows(kind: .invalidState, containing: "身份与插件清单不符") {
            try verifier.verify(
                integrityManifest: integrity, pluginManifest: other, mode: .development
            )
        }
    }
}
