//
// PackageIntegrityVerifier.swift
// MacTool 插件平台 · PluginKernel 模块 · Packages
//
// 包完整性与发布者验证（docs/plugin-implementation-tasks.md T30；
// docs/plugin-architecture.md 第 10 节）：激活前拒绝包外路径、符号
// 链接逃逸、内容篡改与架构不符，开发/发布模式严格区分签名状态。
//
// - 可注入缝隙：PackageFileSystemBackend（枚举包根条目、按相对路径
//   读取字节）与 PackageSignatureVerifier（对签名与被签名字节返回
//   结构化结果）；本波次不实现真实密码学签名算法，真实算法由注入的
//   验证器承担；DirectoryPackageFileSystemBackend 是真实临时目录/
//   安装目录的后端实现（不跟随符号链接遍历）。全部判定确定性，
//   无真实等待。
// - 校验顺序（失败即以 PluginError 拒绝，绝不产生部分报告；错误只
//   携带相对路径、计数与摘要等诊断字段，绝不回显文件正文、链接绝
//   对目标或签名字节）：
//   ⓪ 身份一致性：完整性清单插件 ID/包版本须与 PluginManifest 一致；
//   ① 清单条目路径复用 PackagePathConfinement（相对、段合法）且无
//      重复路径，另校验字节数非负、SHA-256 hex 格式与种类/链接目标
//      相容性；
//   ② 清单与实际枚举精确一致（多出未登记、缺失已登记、种类不一致、
//      符号链接目标不一致均拒绝；实际条目含重复路径同样拒绝）；
//   ③ 逐文件重算字节数与 SHA-256（复用 ResourceObjectStore.sha256Hex）
//      比对，篡改拒绝且错误注明相对路径；
//   ④ 符号链接目标相对链接所在目录做词法解析：绝对目标、解析后逃逸
//      包根、空目标、含反斜杠/控制字符的目标拒绝；根内合法链接放行；
//      链接链成环拒绝；
//   ⑤ 声明架构集合须精确包含注入的宿主架构字符串；
//   ⑥ PluginManifest.execution 声明的入口路径（process 型
//      entrypoints 全部值、declarative 型 workflowPath）须在完整性
//      清单内，inProcess 型无文件入口跳过此项；
//   ⑦ 签名与模式：发布模式签名缺失拒绝；开发模式签名缺失放行但
//      报告标记 unsignedDevelopment；签名存在时（不分模式）必须经
//      注入验证器验签通过，失败拒绝。完整性拒绝用 invalidState，
//      签名/信任拒绝用 permissionDenied，均为 PluginError。
//

import Foundation
import PluginSDK

// MARK: - 可注入文件系统后端协议

/// 包文件系统后端：枚举包根条目与按包根相对路径读取普通文件字节。
/// 实现不得跟随符号链接遍历目录；`readPackageFileBytes` 只应被验证器
/// 以已通过清单/枚举一致性核对的普通文件相对路径调用。
public protocol PackageFileSystemBackend: Sendable {
    /// 枚举包根下全部条目（普通文件与符号链接；目录不作为条目，
    /// 符号链接目录按符号链接条目返回且不跟随其目标）。
    func enumeratePackageEntries() throws -> [PackageEnumeratedEntry]

    /// 按包根相对路径读取普通文件内容字节。
    func readPackageFileBytes(relativePath: String) throws -> Data
}

/// 发布者签名验证器协议：对声明签名与被签名字节返回通过/失败的
/// 结构化结果。本波次只冻结接口与状态语义，不实现真实密码学算法。
public protocol PackageSignatureVerifier: Sendable {
    /// 验签：`signedBytes` 为完整性清单的规范被签名字节
    /// （`PackageIntegrityManifest.canonicalSignedBytes`）。
    func verifyPackageSignature(
        _ signature: PackagePublisherSignature,
        signedBytes: Data
    ) -> PackageSignatureVerificationResult
}

// MARK: - 真实目录文件系统后端

/// 真实目录后端：以包根 URL 为根递归枚举（不跟随符号链接），供真实
/// 临时目录与安装暂存目录使用。枚举按相对路径排序输出，确定性。
public struct DirectoryPackageFileSystemBackend: Sendable, PackageFileSystemBackend {
    /// 包根目录 URL。
    public let rootURL: URL

    /// 公开构造。
    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public func enumeratePackageEntries() throws -> [PackageEnumeratedEntry] {
        var entries: [PackageEnumeratedEntry] = []
        try collect(directoryURL: rootURL, relativePrefix: "", into: &entries)
        return entries.sorted { $0.relativePath < $1.relativePath }
    }

    public func readPackageFileBytes(relativePath: String) throws -> Data {
        guard PackagePathConfinement.violations(in: relativePath).isEmpty else {
            throw Self.failure(
                "拒绝读取越界包路径：\(Self.sanitized(relativePath))",
                relativePath: Self.sanitized(relativePath)
            )
        }
        var url = rootURL
        for component in relativePath.split(separator: "/") {
            url = url.appendingPathComponent(String(component))
        }
        // 解析符号链接后的真实路径必须仍在包根内（防符号链接逃逸读取）。
        let rootPath = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedPath == rootPath || resolvedPath.hasPrefix(rootPath + "/") else {
            throw Self.failure(
                "拒绝读取逃逸包根的路径：\(Self.sanitized(relativePath))",
                relativePath: Self.sanitized(relativePath)
            )
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw Self.failure(
                "读取包文件失败：\(Self.sanitized(relativePath))",
                relativePath: Self.sanitized(relativePath)
            )
        }
    }

    // MARK: 枚举实现

    private func collect(
        directoryURL: URL,
        relativePrefix: String,
        into entries: inout [PackageEnumeratedEntry]
    ) throws {
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [
                    .isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey
                ],
                options: []
            )
        } catch {
            throw Self.failure(
                relativePrefix.isEmpty
                    ? "枚举包目录失败"
                    : "枚举包目录失败：\(Self.sanitized(relativePrefix))",
                relativePath: relativePrefix.isEmpty ? nil : Self.sanitized(relativePrefix)
            )
        }
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let relativePath = relativePrefix.isEmpty
                ? child.lastPathComponent
                : "\(relativePrefix)/\(child.lastPathComponent)"
            let values: URLResourceValues
            do {
                values = try child.resourceValues(forKeys: [
                    .isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey
                ])
            } catch {
                throw Self.failure(
                    "读取包条目属性失败：\(Self.sanitized(relativePath))",
                    relativePath: Self.sanitized(relativePath)
                )
            }
            if values.isSymbolicLink == true {
                let target: String
                do {
                    target = try FileManager.default.destinationOfSymbolicLink(
                        atPath: child.path
                    )
                } catch {
                    throw Self.failure(
                        "读取符号链接目标失败：\(Self.sanitized(relativePath))",
                        relativePath: Self.sanitized(relativePath)
                    )
                }
                entries.append(PackageEnumeratedEntry(
                    relativePath: relativePath,
                    byteCount: Int64(target.utf8.count),
                    kind: .symbolicLink,
                    linkTarget: target
                ))
            } else if values.isDirectory == true {
                try collect(directoryURL: child, relativePrefix: relativePath, into: &entries)
            } else if values.isRegularFile == true {
                guard let fileSize = values.fileSize else {
                    throw Self.failure(
                        "读取包文件大小失败：\(Self.sanitized(relativePath))",
                        relativePath: Self.sanitized(relativePath)
                    )
                }
                entries.append(PackageEnumeratedEntry(
                    relativePath: relativePath,
                    byteCount: Int64(fileSize),
                    kind: .regularFile,
                    linkTarget: nil
                ))
            } else {
                // 套接字、FIFO 等非普通非链接条目不属于可安装包。
                throw Self.failure(
                    "包内存在不支持的条目类型：\(Self.sanitized(relativePath))",
                    relativePath: Self.sanitized(relativePath)
                )
            }
        }
    }

    private static func failure(
        _ message: String, relativePath: String? = nil
    ) -> PluginError {
        var details: [String: JSONValue] = [:]
        if let relativePath { details["relativePath"] = .string(relativePath) }
        return PluginError.invalidState(message, details: .object(details))
    }

    /// 与 PackagePathConfinement 一致的诊断净化：含控制字符的路径
    /// 不原样回显。
    static func sanitized(_ raw: String) -> String {
        raw.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            ? "<包含控制字符>"
            : raw
    }
}

// MARK: - 包完整性验证器

/// 包完整性与发布者验证器：文件系统与签名验证均为注入缝隙，宿主
/// 架构为注入字符串，全部判定确定性（无真实等待、无真实密码学）。
public struct PackageIntegrityVerifier: Sendable {
    private let fileSystem: any PackageFileSystemBackend
    private let signatureVerifier: any PackageSignatureVerifier

    /// 注入的宿主架构标识（如 `macos-arm64`），与声明架构集合做精确
    /// 字符串包含判定。
    public let hostArchitecture: String

    /// 公开构造：注入文件系统后端、签名验证器与宿主架构。
    public init(
        fileSystem: any PackageFileSystemBackend,
        signatureVerifier: any PackageSignatureVerifier,
        hostArchitecture: String
    ) {
        self.fileSystem = fileSystem
        self.signatureVerifier = signatureVerifier
        self.hostArchitecture = hostArchitecture
    }

    /// 激活前完整性验证：按 ⓪–⑦ 顺序校验，全部通过才返回报告；
    /// 任一步失败抛 `PluginError`（结构化诊断，不含文件正文）。
    public func verify(
        integrityManifest: PackageIntegrityManifest,
        pluginManifest: PluginManifest,
        mode: PackageVerificationMode
    ) throws -> PackageVerificationReport {
        let pluginID = integrityManifest.pluginID

        // ⓪ 身份一致性：完整性清单与插件清单须指同一插件与版本。
        guard integrityManifest.pluginID == pluginManifest.id,
            integrityManifest.packageVersion == pluginManifest.version else {
            throw Self.invalidState(
                "完整性清单身份与插件清单不符",
                pluginID: pluginID, reason: "identityMismatch"
            )
        }

        // ① 路径约束、重复、结构相容性（详见 validatedManifestByPath）。
        let manifestByPath = try Self.validatedManifestByPath(
            integrityManifest, pluginID: pluginID
        )

        // ② 清单与实际枚举精确一致（详见 enumeratedEntriesByPath）。
        let enumeratedByPath = try enumeratedEntriesByPath(
            manifestByPath: manifestByPath, pluginID: pluginID
        )

        // ③ 逐文件字节数与 SHA-256 重算比对（详见 verifiedFileDigests）。
        try verifiedFileDigests(
            manifestByPath: manifestByPath,
            enumeratedByPath: enumeratedByPath, pluginID: pluginID
        )

        // ④ 符号链接逃逸与成环检查（详见 validatedSymlinkGraph）。
        try Self.validatedSymlinkGraph(
            manifestByPath: manifestByPath,
            enumeratedByPath: enumeratedByPath, pluginID: pluginID
        )

        // ⑤⑥ 声明架构与入口路径（详见 validatedArchitectureAndEntrypoints）。
        try validatedArchitectureAndEntrypoints(
            integrityManifest: integrityManifest,
            pluginManifest: pluginManifest,
            manifestByPath: manifestByPath, pluginID: pluginID
        )

        // ⑦ 签名与模式（详见 signatureStatus）。
        let signatureStatus = try signatureStatus(
            mode: mode, integrityManifest: integrityManifest, pluginID: pluginID
        )

        let totalByteCount = integrityManifest.files
            .reduce(Int64(0)) { $0 + $1.byteCount }
        return PackageVerificationReport(
            pluginID: integrityManifest.pluginID,
            packageVersion: integrityManifest.packageVersion,
            fileCount: integrityManifest.files.count,
            totalByteCount: totalByteCount,
            mode: mode,
            signatureStatus: signatureStatus,
            hostArchitecture: hostArchitecture,
            declaredArchitectures: integrityManifest.declaredArchitectures
        )
    }

    // MARK: - 验证步骤助手（抽自 verify 主函数）

    /// 步骤 ①（抽自 verify）：路径约束、重复、结构相容性校验并建立清单索引。
    private static func validatedManifestByPath(
        _ integrityManifest: PackageIntegrityManifest, pluginID: PluginID
    ) throws -> [String: PackageFileEntry] {
        // ① 路径约束、重复、结构相容性。
        var seenPaths = Set<String>()
        for entry in integrityManifest.files {
            let violations = PackagePathConfinement.violations(in: entry.relativePath)
            guard violations.isEmpty else {
                throw Self.invalidState(
                    "包路径约束违反：\(Self.sanitized(entry.relativePath))"
                        + "（\(violations[0].description)）",
                    pluginID: pluginID,
                    relativePath: Self.sanitized(entry.relativePath),
                    reason: "pathConfinement"
                )
            }
            guard seenPaths.insert(entry.relativePath).inserted else {
                throw Self.invalidState(
                    "完整性清单含重复路径：\(entry.relativePath)",
                    pluginID: pluginID,
                    relativePath: entry.relativePath,
                    reason: "duplicatePath"
                )
            }
            guard entry.byteCount >= 0 else {
                throw Self.invalidState(
                    "包文件字节数不能为负：\(entry.relativePath)",
                    pluginID: pluginID,
                    relativePath: entry.relativePath,
                    reason: "invalidByteCount"
                )
            }
            guard Self.isValidSHA256Hex(entry.sha256Hex) else {
                throw Self.invalidState(
                    "包文件 SHA-256 摘要格式非法：\(entry.relativePath)",
                    pluginID: pluginID,
                    relativePath: entry.relativePath,
                    reason: "invalidSHA256Format"
                )
            }
            switch entry.kind {
            case .regularFile:
                guard entry.linkTarget == nil else {
                    throw Self.invalidState(
                        "普通文件条目不得携带链接目标：\(entry.relativePath)",
                        pluginID: pluginID,
                        relativePath: entry.relativePath,
                        reason: "linkTargetMismatch"
                    )
                }
            case .symbolicLink:
                guard let linkTarget = entry.linkTarget, !linkTarget.isEmpty else {
                    throw Self.invalidState(
                        "符号链接条目缺少链接目标：\(entry.relativePath)",
                        pluginID: pluginID,
                        relativePath: entry.relativePath,
                        reason: "linkTargetMismatch"
                    )
                }
            }
        }
        let manifestByPath = Dictionary(
            uniqueKeysWithValues: integrityManifest.files.map { ($0.relativePath, $0) }
        )
        return manifestByPath
    }

    /// 步骤 ②（抽自 verify）：枚举包内条目并与清单精确比对（缺失/多余/种类/链接目标）。
    private func enumeratedEntriesByPath(
        manifestByPath: [String: PackageFileEntry], pluginID: PluginID
    ) throws -> [String: PackageEnumeratedEntry] {
        // ② 清单与实际枚举精确一致。
        let enumerated: [PackageEnumeratedEntry]
        do {
            enumerated = try fileSystem.enumeratePackageEntries()
        } catch let error as PluginError {
            throw error
        } catch {
            throw Self.invalidState(
                "枚举包文件失败",
                pluginID: pluginID, reason: "enumerationFailed"
            )
        }
        var enumeratedByPath: [String: PackageEnumeratedEntry] = [:]
        for item in enumerated {
            guard enumeratedByPath[item.relativePath] == nil else {
                throw Self.invalidState(
                    "包内枚举含重复路径：\(Self.sanitized(item.relativePath))",
                    pluginID: pluginID,
                    relativePath: Self.sanitized(item.relativePath),
                    reason: "duplicateEnumeratedPath"
                )
            }
            enumeratedByPath[item.relativePath] = item
        }
        if let missing = manifestByPath.keys
            .filter({ enumeratedByPath[$0] == nil }).sorted().first {
            throw Self.invalidState(
                "清单登记文件在包内缺失：\(Self.sanitized(missing))",
                pluginID: pluginID,
                relativePath: Self.sanitized(missing),
                reason: "missingFile"
            )
        }
        if let extra = enumeratedByPath.keys
            .filter({ manifestByPath[$0] == nil }).sorted().first {
            throw Self.invalidState(
                "包内存在未登记文件：\(Self.sanitized(extra))",
                pluginID: pluginID,
                relativePath: Self.sanitized(extra),
                reason: "unlistedFile"
            )
        }
        for path in manifestByPath.keys.sorted() {
            guard let entry = manifestByPath[path], let actual = enumeratedByPath[path] else {
                continue
            }
            guard entry.kind == actual.kind else {
                throw Self.invalidState(
                    "包内条目种类与清单不符：\(Self.sanitized(path))",
                    pluginID: pluginID,
                    relativePath: Self.sanitized(path),
                    reason: "kindMismatch"
                )
            }
            if entry.kind == .symbolicLink {
                guard entry.linkTarget == actual.linkTarget else {
                    throw Self.invalidState(
                        "符号链接目标与清单不符：\(Self.sanitized(path))",
                        pluginID: pluginID,
                        relativePath: Self.sanitized(path),
                        reason: "linkTargetMismatch"
                    )
                }
            }
        }
        return enumeratedByPath
    }

    /// 步骤 ③（抽自 verify）：逐文件重算字节数与 SHA-256 并与清单比对。
    private func verifiedFileDigests(
        manifestByPath: [String: PackageFileEntry],
        enumeratedByPath: [String: PackageEnumeratedEntry],
        pluginID: PluginID
    ) throws {
        // ③ 逐文件字节数与 SHA-256 重算比对（错误注明相对路径）。
        for path in manifestByPath.keys.sorted() {
            guard let entry = manifestByPath[path], let actual = enumeratedByPath[path] else {
                continue
            }
            switch entry.kind {
            case .regularFile:
                let data: Data
                do {
                    data = try fileSystem.readPackageFileBytes(relativePath: path)
                } catch let error as PluginError {
                    throw error
                } catch {
                    throw Self.invalidState(
                        "读取包文件失败：\(Self.sanitized(path))",
                        pluginID: pluginID,
                        relativePath: Self.sanitized(path),
                        reason: "readFailed"
                    )
                }
                guard Int64(data.count) == entry.byteCount,
                    actual.byteCount == entry.byteCount else {
                    throw Self.sizeMismatch(
                        path: path, pluginID: pluginID,
                        expected: entry.byteCount, actual: Int64(data.count)
                    )
                }
                let computed = ResourceObjectStore.sha256Hex(data)
                guard computed == entry.sha256Hex.lowercased() else {
                    throw Self.hashMismatch(
                        path: path, pluginID: pluginID,
                        expected: entry.sha256Hex.lowercased(), actual: computed
                    )
                }
            case .symbolicLink:
                guard let target = actual.linkTarget else {
                    throw Self.invalidState(
                        "符号链接目标缺失：\(Self.sanitized(path))",
                        pluginID: pluginID,
                        relativePath: Self.sanitized(path),
                        reason: "linkTargetMismatch"
                    )
                }
                let targetBytes = Data(target.utf8)
                guard Int64(targetBytes.count) == entry.byteCount,
                    actual.byteCount == entry.byteCount else {
                    throw Self.sizeMismatch(
                        path: path, pluginID: pluginID,
                        expected: entry.byteCount, actual: Int64(targetBytes.count)
                    )
                }
                let computed = ResourceObjectStore.sha256Hex(targetBytes)
                guard computed == entry.sha256Hex.lowercased() else {
                    throw Self.hashMismatch(
                        path: path, pluginID: pluginID,
                        expected: entry.sha256Hex.lowercased(), actual: computed
                    )
                }
            }
        }
    }

    /// 步骤 ④（抽自 verify）：符号链接目标解析、逃逸与成环检查。
    private static func validatedSymlinkGraph(
        manifestByPath: [String: PackageFileEntry],
        enumeratedByPath: [String: PackageEnumeratedEntry],
        pluginID: PluginID
    ) throws {
        // ④ 符号链接逃逸与成环检查。
        var symlinkTargets: [String: String] = [:]
        for path in manifestByPath.keys.sorted() {
            guard let entry = manifestByPath[path], entry.kind == .symbolicLink,
                let actual = enumeratedByPath[path], let target = actual.linkTarget else {
                continue
            }
            symlinkTargets[path] = target
        }
        var resolvedTargets: [String: String] = [:]
        for path in symlinkTargets.keys.sorted() {
            guard let target = symlinkTargets[path] else { continue }
            resolvedTargets[path] = try Self.resolvedLinkTarget(
                linkPath: path, target: target, pluginID: pluginID
            )
        }
        for start in symlinkTargets.keys.sorted() {
            var visited = Set<String>()
            var current = start
            while symlinkTargets[current] != nil {
                guard visited.insert(current).inserted else {
                    throw Self.invalidState(
                        "符号链接成环：\(Self.sanitized(start))",
                        pluginID: pluginID,
                        relativePath: Self.sanitized(start),
                        reason: "symlinkCycle"
                    )
                }
                guard let resolved = resolvedTargets[current] else { break }
                if visited.contains(resolved) {
                    throw Self.invalidState(
                        "符号链接成环：\(Self.sanitized(start))",
                        pluginID: pluginID,
                        relativePath: Self.sanitized(start),
                        reason: "symlinkCycle"
                    )
                }
                guard symlinkTargets[resolved] != nil else { break }
                current = resolved
            }
        }
    }

    /// 步骤 ⑤⑥（抽自 verify）：声明架构包含宿主架构、声明入口路径合规且在清单内。
    private func validatedArchitectureAndEntrypoints(
        integrityManifest: PackageIntegrityManifest,
        pluginManifest: PluginManifest,
        manifestByPath: [String: PackageFileEntry],
        pluginID: PluginID
    ) throws {
        // ⑤ 声明架构须包含注入的宿主架构（精确字符串比对）或平台无关通配 "noarch"。
        guard integrityManifest.declaredArchitectures.contains(hostArchitecture)
            || integrityManifest.declaredArchitectures.contains("noarch") else {
            throw Self.invalidState(
                "声明架构不包含宿主架构：\(hostArchitecture)",
                pluginID: pluginID,
                reason: "architectureMismatch",
                extra: [
                    "hostArchitecture": .string(hostArchitecture),
                    "declaredArchitectures": .array(
                        integrityManifest.declaredArchitectures.map { .string($0) }
                    )
                ]
            )
        }

        // ⑥ 声明入口路径须在完整性清单内。
        for path in Self.entrypointPaths(from: pluginManifest.execution) {
            guard PackagePathConfinement.violations(in: path).isEmpty else {
                throw Self.invalidState(
                    "声明入口路径约束违反：\(Self.sanitized(path))",
                    pluginID: pluginID,
                    relativePath: Self.sanitized(path),
                    reason: "invalidEntrypointPath"
                )
            }
            guard manifestByPath[path] != nil else {
                throw Self.invalidState(
                    "声明入口路径不在包完整性清单内：\(Self.sanitized(path))",
                    pluginID: pluginID,
                    relativePath: Self.sanitized(path),
                    reason: "missingEntrypoint"
                )
            }
        }
    }

    /// 步骤 ⑦（抽自 verify）：签名存在性/格式与发布者签名验证，返回签名状态。
    private func signatureStatus(
        mode: PackageVerificationMode,
        integrityManifest: PackageIntegrityManifest,
        pluginID: PluginID
    ) throws -> PackageSignatureStatus {
        // ⑦ 签名与模式。
        let signatureStatus: PackageSignatureStatus
        switch (mode, integrityManifest.publisherSignature) {
        case (.release, .none):
            throw Self.permissionDenied(
                "发布模式要求发布者签名，签名缺失拒绝",
                pluginID: pluginID,
                reason: "signatureMissing",
                extra: ["mode": .string(mode.rawValue)]
            )
        case (.development, .none):
            signatureStatus = .unsignedDevelopment
        case (_, .some(let signature)):
            guard !signature.algorithm.isEmpty, !signature.signature.isEmpty else {
                throw Self.permissionDenied(
                    "发布者签名格式非法（算法或字节为空）",
                    pluginID: pluginID,
                    reason: "signatureMalformed",
                    extra: ["mode": .string(mode.rawValue)]
                )
            }
            let result = signatureVerifier.verifyPackageSignature(
                signature, signedBytes: integrityManifest.canonicalSignedBytes
            )
            guard result.isValid else {
                var extra: [String: JSONValue] = [
                    "mode": .string(mode.rawValue),
                    "algorithm": .string(signature.algorithm)
                ]
                if let reason = result.reason {
                    extra["reason"] = .string(reason)
                }
                throw Self.permissionDenied(
                    "发布者签名验证失败",
                    pluginID: pluginID,
                    reason: "signatureVerificationFailed",
                    extra: extra
                )
            }
            signatureStatus = .verified(algorithm: signature.algorithm)
        }
        return signatureStatus
    }

    // MARK: - 内部辅助

    /// 声明入口路径：process 型取 entrypoints 全部值（去重排序），
    /// declarative 型取 workflowPath（存在时），extensionHost 型取 entry，
    /// inProcess 型无文件入口。
    private static func entrypointPaths(from execution: PluginExecution) -> [String] {
        switch execution {
        case .process(let processExecution):
            return Array(Set(processExecution.entrypoints.values)).sorted()
        case .declarative(let declarativeExecution):
            if let workflowPath = declarativeExecution.workflowPath {
                return [workflowPath]
            }
            return []
        case .extensionHost(let extExecution):
            return [extExecution.entry]
        case .inProcess:
            return []
        }
    }

    /// 词法解析链接目标：相对链接所在目录逐段归约 `.`/`..`；绝对目标、
    /// 逃逸包根、空目标与含反斜杠/控制字符的目标均拒绝（错误只注明
    /// 链接相对路径，不回显目标原文）。成功返回包根相对解析路径
    /// （链接指向包根本身时为空串）。
    private static func resolvedLinkTarget(
        linkPath: String, target: String, pluginID: PluginID
    ) throws -> String {
        func reject(_ message: String, reason: String) -> PluginError {
            invalidState(
                message, pluginID: pluginID,
                relativePath: sanitized(linkPath), reason: reason
            )
        }
        guard !target.isEmpty else {
            throw reject(
                "符号链接目标为空：\(sanitized(linkPath))",
                reason: "symlinkInvalidTarget"
            )
        }
        guard !target.hasPrefix("/") else {
            throw reject(
                "符号链接逃逸包根（绝对目标）：\(sanitized(linkPath))",
                reason: "symlinkEscape"
            )
        }
        let hasControlOrBackslash = target.contains("\\")
            || target.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        guard !hasControlOrBackslash else {
            throw reject(
                "符号链接目标非法：\(sanitized(linkPath))",
                reason: "symlinkInvalidTarget"
            )
        }
        var segments: [String] = Array(
            linkPath.split(separator: "/").dropLast().map { String($0) }
        )
        for rawSegment in target.split(separator: "/", omittingEmptySubsequences: false) {
            let segment = String(rawSegment)
            if segment.isEmpty || segment == "." {
                continue
            }
            if segment == ".." {
                guard !segments.isEmpty else {
                    throw reject(
                        "符号链接逃逸包根：\(sanitized(linkPath))",
                        reason: "symlinkEscape"
                    )
                }
                segments.removeLast()
                continue
            }
            segments.append(segment)
        }
        return segments.joined(separator: "/")
    }

    private static func sizeMismatch(
        path: String, pluginID: PluginID, expected: Int64, actual: Int64
    ) -> PluginError {
        invalidState(
            "包文件字节数与清单不符：\(sanitized(path))"
                + "（声明 \(expected) 字节，实际 \(actual) 字节）",
            pluginID: pluginID,
            relativePath: sanitized(path),
            reason: "sizeMismatch",
            extra: [
                "expectedByteCount": .number(.int(expected)),
                "actualByteCount": .number(.int(actual))
            ]
        )
    }

    private static func hashMismatch(
        path: String, pluginID: PluginID, expected: String, actual: String
    ) -> PluginError {
        invalidState(
            "包文件 SHA-256 与清单不符：\(sanitized(path))",
            pluginID: pluginID,
            relativePath: sanitized(path),
            reason: "hashMismatch",
            extra: [
                "expectedSHA256": .string(expected),
                "actualSHA256": .string(actual)
            ]
        )
    }

    private static func isValidSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit }
    }

    /// 与 PackagePathConfinement 一致的诊断净化。
    static func sanitized(_ raw: String) -> String {
        DirectoryPackageFileSystemBackend.sanitized(raw)
    }

    private static func invalidState(
        _ message: String,
        pluginID: PluginID,
        relativePath: String? = nil,
        reason: String? = nil,
        extra: [String: JSONValue] = [:]
    ) -> PluginError {
        var details: [String: JSONValue] = [
            "pluginID": .string(pluginID.rawValue)
        ]
        if let relativePath { details["relativePath"] = .string(relativePath) }
        if let reason { details["reason"] = .string(reason) }
        for (key, value) in extra { details[key] = value }
        return PluginError.invalidState(message, details: .object(details))
    }

    private static func permissionDenied(
        _ message: String,
        pluginID: PluginID,
        relativePath: String? = nil,
        reason: String? = nil,
        extra: [String: JSONValue] = [:]
    ) -> PluginError {
        var details: [String: JSONValue] = [
            "pluginID": .string(pluginID.rawValue)
        ]
        if let relativePath { details["relativePath"] = .string(relativePath) }
        if let reason { details["reason"] = .string(reason) }
        for (key, value) in extra { details[key] = value }
        return PluginError.permissionDenied(message, details: .object(details))
    }
}
