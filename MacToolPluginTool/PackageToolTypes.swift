//
// PackageToolTypes.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T36 工具公共类型：版本锁定常量、结构化错误、子命令、结果与签名缝隙。
// swiftlint:disable force_try
// 理由：版本锁定值均由单一来源常量派生，构造失败属编程错误。

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK

// MARK: - 版本锁定（单一来源常量派生）

/// 模板版本锁定：全部派生自 SDK/CoreTypes 常量，禁止硬编码漂移副本。
public enum PackageToolVersionLock {
    /// 协议版本：CoreTypes 的 `ProtocolVersion.v1`。
    public static let protocolVersion = ProtocolVersion.v1
    /// 清单版本：PluginSDK 的 `ManifestSpecVersion.v1`。
    public static let manifestVersion = ManifestSpecVersion.v1
    /// 工作流版本：PluginSDK 的 `WorkflowSpecVersion.v1`。
    public static let workflowVersion = WorkflowSpecVersion.v1
    /// 宿主 API 兼容范围：由协议主版本派生（>=v1.0.0 <v+1.0.0）。
    public static let hostAPI: VersionRange = makeHostAPI()

    private static func makeHostAPI() -> VersionRange {
        let major = ProtocolVersion.v1.major
        let lower = try! SemanticVersion(major: major, minor: 0, patch: 0)
        let upper = try! SemanticVersion(major: major + 1, minor: 0, patch: 0)
        return try! VersionRange(comparators: [
            VersionRange.Comparator(op: .ge, version: lower),
            VersionRange.Comparator(op: .lt, version: upper)
        ])
    }
}

// MARK: - 结构化错误

/// 打包工具错误：类别 + 相对路径/固定诊断，绝不携带绝对路径与正文。
public enum PackageToolError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 参数解析错误（诊断为固定文案，不回显参数原文）。
    case argumentError(String)
    /// 未知子命令。
    case unknownCommand
    /// 目录不存在（不回显路径）。
    case directoryNotFound
    /// 路径存在但不是目录。
    case notDirectory
    /// manifest.json 缺失。
    case missingManifest
    /// 清单非法（载荷为 JSONPath + 失败类别）。
    case invalidManifest(String)
    /// 声明路径违反包根约束（载荷为违反类别文案）。
    case invalidPath(String)
    /// 执行入口路径在目录内不存在（载荷为包根相对路径）。
    case missingEntrypoint(String)
    /// 输出/模板目标已存在且非空（拒绝覆盖）。
    case destinationNotEmpty
    /// integrity.json 缺失。
    case integrityMissing
    /// integrity.json 非法（载荷为字段级类别）。
    case integrityInvalid(String)
    /// 完整性验证失败（载荷为 T30 验证器已净化的诊断）。
    case verificationFailed(String)
    /// 读写失败（载荷为相对路径或固定类别文案）。
    case ioFailed(String)
    /// install 目标已存在（同 ID 同版本），拒绝重复安装。
    case installDestinationExists
    /// install 开发未签名包缺少显式信任（--trust-development）。
    case installTrustRequired
    /// install ZIP 包无效（载荷为固定类别文案，不回显路径）。
    case installArchiveInvalid(String)

    /// 机器可判定类别名（与大小写敏感的 case 名一致）。
    public var category: String {
        switch self {
        case .argumentError: return "argumentError"
        case .unknownCommand: return "unknownCommand"
        case .directoryNotFound: return "directoryNotFound"
        case .notDirectory: return "notDirectory"
        case .missingManifest: return "missingManifest"
        case .invalidManifest: return "invalidManifest"
        case .invalidPath: return "invalidPath"
        case .missingEntrypoint: return "missingEntrypoint"
        case .destinationNotEmpty: return "destinationNotEmpty"
        case .integrityMissing: return "integrityMissing"
        case .integrityInvalid: return "integrityInvalid"
        case .verificationFailed: return "verificationFailed"
        case .ioFailed: return "ioFailed"
        case .installDestinationExists: return "installDestinationExists"
        case .installTrustRequired: return "installTrustRequired"
        case .installArchiveInvalid: return "installArchiveInvalid"
        }
    }

    public var description: String {
        switch self {
        case .argumentError(let detail):
            return "[\(category)] 参数错误：\(detail)"
        case .unknownCommand:
            return "[\(category)] 未知子命令"
        case .directoryNotFound:
            return "[\(category)] 目录不存在"
        case .notDirectory:
            return "[\(category)] 路径不是目录"
        case .missingManifest:
            return "[\(category)] 缺少 manifest.json"
        case .invalidManifest(let detail):
            return "[\(category)] 清单非法：\(detail)"
        case .invalidPath(let detail):
            return "[\(category)] 包路径约束违反：\(detail)"
        case .missingEntrypoint(let relativePath):
            return "[\(category)] 执行入口不存在：\(relativePath)"
        case .destinationNotEmpty:
            return "[\(category)] 输出目录已存在且非空，拒绝覆盖"
        case .integrityMissing:
            return "[\(category)] 缺少 integrity.json"
        case .integrityInvalid(let detail):
            return "[\(category)] 完整性清单非法：\(detail)"
        case .verificationFailed(let detail):
            return "[\(category)] 完整性验证失败：\(detail)"
        case .ioFailed(let detail):
            return "[\(category)] 读写失败：\(detail)"
        case .installDestinationExists:
            return "[\(category)] 安装目标已存在（同 ID 同版本），拒绝重复安装"
        case .installTrustRequired:
            return "[\(category)] 开发未签名包需要显式信任：请添加 --trust-development"
        case .installArchiveInvalid(let detail):
            return "[\(category)] ZIP 包无效：\(detail)"
        }
    }
}

// MARK: - 子命令与模板

/// 模板种类（`new --template` 的取值）。
public enum PackageToolTemplate: String, Sendable, CaseIterable {
    /// Swift 模板：inProcess 模块/入口符号最小桩。
    case swift
    /// 声明式模板：manifest + 工作流定义文件。
    case declarative
    /// Swift 进程模板：process 模式独立 App 骨架（Runner/Contracts/Runtime）。
    case swiftProcess = "swift-process"
    /// TypeScript 模板：extensionHost 模式 Node/ESM 插件骨架。
    case ts
    /// TypeScript WebView 模板：extensionHost + 托管 WebView 前端骨架。
    case tsWebview = "ts-webview"
}

/// 解析后的子命令（参数解析纯函数，全部可由测试直接调用）。
public enum PackageToolCommand: Equatable, Sendable {
    /// 帮助（`--help`/`help`，退出 0）。
    case help
    /// `validate <dir>`。
    case validate(directory: String)
    /// `package <srcDir> <outDir> [--arch <arch>]`。
    case package(sourceDirectory: String, outputDirectory: String, architecture: String?)
    /// `verify <dir>`。
    case verify(directory: String)
    /// `install <packageDir|zip> --data-dir <dir> [--trust-development] [--dev]`
    /// （MECH-9；`--dev` 等价 `--trust-development` 且允许覆盖同版本目录，
    /// 缺省 false 保持既有三参数构造与相等语义向后兼容）。
    case install(package: String, dataDirectory: String, trustDevelopment: Bool, dev: Bool = false)
    /// `mcp [--socket <path>]`（统一 MCP 网关 stdio 代理，缺省默认 socket）。
    case mcp(socketPath: String?)
    /// `new <outDir> --template swift|declarative|swift-process|ts|ts-webview`。
    case create(template: PackageToolTemplate, outputDirectory: String)
    /// `dev <dir>`（T37 开发调试会话：监听变更重载，信号退出）。
    case dev(directory: String)
    /// `test [--mode native|external|all]`（T38 合规测试运行器，缺省 all）。
    case test(mode: ComplianceTestMode)
    /// `compliance-fixture`（隐藏子命令：仅供外部执行器子进程装配）。
    case complianceFixture
}

// MARK: - 结果类型

/// validate 成功结论（仅相对路径摘要）。
public struct PackageToolValidateResult: Sendable, Equatable {
    /// 插件 ID（manifest 声明）。
    public let pluginID: String
    /// 插件版本。
    public let version: String
    /// 执行方式名（inProcess/process/declarative）。
    public let executionMode: String
    /// 声明的执行入口相对路径（排序去重；inProcess 为空）。
    public let entrypointPaths: [String]

    public init(pluginID: String, version: String, executionMode: String, entrypointPaths: [String]) {
        self.pluginID = pluginID
        self.version = version
        self.executionMode = executionMode
        self.entrypointPaths = entrypointPaths
    }
}

/// package 成功结论（不含源/输出绝对路径）。
public struct PackageToolPackageResult: Sendable, Equatable {
    /// 插件 ID。
    public let pluginID: String
    /// 插件版本。
    public let version: String
    /// 声明架构（目标架构参数或注入宿主架构）。
    public let architecture: String
    /// 打包登记的包内相对文件（不含 integrity.json 本体，排序）。
    public let files: [String]
    /// 签名算法标识；未签名时为 nil。
    public let signatureAlgorithm: String?

    public init(pluginID: String, version: String, architecture: String, files: [String], signatureAlgorithm: String?) {
        self.pluginID = pluginID
        self.version = version
        self.architecture = architecture
        self.files = files
        self.signatureAlgorithm = signatureAlgorithm
    }
}

/// install 成功结论（目标为相对数据目录的布局路径，不含绝对路径）。
public struct PackageToolInstallResult: Sendable, Equatable {
    /// 插件 ID。
    public let pluginID: String
    /// 插件版本。
    public let version: String
    /// 安装目标布局相对路径（`packages/<id>/<version>`，相对 --data-dir）。
    public let destinationRelativePath: String
    /// 签名状态文案（与 verify 同口径，如开发模式未签名）。
    public let signatureStatus: String

    public init(pluginID: String, version: String, destinationRelativePath: String, signatureStatus: String) {
        self.pluginID = pluginID
        self.version = version
        self.destinationRelativePath = destinationRelativePath
        self.signatureStatus = signatureStatus
    }
}

/// new 成功结论（生成文件的相对路径清单，排序）。
public struct PackageToolCreateResult: Sendable, Equatable {
    /// 模板种类。
    public let template: PackageToolTemplate
    /// 生成的包内相对文件路径（排序）。
    public let files: [String]

    public init(template: PackageToolTemplate, files: [String]) {
        self.template = template
        self.files = files
    }
}

/// 签名闭包：输入完整性清单的规范被签名字节，返回签名或 nil（未签名）。
/// 真实签名的密码学实现由调用方注入，本工具不内置任何算法实现。
public typealias PackageToolSigner = @Sendable (Data) -> PackagePublisherSignature?

/// 未配置验签的默认验证器：恒拒绝（绝不冒充验签通过）。
/// 签名存在时经注入验证器验签；未注入真实验证器则验证失败并明确诊断。
public struct UnconfiguredPackageSignatureVerifier: PackageSignatureVerifier {
    public init() {}

    public func verifyPackageSignature(
        _ signature: PackagePublisherSignature,
        signedBytes: Data
    ) -> PackageSignatureVerificationResult {
        .invalid(algorithm: signature.algorithm, reason: "未配置签名验证器")
    }
}

// swiftlint:enable force_try
