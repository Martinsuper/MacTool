//
// PackageToolCore.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T36 打包工具核心：参数解析与 validate/package/verify/new 入口（清单加载、完整性编解码、模板生成见同目录扩展文件）。
//
// - validate：StrictJSON 解码 → ManifestValidator → 声明路径包根约束与
//   执行入口存在性（声明式连带工作流文件校验）；
// - package：同口径校验源目录，复用 T30 DirectoryPackageFileSystemBackend
//   枚举与 ResourceObjectStore.sha256Hex 口径计算 PackageIntegrityManifest，
//   规范被签名字节经注入签名闭包得到签名后写出 integrity.json 与文件树
//   （不跟随符号链接、排除 integrity.json 本体与嵌套输出目录自身）；
// - verify：以 T30 验证器核验（签名存在则发布口径验签，缺失明确报告
//   开发未签名），枚举视图排除 integrity.json 本体；
// - install（MECH-9）：以 verify 同口径核验暂存包，开发未签名须显式
//   --trust-development；落位 packages/<id>/<version>/ 并经 PluginKernel
//   管理存储写记录（启用意图恒 false），不创建 current 软链（宿主对齐）；
// - new：模板版本锁定全部派生自 SDK 单一来源常量（PackageToolVersionLock）。
// 全部错误为 PackageToolError（相对路径 + 类别文案），绝不回显源目录
// 绝对路径、文件正文与令牌样例；成功输出仅结论与相对路径摘要。
// 签名闭包与验签器均由调用方注入，本波次不实现真实密码学算法：
// 默认签名闭包恒为未签名，默认验签器恒拒绝（未配置），二者绝不冒充
// 已验证签名。测试注入确定性假签名。

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK

// MARK: - 核心工具

/// 创建校验与打包工具：参数解析、validate/package/verify/new 全部逻辑，
/// CLI（MacToolPluginToolMain）仅做薄封装。
public struct PackageTool: Sendable {
    /// 注入的宿主架构标识（如 macos-arm64），package 默认架构与 verify 判定共用。
    public let hostArchitecture: String
    /// 注入签名闭包（nil 返回表示未签名）。
    public let signer: PackageToolSigner
    /// 注入签名验证器（签名存在时必经其验签）。
    public let signatureVerifier: any PackageSignatureVerifier

    /// 帮助文案（--help/help 输出，退出贡献为 0）。
    public static let usageText = """
    用法：mactool-plugin <子命令> ...
      validate <dir>                            校验插件清单与执行入口
      package <srcDir> <outDir> [--arch <a|macos-universal>]    校验并打包（输出目录须不存在或为空；extensionHost 缺省 noarch）
      verify <dir>                              按完整性清单核验包
      install <pkg|zip> --data-dir <dir> [--trust-development] [--dev]    安装插件包到数据目录（不创建 current 软链，由宿主启动时对齐；开发未签名包需 --trust-development；--dev 等价于 --trust-development 且允许覆盖同版本已存在目录）
      new <outDir> --template swift|declarative|swift-process|ts|ts-webview 生成模板（输出目录须不存在或为空）
      mcp [--socket <path>]                     MCP stdio 代理（逐行转发至统一 MCP 网关 Unix Socket，缺省 MacTool-Data/mcp.sock）
      dev <dir>                                 开发调试会话（监听变更重载，SIGINT/SIGTERM 停会话退出）
      test [--mode native|external|all]         合规测试（缺省 all；原生与外部同语义）
      --help | help                             显示本帮助
    """

    /// 公开构造：宿主架构与签名缝隙均注入，默认值诚实（未签名 + 未配置验签）。
    public init(
        hostArchitecture: String = PackageTool.defaultHostArchitecture(),
        signer: @escaping PackageToolSigner = { _ in nil },
        signatureVerifier: any PackageSignatureVerifier = UnconfiguredPackageSignatureVerifier()
    ) {
        self.hostArchitecture = hostArchitecture
        self.signer = signer
        self.signatureVerifier = signatureVerifier
    }

    /// 本机默认宿主架构标识（编译期架构映射，无 AppKit）。
    public static func defaultHostArchitecture() -> String {
        #if arch(arm64)
        return "macos-arm64"
        #elseif arch(x86_64)
        return "macos-x86_64"
        #else
        return "macos-unknown"
        #endif
    }

    // MARK: 参数解析

    /// 解析命令行参数（不含程序名）；错误一律结构化 PackageToolError。
    public static func parseArguments(_ arguments: [String]) throws -> PackageToolCommand {
        guard let head = arguments.first else {
            throw PackageToolError.argumentError("缺少子命令")
        }
        if head == "--help" || head == "help" || head == "-h" {
            guard arguments.count == 1 else {
                throw PackageToolError.argumentError("帮助不接受额外参数")
            }
            return .help
        }
        let rest = Array(arguments.dropFirst())
        switch head {
        case "validate":
            if rest.count == 1, rest[0] == "--help" || rest[0] == "help" || rest[0] == "-h" {
                return .help
            }
            guard rest.count == 1, !rest[0].isEmpty, !rest[0].hasPrefix("-") else {
                throw PackageToolError.argumentError("validate 需要恰好一个目录参数")
            }
            return .validate(directory: rest[0])
        case "verify":
            if rest.count == 1, rest[0] == "--help" || rest[0] == "help" || rest[0] == "-h" {
                return .help
            }
            guard rest.count == 1, !rest[0].isEmpty, !rest[0].hasPrefix("-") else {
                throw PackageToolError.argumentError("verify 需要恰好一个目录参数")
            }
            return .verify(directory: rest[0])
        case "dev":
            if rest.count == 1, rest[0] == "--help" || rest[0] == "help" || rest[0] == "-h" {
                return .help
            }
            guard rest.count == 1, !rest[0].isEmpty, !rest[0].hasPrefix("-") else {
                throw PackageToolError.argumentError("dev 需要恰好一个目录参数")
            }
            return .dev(directory: rest[0])
        case "install":
            return try parseInstallArguments(rest)
        case "package":
            return try parsePackageArguments(rest)
        case "new":
            return try parseNewArguments(rest)
        case "mcp":
            return try parseMCPArguments(rest)
        case "test":
            return try parseTestArguments(rest)
        case "compliance-fixture":
            guard rest.isEmpty else {
                throw PackageToolError.argumentError("compliance-fixture 不接受参数")
            }
            return .complianceFixture
        default:
            throw PackageToolError.unknownCommand
        }
    }

    private static func parsePackageArguments(_ rest: [String]) throws -> PackageToolCommand {
        var positionals: [String] = []
        var architecture: String?
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            if argument == "--arch" {
                guard architecture == nil else {
                    throw PackageToolError.argumentError("--arch 参数重复")
                }
                guard index + 1 < rest.count else {
                    throw PackageToolError.argumentError("--arch 缺少参数值")
                }
                try validateArchitecture(rest[index + 1])
                architecture = rest[index + 1]
                index += 2
            } else if argument.hasPrefix("--arch=") {
                guard architecture == nil else {
                    throw PackageToolError.argumentError("--arch 参数重复")
                }
                let value = String(argument.dropFirst("--arch=".count))
                try validateArchitecture(value)
                architecture = value
                index += 1
            } else if argument.hasPrefix("-") {
                throw PackageToolError.argumentError("package 含未知参数")
            } else {
                positionals.append(argument)
                index += 1
            }
        }
        guard positionals.count == 2, !positionals[0].isEmpty, !positionals[1].isEmpty else {
            throw PackageToolError.argumentError("package 需要源目录与输出目录两个参数")
        }
        return .package(
            sourceDirectory: positionals[0],
            outputDirectory: positionals[1],
            architecture: architecture
        )
    }

    private static func parseInstallArguments(_ rest: [String]) throws -> PackageToolCommand {
        if rest.count == 1, rest[0] == "--help" || rest[0] == "help" || rest[0] == "-h" {
            return .help
        }
        var positionals: [String] = []
        var dataDirectory: String?
        var trustDevelopment = false
        var dev = false
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            if argument == "--data-dir" {
                guard dataDirectory == nil else {
                    throw PackageToolError.argumentError("--data-dir 参数重复")
                }
                guard index + 1 < rest.count, !rest[index + 1].isEmpty,
                    !rest[index + 1].hasPrefix("-") else {
                    throw PackageToolError.argumentError("--data-dir 缺少参数值")
                }
                dataDirectory = rest[index + 1]
                index += 2
            } else if argument.hasPrefix("--data-dir=") {
                guard dataDirectory == nil else {
                    throw PackageToolError.argumentError("--data-dir 参数重复")
                }
                let value = String(argument.dropFirst("--data-dir=".count))
                guard !value.isEmpty, !value.hasPrefix("-") else {
                    throw PackageToolError.argumentError("--data-dir 参数值非法")
                }
                dataDirectory = value
                index += 1
            } else if argument == "--trust-development" {
                guard !trustDevelopment else {
                    throw PackageToolError.argumentError("--trust-development 参数重复")
                }
                trustDevelopment = true
                index += 1
            } else if argument == "--dev" {
                guard !dev else {
                    throw PackageToolError.argumentError("--dev 参数重复")
                }
                dev = true
                index += 1
            } else if argument.hasPrefix("-") {
                throw PackageToolError.argumentError("install 含未知参数")
            } else {
                positionals.append(argument)
                index += 1
            }
        }
        guard positionals.count == 1, !positionals[0].isEmpty else {
            throw PackageToolError.argumentError("install 需要恰好一个包目录或 ZIP 参数")
        }
        guard let dataDirectory else {
            throw PackageToolError.argumentError("install 缺少 --data-dir 参数")
        }
        return .install(
            package: positionals[0], dataDirectory: dataDirectory,
            trustDevelopment: trustDevelopment, dev: dev
        )
    }

    private static func parseNewArguments(_ rest: [String]) throws -> PackageToolCommand {
        var positionals: [String] = []
        var templateRaw: String?
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            if argument == "--template" {
                guard templateRaw == nil else {
                    throw PackageToolError.argumentError("--template 参数重复")
                }
                guard index + 1 < rest.count else {
                    throw PackageToolError.argumentError("--template 缺少参数值")
                }
                templateRaw = rest[index + 1]
                index += 2
            } else if argument.hasPrefix("--template=") {
                guard templateRaw == nil else {
                    throw PackageToolError.argumentError("--template 参数重复")
                }
                templateRaw = String(argument.dropFirst("--template=".count))
                index += 1
            } else if argument.hasPrefix("-") {
                throw PackageToolError.argumentError("new 含未知参数")
            } else {
                positionals.append(argument)
                index += 1
            }
        }
        guard positionals.count == 1, !positionals[0].isEmpty else {
            throw PackageToolError.argumentError("new 需要恰好一个输出目录参数")
        }
        guard let templateRaw, !templateRaw.isEmpty else {
            throw PackageToolError.argumentError("new 缺少 --template 参数")
        }
        guard let template = PackageToolTemplate(rawValue: templateRaw) else {
            throw PackageToolError.argumentError("模板参数非法")
        }
        return .create(template: template, outputDirectory: positionals[0])
    }

    private static func parseTestArguments(_ rest: [String]) throws -> PackageToolCommand {
        if rest.count == 1, rest[0] == "--help" || rest[0] == "help" || rest[0] == "-h" {
            return .help
        }
        var modeRaw: String?
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            if argument == "--mode" {
                guard modeRaw == nil else {
                    throw PackageToolError.argumentError("--mode 参数重复")
                }
                guard index + 1 < rest.count else {
                    throw PackageToolError.argumentError("--mode 缺少参数值")
                }
                modeRaw = rest[index + 1]
                index += 2
            } else if argument.hasPrefix("--mode=") {
                guard modeRaw == nil else {
                    throw PackageToolError.argumentError("--mode 参数重复")
                }
                modeRaw = String(argument.dropFirst("--mode=".count))
                index += 1
            } else {
                throw PackageToolError.argumentError("test 含未知参数")
            }
        }
        guard let modeRaw, let mode = ComplianceTestMode(rawValue: modeRaw) else {
            if modeRaw == nil {
                return .test(mode: .all)
            }
            throw PackageToolError.argumentError("--mode 参数非法")
        }
        return .test(mode: mode)
    }

    private static func validateArchitecture(_ raw: String) throws {
        let valid = !raw.isEmpty && !raw.hasPrefix("-") && raw.allSatisfy { character in
            character.isLetter || character.isNumber || character == "-" || character == "_" || character == "."
        }
        guard valid else {
            throw PackageToolError.argumentError("架构参数非法")
        }
    }

    // MARK: 运行入口（CLI 薄封装调用点）

    /// 执行参数数组，返回成功摘要（仅结论与相对路径）；失败抛结构化错误，
    /// 由 CLI 收敛为非零退出码。帮助返回 usageText（CLI 以 0 退出）。
    public func run(arguments: [String]) throws -> String {
        switch try Self.parseArguments(arguments) {
        case .help:
            return Self.usageText
        case .validate(let directory):
            let result = try validatePackage(at: Self.absoluteURL(for: directory))
            let entries = result.entrypointPaths.isEmpty ? "-" : result.entrypointPaths.joined(separator: ",")
            return "validate: ok \(result.pluginID)@\(result.version) "
                + "execution=\(result.executionMode) entries=\(entries)"
        case .package(let source, let output, let architecture):
            let result = try package(
                sourceDirectory: Self.absoluteURL(for: source),
                outputDirectory: Self.absoluteURL(for: output),
                architecture: architecture
            )
            let signature = result.signatureAlgorithm ?? "未签名（开发）"
            return "package: ok \(result.pluginID)@\(result.version) arch=\(result.architecture) "
                + "files=\(result.files.count) signature=\(signature)"
        case .verify(let directory):
            let report = try verifyPackage(at: Self.absoluteURL(for: directory))
            return "verify: ok \(report.pluginID.rawValue)@\(report.packageVersion.description) "
                + "files=\(report.fileCount) signature=\(report.signatureStatus.displayName)"
        case .install(let package, let dataDirectory, let trustDevelopment, let dev):
            let result = try installPackage(
                at: Self.absoluteURL(for: package),
                dataDirectory: Self.absoluteURL(for: dataDirectory),
                trustDevelopment: trustDevelopment || dev,
                dev: dev
            )
            return "install: ok \(result.pluginID)@\(result.version) -> \(result.destinationRelativePath)"
        case .mcp(let socketPath):
            // MCP 代理会话永不返回到摘要打印：runCLI 在转发结束后直接退出进程，
            // 保证 main 的 print(summary) 不污染 stdout 的纯净 JSON-RPC 行。
            MCPProxyCLI.runCLI(socketPath: socketPath)
        case .create(let template, let output):
            let result = try createTemplate(at: Self.absoluteURL(for: output), template: template)
            return "new: ok template=\(result.template.rawValue) files=\(result.files.joined(separator: ","))"
        case .dev(let directory):
            return try runDevCommand(directory: Self.absoluteURL(for: directory))
        case .test(let mode):
            return try runComplianceTestCommand(mode: mode)
        case .complianceFixture:
            runComplianceFixtureEntry()
        }
    }

    // MARK: validate

    /// 校验包目录：清单合法、声明路径受包根约束、执行入口在目录内存在。
    public func validatePackage(at directory: URL) throws -> PackageToolValidateResult {
        let loaded = try loadManifest(at: directory, requireEntryFiles: true)
        let manifest = loaded.manifest
        return PackageToolValidateResult(
            pluginID: manifest.id.rawValue,
            version: manifest.version.description,
            executionMode: Self.executionModeName(manifest.execution),
            entrypointPaths: Self.entrypointPaths(of: manifest)
        )
    }

    // MARK: package

    /// 打包：同 validate 口径校验源目录后枚举登记、签名并复制文件树，
    /// 写出 outDir/integrity.json（输出目录须不存在或为空）。
    public func package(
        sourceDirectory: URL,
        outputDirectory: URL,
        architecture: String?
    ) throws -> PackageToolPackageResult {
        if let architecture {
            try Self.validateArchitecture(architecture)
        }
        let loaded = try loadManifest(at: sourceDirectory, requireEntryFiles: true)
        let manifest = loaded.manifest
        let defaultArch: String
        if case .extensionHost = manifest.execution {
            defaultArch = "noarch"
        } else {
            defaultArch = hostArchitecture
        }
        let arch = architecture ?? defaultArch
        try Self.validateArchitecture(arch)

        let sourceRoot = sourceDirectory.standardizedFileURL
        let outputRoot = outputDirectory.standardizedFileURL
        let sourcePath = sourceRoot.path
        let outputPath = outputRoot.path
        guard outputPath != sourcePath, !sourcePath.hasPrefix(outputPath + "/") else {
            throw PackageToolError.argumentError("输出目录不能是源目录本身或其祖先")
        }
        // 输出目录嵌套在源目录内时，其相对前缀下的条目整体排除。
        let nestedOutputPrefix: String? = outputPath.hasPrefix(sourcePath + "/")
            ? String(outputPath.dropFirst(sourcePath.count + 1))
            : nil

        let backend = DirectoryPackageFileSystemBackend(rootURL: sourceRoot)
        let enumerated: [PackageEnumeratedEntry]
        do {
            enumerated = try backend.enumeratePackageEntries()
        } catch let error as PluginError {
            throw PackageToolError.ioFailed(error.message)
        } catch {
            throw PackageToolError.ioFailed("枚举源目录失败")
        }
        let included = enumerated.filter { entry in
            guard entry.relativePath != "integrity.json" else { return false }
            if let nestedOutputPrefix {
                return entry.relativePath != nestedOutputPrefix
                    && !entry.relativePath.hasPrefix(nestedOutputPrefix + "/")
            }
            return true
        }

        var fileEntries: [PackageFileEntry] = []
        fileEntries.reserveCapacity(included.count)
        for entry in included {
            switch entry.kind {
            case .regularFile:
                let data: Data
                do {
                    data = try backend.readPackageFileBytes(relativePath: entry.relativePath)
                } catch {
                    throw PackageToolError.ioFailed(entry.relativePath)
                }
                fileEntries.append(.regularFile(relativePath: entry.relativePath, contents: data))
            case .symbolicLink:
                guard let target = entry.linkTarget else {
                    throw PackageToolError.ioFailed(entry.relativePath)
                }
                fileEntries.append(.symbolicLink(relativePath: entry.relativePath, linkTarget: target))
            }
        }

        let unsigned = PackageIntegrityManifest(
            pluginID: manifest.id,
            packageVersion: manifest.version,
            declaredArchitectures: arch == "macos-universal" ? ["macos-arm64", "macos-x86_64"] : [arch],
            files: fileEntries.sorted { $0.relativePath < $1.relativePath },
            publisherSignature: nil
        )
        let signature = signer(unsigned.canonicalSignedBytes)
        let signed = PackageIntegrityManifest(
            pluginID: unsigned.pluginID,
            packageVersion: unsigned.packageVersion,
            declaredArchitectures: unsigned.declaredArchitectures,
            files: unsigned.files,
            publisherSignature: signature
        )

        try Self.prepareEmptyDirectory(outputRoot)

        let fileManager = FileManager.default
        for entry in included {
            let sourceURL = Self.url(sourceRoot, relativePath: entry.relativePath)
            let destinationURL = Self.url(outputRoot, relativePath: entry.relativePath)
            do {
                try fileManager.createDirectory(
                    at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                switch entry.kind {
                case .regularFile:
                    try fileManager.copyItem(at: sourceURL, to: destinationURL)
                case .symbolicLink:
                    try fileManager.createSymbolicLink(
                        atPath: destinationURL.path,
                        withDestinationPath: entry.linkTarget ?? ""
                    )
                }
            } catch {
                throw PackageToolError.ioFailed(entry.relativePath)
            }
        }

        let integrityData = try Self.integrityJSONData(signed)
        do {
            try integrityData.write(
                to: Self.url(outputRoot, relativePath: "integrity.json"), options: [.atomic]
            )
        } catch {
            throw PackageToolError.ioFailed("integrity.json")
        }

        return PackageToolPackageResult(
            pluginID: manifest.id.rawValue,
            version: manifest.version.description,
            architecture: arch,
            files: included.map(\.relativePath).sorted(),
            signatureAlgorithm: signature?.algorithm
        )
    }

    // MARK: verify

    /// 核验包：读取 integrity.json + manifest.json，以 T30 验证器完整核验。
    /// 签名存在则发布口径验签；缺失明确报告开发未签名。
    public func verifyPackage(at directory: URL) throws -> PackageVerificationReport {
        let loaded = try loadManifest(at: directory, requireEntryFiles: false)
        let manifest = loaded.manifest
        let integrityURL = Self.url(directory, relativePath: "integrity.json")
        guard Self.fileExists(integrityURL) else {
            throw PackageToolError.integrityMissing
        }
        let integrityData: Data
        do {
            integrityData = try Data(contentsOf: integrityURL)
        } catch {
            throw PackageToolError.ioFailed("integrity.json")
        }
        let integrity = try Self.decodeIntegrityManifest(from: integrityData)
        let backend = ExcludingFileBackend(
            base: DirectoryPackageFileSystemBackend(rootURL: directory.standardizedFileURL),
            excludedRelativePaths: ["integrity.json"]
        )
        let mode: PackageVerificationMode = integrity.publisherSignature == nil ? .development : .release
        let verifier = PackageIntegrityVerifier(
            fileSystem: backend,
            signatureVerifier: signatureVerifier,
            hostArchitecture: hostArchitecture
        )
        do {
            return try verifier.verify(
                integrityManifest: integrity, pluginManifest: manifest, mode: mode
            )
        } catch let error as PluginError {
            // T30 错误已净化：仅相对路径、类别与摘要计数。
            throw PackageToolError.verificationFailed(error.message)
        } catch {
            throw PackageToolError.verificationFailed("完整性验证失败")
        }
    }

    // MARK: new

    /// 生成模板：输出目录须不存在或为空（已存在且非空拒绝覆盖）。
    public func createTemplate(at outputDirectory: URL, template: PackageToolTemplate) throws -> PackageToolCreateResult {
        let outputRoot = outputDirectory.standardizedFileURL
        try Self.prepareEmptyDirectory(outputRoot)
        let files = try Self.templateFiles(template)
        let fileManager = FileManager.default
        for relativePath in files.keys.sorted() {
            let destinationURL = Self.url(outputRoot, relativePath: relativePath)
            do {
                try fileManager.createDirectory(
                    at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try Data((files[relativePath] ?? "").utf8).write(to: destinationURL, options: [.atomic])
            } catch {
                throw PackageToolError.ioFailed(relativePath)
            }
        }
        return PackageToolCreateResult(template: template, files: files.keys.sorted())
    }
}
