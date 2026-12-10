//
// PackageIntegrityTypes.swift
// MacTool 插件平台 · PluginKernel 模块 · Packages
//
// 包完整性与发布者验证的值类型（docs/plugin-implementation-tasks.md T30；
// docs/plugin-architecture.md 第 10 节；docs/plugin-sdk-protocol.md
// 第 11、12 节的摘要与错误模型）：
// - PackageFileEntry：包内单个文件/符号链接条目（包根相对路径、字节数、
//   SHA-256 hex、普通文件/符号链接种类、链接目标）；
// - PackageIntegrityManifest：完整性清单（插件 ID、包版本、声明架构集合、
//   文件条目、发布者签名及其算法标识）；
// - PackageVerificationMode / PackageSignatureStatus /
//   PackageVerificationReport：开发/发布模式、签名状态与验证报告，
//   “开发模式未签名”与“已验证签名”严格区分，绝不混淆；
// - PackageSignatureVerificationResult：签名验证器返回的结构化通过/失败；
// - PackageEnumeratedEntry：文件系统后端枚举出的实际条目。
//
// 摘要口径（与 PackageIntegrityVerifier 的重算口径一致）：
// - 普通文件：字节数 = 文件内容字节数，SHA-256 作用于文件内容字节；
// - 符号链接：字节数 = 链接目标字符串的 UTF-8 字节数，SHA-256 作用于
//   链接目标字符串的 UTF-8 字节（不跟随链接读取目标内容；链接目标是否
//   逃逸包根由验证器的符号链接检查裁决）。
// 全部类型为 Sendable 值类型；构造器不做校验（非法条目须能被构造出来
// 交给验证器拒绝），完整性与约束检查集中在 PackageIntegrityVerifier。
//

import Foundation
import PluginSDK

// MARK: - 包内条目种类

/// 包内条目种类：普通文件或符号链接。
public enum PackageFileKind: String, Sendable, Hashable, Equatable, CaseIterable {
    /// 普通文件。
    case regularFile
    /// 符号链接。
    case symbolicLink
}

/// 完整性清单中的单个包文件条目。
public struct PackageFileEntry: Sendable, Hashable, Equatable {
    /// 包根相对路径（如 `bin/macos-arm64/text-tools`）。
    public let relativePath: String
    /// 字节数：普通文件为内容字节数；符号链接为链接目标的 UTF-8 字节数。
    public let byteCount: Int64
    /// SHA-256 十六进制摘要（64 位十六进制字符，比较时不区分大小写）。
    public let sha256Hex: String
    /// 条目种类。
    public let kind: PackageFileKind
    /// 链接目标原文（仅符号链接非 nil；普通文件必须为 nil）。
    public let linkTarget: String?

    /// 公开构造（不校验，结构与约束检查由验证器承担）。
    public init(
        relativePath: String,
        byteCount: Int64,
        sha256Hex: String,
        kind: PackageFileKind,
        linkTarget: String? = nil
    ) {
        self.relativePath = relativePath
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
        self.kind = kind
        self.linkTarget = linkTarget
    }

    /// 由普通文件内容构造条目（复用 `ResourceObjectStore.sha256Hex`）。
    public static func regularFile(relativePath: String, contents: Data) -> Self {
        Self(
            relativePath: relativePath,
            byteCount: Int64(contents.count),
            sha256Hex: ResourceObjectStore.sha256Hex(contents),
            kind: .regularFile,
            linkTarget: nil
        )
    }

    /// 由符号链接目标构造条目：摘要作用于目标字符串的 UTF-8 字节，
    /// 与真实文件系统枚举的 lstat 口径一致（不跟随链接）。
    public static func symbolicLink(relativePath: String, linkTarget: String) -> Self {
        let targetBytes = Data(linkTarget.utf8)
        return Self(
            relativePath: relativePath,
            byteCount: Int64(targetBytes.count),
            sha256Hex: ResourceObjectStore.sha256Hex(targetBytes),
            kind: .symbolicLink,
            linkTarget: linkTarget
        )
    }
}

// MARK: - 发布者签名

/// 发布者签名：算法标识与不透明签名字节。签名字节不进入错误与报告，
/// 诊断只记录算法标识；真实密码学验签由注入的验证器实现，本波次不
/// 实现具体签名算法。
public struct PackagePublisherSignature: Sendable, Hashable, Equatable {
    /// 签名算法标识（如发布者选定的算法名，非空）。
    public let algorithm: String
    /// 不透明签名字节（由对应算法的验证器解释）。
    public let signature: Data

    /// 公开构造。
    public init(algorithm: String, signature: Data) {
        self.algorithm = algorithm
        self.signature = signature
    }
}

/// 签名验证结果：通过/失败的结构化裁决；`reason` 仅承载验证器给出的
/// 简短原因，绝不包含被签名文件正文。
public struct PackageSignatureVerificationResult: Sendable, Hashable, Equatable {
    /// 是否验签通过。
    public let isValid: Bool
    /// 验证器确认的算法标识（失败时可为 nil 或声明算法）。
    public let algorithm: String?
    /// 失败原因（通过时通常为 nil）。
    public let reason: String?

    /// 公开构造。
    public init(isValid: Bool, algorithm: String? = nil, reason: String? = nil) {
        self.isValid = isValid
        self.algorithm = algorithm
        self.reason = reason
    }

    /// 验签通过。
    public static func valid(algorithm: String) -> Self {
        Self(isValid: true, algorithm: algorithm, reason: nil)
    }

    /// 验签失败。
    public static func invalid(algorithm: String? = nil, reason: String) -> Self {
        Self(isValid: false, algorithm: algorithm, reason: reason)
    }
}

// MARK: - 完整性清单

/// 包完整性清单：声明插件身份、包版本、架构集合、全部包文件条目与
/// 发布者签名。清单之外的文件、清单内缺失的文件都会在激活前被拒绝。
public struct PackageIntegrityManifest: Sendable, Hashable, Equatable {
    /// 插件稳定命名空间 ID（须与 `PluginManifest.id` 一致）。
    public let pluginID: PluginID
    /// 包版本（须与 `PluginManifest.version` 一致）。
    public let packageVersion: SemanticVersion
    /// 声明支持的架构标识集合（字符串，如 `macos-arm64`；与注入的宿主
    /// 架构做精确字符串包含判定）。
    public let declaredArchitectures: [String]
    /// 包文件条目（清单顺序任意，验证与摘要均按相对路径排序确定化）。
    public let files: [PackageFileEntry]
    /// 发布者签名；nil 表示未签名（发布模式拒绝，开发模式标记通过）。
    public let publisherSignature: PackagePublisherSignature?

    /// 公开构造（不校验，结构与约束检查由验证器承担）。
    public init(
        pluginID: PluginID,
        packageVersion: SemanticVersion,
        declaredArchitectures: [String],
        files: [PackageFileEntry],
        publisherSignature: PackagePublisherSignature? = nil
    ) {
        self.pluginID = pluginID
        self.packageVersion = packageVersion
        self.declaredArchitectures = declaredArchitectures
        self.files = files
        self.publisherSignature = publisherSignature
    }

    /// 被签名规范字节：长度前缀逐字段编码，字段序与文件序确定化，
    /// 不含签名本身。格式（每字段为 `<字节数>:<字节>\n`）：
    /// 域分隔行、插件 ID、包版本、声明架构（排序后逗号连接）、随后按
    /// 相对路径排序的每条文件依次为相对路径、字节数、SHA-256 小写 hex、
    /// 种类原始值、链接目标（普通文件为空串）。
    public var canonicalSignedBytes: Data {
        var data = Data("mactool-package-integrity-v1\n".utf8)
        func appendField(_ value: String) {
            let bytes = Data(value.utf8)
            data.append(Data("\(bytes.count):".utf8))
            data.append(bytes)
            data.append(Data("\n".utf8))
        }
        appendField(pluginID.rawValue)
        appendField(packageVersion.description)
        appendField(declaredArchitectures.sorted().joined(separator: ","))
        for entry in files.sorted(by: { $0.relativePath < $1.relativePath }) {
            appendField(entry.relativePath)
            appendField(String(entry.byteCount))
            appendField(entry.sha256Hex.lowercased())
            appendField(entry.kind.rawValue)
            appendField(entry.linkTarget ?? "")
        }
        return data
    }
}

// MARK: - 验证模式、签名状态与报告

/// 验证模式：开发模式允许未签名（但报告明确标记），发布模式签名
/// 缺失或验证失败一律拒绝。
public enum PackageVerificationMode: String, Sendable, Hashable, Equatable, CaseIterable {
    /// 开发模式。
    case development
    /// 发布模式。
    case release
}

/// 签名状态：已验证签名与开发模式未签名严格区分，
/// 未签名状态绝不冒充已验证签名。
public enum PackageSignatureStatus: Sendable, Hashable, Equatable {
    /// 已验证签名（附发布者声明并经验证器确认的算法标识）。
    case verified(algorithm: String)
    /// 开发模式未签名（无签名但完整性通过，报告中明确标记）。
    case unsignedDevelopment

    /// 是否为已验证签名。
    public var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }

    /// 是否为开发模式未签名状态。
    public var isUnsignedDevelopment: Bool {
        if case .unsignedDevelopment = self { return true }
        return false
    }

    /// 人类可读状态（不含签名字节与任何文件正文）。
    public var displayName: String {
        switch self {
        case .verified(let algorithm): return "已验证签名（\(algorithm)）"
        case .unsignedDevelopment: return "开发模式未签名"
        }
    }
}

/// 验证通过报告：成功时返回完整字段；任一检查失败均以 `PluginError`
/// 拒绝，不产生报告。报告不携带文件正文与签名字节。
public struct PackageVerificationReport: Sendable, Hashable, Equatable, CustomStringConvertible {
    /// 插件 ID。
    public let pluginID: PluginID
    /// 包版本。
    public let packageVersion: SemanticVersion
    /// 清单文件条目数（含符号链接条目）。
    public let fileCount: Int
    /// 总字节数：清单条目字节数之和（符号链接按其目标字符串字节数计）。
    public let totalByteCount: Int64
    /// 本次验证模式。
    public let mode: PackageVerificationMode
    /// 签名状态（已验证签名 / 开发模式未签名，二者不混淆）。
    public let signatureStatus: PackageSignatureStatus
    /// 注入的宿主架构标识（判定用精确字符串）。
    public let hostArchitecture: String
    /// 完整性清单声明的架构集合。
    public let declaredArchitectures: [String]

    /// 公开构造。
    public init(
        pluginID: PluginID,
        packageVersion: SemanticVersion,
        fileCount: Int,
        totalByteCount: Int64,
        mode: PackageVerificationMode,
        signatureStatus: PackageSignatureStatus,
        hostArchitecture: String,
        declaredArchitectures: [String]
    ) {
        self.pluginID = pluginID
        self.packageVersion = packageVersion
        self.fileCount = fileCount
        self.totalByteCount = totalByteCount
        self.mode = mode
        self.signatureStatus = signatureStatus
        self.hostArchitecture = hostArchitecture
        self.declaredArchitectures = declaredArchitectures
    }

    public var description: String {
        "PackageVerification(\(pluginID.rawValue)@\(packageVersion.description), "
            + "files: \(fileCount), bytes: \(totalByteCount), mode: \(mode.rawValue), "
            + "signature: \(signatureStatus.displayName), host: \(hostArchitecture))"
    }
}

// MARK: - 文件系统后端枚举条目

/// 文件系统后端枚举出的实际包条目：相对路径、字节数、种类与符号
/// 链接目标（普通文件为 nil）。摘要不在此计算，由验证器重算比对。
public struct PackageEnumeratedEntry: Sendable, Hashable, Equatable {
    /// 包根相对路径。
    public let relativePath: String
    /// 字节数：普通文件为内容字节数；符号链接为链接目标的 UTF-8 字节数。
    public let byteCount: Int64
    /// 条目种类。
    public let kind: PackageFileKind
    /// 符号链接目标原文（仅符号链接非 nil，相对或绝对均原样返回）。
    public let linkTarget: String?

    /// 公开构造。
    public init(
        relativePath: String,
        byteCount: Int64,
        kind: PackageFileKind,
        linkTarget: String? = nil
    ) {
        self.relativePath = relativePath
        self.byteCount = byteCount
        self.kind = kind
        self.linkTarget = linkTarget
    }
}
