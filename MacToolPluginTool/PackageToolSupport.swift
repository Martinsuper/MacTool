//
// PackageToolSupport.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T36 清单加载与路径辅助（PackageTool 扩展）：包根约束、入口存在性、目录准备。

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK

/// 已加载并校验的清单（内部传递类型）。
struct PackageToolLoadedManifest {
    let manifest: PluginManifest
}

extension PackageTool {
    func loadManifest(at directory: URL, requireEntryFiles: Bool) throws -> PackageToolLoadedManifest {
        let root = directory.standardizedFileURL
        guard Self.fileExists(root) else {
            throw PackageToolError.directoryNotFound
        }
        guard Self.isDirectory(root) else {
            throw PackageToolError.notDirectory
        }
        let manifestURL = Self.url(root, relativePath: "manifest.json")
        guard Self.fileExists(manifestURL), !Self.isDirectory(manifestURL) else {
            throw PackageToolError.missingManifest
        }
        let data: Data
        do {
            data = try Data(contentsOf: manifestURL)
        } catch {
            throw PackageToolError.ioFailed("manifest.json")
        }
        let bytes = [UInt8](data)
        let parsed: JSONValue
        do {
            parsed = try StrictJSON.parse(bytes)
        } catch {
            let issues = ManifestValidator.validateManifest(bytes)
            throw PackageToolError.invalidManifest(Self.summarize(issues))
        }
        let decoded = try? PluginManifest(json: parsed, path: .root)
        // 声明式包连带校验工作流定义文件内容（存在时）。
        var workflowFiles: [String: [UInt8]] = [:]
        if let decoded, case .declarative(let execution) = decoded.execution,
            let workflowPath = execution.workflowPath,
            let workflowData = try? Data(contentsOf: Self.url(root, relativePath: workflowPath)) {
            workflowFiles[workflowPath] = [UInt8](workflowData)
        }
        let issues = ManifestValidator.validateDeclarativeManifest(bytes, workflowFiles: workflowFiles)
        guard issues.isEmpty else {
            throw PackageToolError.invalidManifest(Self.summarize(issues))
        }
        guard let manifest = decoded else {
            throw PackageToolError.invalidManifest("$ [decodeFailure]")
        }
        // 声明路径包根约束（解码层已校验，此处纵深复核，诊断不回显原值）。
        for path in Self.allDeclaredPaths(of: manifest) {
            if let violation = PackagePathConfinement.violations(in: path).first {
                throw PackageToolError.invalidPath(violation.description)
            }
        }
        if requireEntryFiles {
            for entrypoint in Self.entrypointPaths(of: manifest) {
                try Self.requireEntryFile(root: root, relativePath: entrypoint)
            }
            if case .extensionHost(let ext) = manifest.execution, let webviewRoot = ext.webviewRoot {
                try Self.requireEntryDirectory(root: root, relativePath: webviewRoot)
            }
        }
        return PackageToolLoadedManifest(manifest: manifest)
    }

    private static func requireEntryFile(root: URL, relativePath: String) throws {
        let url = Self.url(root, relativePath: relativePath)
        guard fileExists(url), !isDirectory(url) else {
            throw PackageToolError.missingEntrypoint(relativePath)
        }
        guard isInside(root: root, url: url) else {
            throw PackageToolError.invalidPath("\(relativePath) [symlinkEscape]")
        }
    }

    private static func requireEntryDirectory(root: URL, relativePath: String) throws {
        let url = Self.url(root, relativePath: relativePath)
        guard isDirectory(url) else {
            throw PackageToolError.missingEntrypoint(relativePath)
        }
        guard isInside(root: root, url: url) else {
            throw PackageToolError.invalidPath("\(relativePath) [symlinkEscape]")
        }
    }

    static func executionModeName(_ execution: PluginExecution) -> String {
        switch execution {
        case .inProcess: return PluginExecutionMode.inProcess.rawValue
        case .process: return PluginExecutionMode.process.rawValue
        case .declarative: return PluginExecutionMode.declarative.rawValue
        case .extensionHost: return PluginExecutionMode.extensionHost.rawValue
        }
    }

    /// 声明的执行入口相对路径（process 全部入口值、declarative 工作流路径、extensionHost entry）。
    static func entrypointPaths(of manifest: PluginManifest) -> [String] {
        switch manifest.execution {
        case .process(let execution):
            return Array(Set(execution.entrypoints.values)).sorted()
        case .declarative(let execution):
            return execution.workflowPath.map { [$0] } ?? []
        case .extensionHost(let execution):
            return [execution.entry]
        case .inProcess:
            return []
        }
    }

    /// 全部声明路径（执行入口 + 工作流贡献），排序去重。
    private static func allDeclaredPaths(of manifest: PluginManifest) -> [String] {
        var paths = Set(entrypointPaths(of: manifest))
        if case .extensionHost(let ext) = manifest.execution, let webviewRoot = ext.webviewRoot {
            paths.insert(webviewRoot)
        }
        for workflow in manifest.contributions.workflows {
            paths.insert(workflow.path)
        }
        return paths.sorted()
    }

    private static func summarize(_ issues: [ManifestValidationIssue]) -> String {
        guard let first = issues.first else { return "$ [decodeFailure]" }
        let suffix = issues.count > 1 ? "（共 \(issues.count) 项）" : ""
        return "\(first.path.description) [\(codeCategory(first.code))]\(suffix)"
    }

    /// 失败类别名（不携带关联原文，避免回显声明值）。
    private static func codeCategory(_ code: ManifestValidationCode) -> String {
        switch code {
        case .invalidJSON: return "invalidJSON"
        case .schemaFailure: return "schemaFailure"
        case .decodeFailure: return "decodeFailure"
        case .unsupportedManifestVersion: return "unsupportedManifestVersion"
        case .unsupportedWorkflowVersion: return "unsupportedWorkflowVersion"
        case .unknownField: return "unknownField"
        case .missingField: return "missingField"
        case .missingEntrypoint: return "missingEntrypoint"
        case .idConflict: return "idConflict"
        case .invalidReference: return "invalidReference"
        case .invalidPath: return "invalidPath"
        case .invalidIdentifier: return "invalidIdentifier"
        case .invalidValue: return "invalidValue"
        case .fieldNotAllowedForMode: return "fieldNotAllowedForMode"
        case .duplicateNode: return "duplicateNode"
        case .danglingDependency: return "danglingDependency"
        case .cyclicDependency: return "cyclicDependency"
        case .invalidParameterReference: return "invalidParameterReference"
        case .unknownNodeType: return "unknownNodeType"
        }
    }

    // MARK: install（MECH-9）

    /// 安装插件包到数据目录：CLI 复刻宿主安装的非交互部分（校验 → 信任
    /// 门槛 → 落位 → 管理记录），顺序与回滚镜像 ManagementPageHandler：
    /// 目录输入先复制到临时暂存（原目录不动），ZIP 经 ditto 解压到暂存；
    /// 核验通过后暂存目录整体移入 `packages/<id>/<version>/`，再经
    /// PluginKernel 管理存储 upsert 记录（活动版本 = 本次版本、启用意图
    /// 恒 false；同 ID 既有记录的授权快照与配置元数据保留，其余记录
    /// 原样不动）；记录写入失败删除已落位目录回滚。不创建 `current`
    /// 软链——它由宿主在启动扫描/激活前对齐到记录的活动版本。
    public func installPackage(
        at source: URL, dataDirectory: URL, trustDevelopment: Bool
    ) throws -> PackageToolInstallResult {
        let fileManager = FileManager.default
        let sourceRoot = source.standardizedFileURL
        guard Self.fileExists(sourceRoot) else {
            throw PackageToolError.directoryNotFound
        }
        let sourceIsDirectory = Self.isDirectory(sourceRoot)
        let sourceIsZip = !sourceIsDirectory && sourceRoot.pathExtension.lowercased() == "zip"
        guard sourceIsDirectory || sourceIsZip else {
            throw PackageToolError.notDirectory
        }

        let stagingRoot = fileManager.temporaryDirectory
            .appendingPathComponent("mactool-plugin-install-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: stagingRoot) }
        let stagedPackage = try Self.stagedPackage(
            sourceRoot, isZip: sourceIsZip, stagingRoot: stagingRoot
        )

        // 解压后安全扫描：拒绝指向包外的符号链接与超总量包（M7，镜像宿主受限解压器口径）。
        try Self.validateStagedTree(stagedPackage)

        // 清单 + 完整性与 verify 同口径；外部包不得声明 inProcess 代码加载
        // （镜像 ManagementPageHandler 对外部包的拒绝）。
        let manifest = try loadManifest(at: stagedPackage, requireEntryFiles: false).manifest
        if case .inProcess = manifest.execution {
            throw PackageToolError.invalidManifest("外部包不能向宿主加载进程内代码")
        }
        let report = try verifyPackage(at: stagedPackage)
        if report.signatureStatus.isUnsignedDevelopment || report.mode == .development {
            guard trustDevelopment else {
                throw PackageToolError.installTrustRequired
            }
        }

        let dataRoot = dataDirectory.standardizedFileURL
        let destination = PluginPlatformPackageLayout.packageDirectory(
            platformDirectory: dataRoot, pluginID: report.pluginID, version: report.packageVersion
        )
        guard !Self.fileExists(destination) else {
            throw PackageToolError.installDestinationExists
        }

        // 管理记录基线先行读取：存储损坏/不可读在此失败，尚未落位任何文件。
        let store = PluginManagementStore(directory: dataRoot, clock: SystemMonotonicOperationClock())
        let previous: ManagedPluginRecord?
        do {
            previous = try store.record(for: report.pluginID)
        } catch {
            throw PackageToolError.ioFailed("plugin-management.json")
        }

        var didMove = false
        do {
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try fileManager.moveItem(at: stagedPackage, to: destination)
            didMove = true
        } catch {
            // 仅删除本调用落位的内容（并发安装先到者的目录不受影响，M8）。
            if didMove {
                try? fileManager.removeItem(at: destination)
            }
            throw PackageToolError.ioFailed(
                "packages/\(report.pluginID.rawValue)/\(report.packageVersion.description)"
            )
        }

        // 记录构造镜像 PluginInstallTransaction：启用意图恒 false，
        // 授权快照与配置元数据保留既有记录值（新装为空集/空对象）；
        // 时间戳由存储 upsert 刷新，本处只满足构造下界。
        do {
            let newRecord = try ManagedPluginRecord(
                pluginID: report.pluginID,
                activeVersion: report.packageVersion,
                enabledIntent: false,
                grantedCapabilities: previous?.grantedCapabilities ?? [],
                configurationMetadata: previous?.configurationMetadata ?? .object([:]),
                updatedAtMilliseconds: previous?.updatedAtMilliseconds ?? 0
            )
            _ = try store.upsert(newRecord)
        } catch {
            if didMove {
                try? fileManager.removeItem(at: destination)
            }
            throw PackageToolError.ioFailed("plugin-management.json")
        }

        return PackageToolInstallResult(
            pluginID: report.pluginID.rawValue,
            version: report.packageVersion.description,
            destinationRelativePath: "packages/\(report.pluginID.rawValue)/\(report.packageVersion.description)",
            signatureStatus: report.signatureStatus.displayName
        )
    }

    /// 暂存树安全扫描：符号链接不得逃逸包根，总大小（常规文件）≤256MiB。
    private static func validateStagedTree(_ root: URL) throws {
        let fileManager = FileManager.default
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        var totalBytes = 0
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        ) else {
            throw PackageToolError.installArchiveInvalid("无法枚举安装包内容")
        }
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(
                forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
            )
            if values?.isSymbolicLink == true {
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL
                if resolved.path != resolvedRoot.path && !resolved.path.hasPrefix(resolvedRoot.path + "/") {
                    throw PackageToolError.installArchiveInvalid("安装包含指向包外的符号链接，已拒绝")
                }
                continue
            }
            if values?.isRegularFile == true {
                totalBytes += values?.fileSize ?? 0
                if totalBytes > 256 * 1024 * 1024 {
                    throw PackageToolError.installArchiveInvalid("安装总大小超过 256MiB，已拒绝")
                }
            }
        }
    }

    /// 暂存输入：ZIP 解压到暂存根并解析唯一包根；目录输入复制到暂存子目录
    /// （镜像宿主「先复制到 staging 再校验」的顺序，原输入保持不动）。
    private static func stagedPackage(_ source: URL, isZip: Bool, stagingRoot: URL) throws -> URL {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            if isZip {
                try Self.extractZipArchive(source, to: stagingRoot)
                return try Self.resolvedExtractedPackageRoot(stagingRoot)
            }
            let staged = stagingRoot.appendingPathComponent("package", isDirectory: true)
            try fileManager.copyItem(at: source, to: staged)
            return staged
        } catch let error as PackageToolError {
            throw error
        } catch {
            throw PackageToolError.ioFailed("staging")
        }
    }

    /// 经 /usr/bin/ditto 解压 ZIP（与构建脚本同口径，如 ditto -x -k）。
    private static func extractZipArchive(_ archive: URL, to destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, destination.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw PackageToolError.installArchiveInvalid("无法启动解压进程")
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw PackageToolError.installArchiveInvalid("ZIP 解压失败")
        }
    }

    /// 解压根解析（镜像宿主 PluginArchiveInstaller 的根判定）：暂存根直接
    /// 含 manifest.json 时即包根；否则唯一含 manifest.json 的非隐藏子目录
    /// 为包根；__MACOSX 元数据目录不计入包内容。
    private static func resolvedExtractedPackageRoot(_ stagingRoot: URL) throws -> URL {
        let fileManager = FileManager.default
        try? fileManager.removeItem(
            at: stagingRoot.appendingPathComponent("__MACOSX", isDirectory: true)
        )
        if fileExists(stagingRoot.appendingPathComponent("manifest.json")) {
            return stagingRoot
        }
        let candidates = ((try? fileManager.contentsOfDirectory(
            at: stagingRoot, includingPropertiesForKeys: nil
        )) ?? []).filter {
            !$0.lastPathComponent.hasPrefix(".")
                && fileExists($0.appendingPathComponent("manifest.json"))
        }
        guard candidates.count == 1, let root = candidates.first,
            isInside(root: stagingRoot, url: root) else {
            throw PackageToolError.installArchiveInvalid("压缩包中未找到唯一的完整插件目录")
        }
        return root
    }

    // MARK: 路径与目录辅助

    /// 相对路径按当前工作目录解析为绝对 URL（不回显于任何诊断）。
    static func absoluteURL(for path: String) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        let cwd = FileManager.default.currentDirectoryPath
        return URL(fileURLWithPath: (cwd as NSString).appendingPathComponent(path)).standardizedFileURL
    }

    static func url(_ root: URL, relativePath: String) -> URL {
        var url = root
        for component in relativePath.split(separator: "/") {
            url = url.appendingPathComponent(String(component))
        }
        return url
    }

    static func fileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDirectory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// 解析符号链接后的路径仍在包根内（词法约束之外的纵深检查）。
    static func isInside(root: URL, url: URL) -> Bool {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let filePath = url.resolvingSymlinksInPath().standardizedFileURL.path
        return filePath == rootPath || filePath.hasPrefix(rootPath + "/")
    }

    /// 输出目录须不存在或为空目录；已存在且非空/为文件时拒绝覆盖。
    static func prepareEmptyDirectory(_ url: URL) throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) {
            guard isDirectory(url) else {
                throw PackageToolError.destinationNotEmpty
            }
            let contents = try? fileManager.contentsOfDirectory(atPath: url.path)
            guard let contents else {
                throw PackageToolError.ioFailed("输出目录")
            }
            guard contents.isEmpty else {
                throw PackageToolError.destinationNotEmpty
            }
            return
        }
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw PackageToolError.ioFailed("输出目录")
        }
    }
}
