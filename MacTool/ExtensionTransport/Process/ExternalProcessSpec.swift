//
// ExternalProcessSpec.swift
// MacTool 插件平台 · ExtensionTransport 模块 · Process
//
// 外部插件进程启动规格（docs/plugin-sdk-protocol.md 第 6、7、13 节，T18）：
// - 直接启动：executableURL 与 arguments 直传 Foundation.Process，
//   绝不经 shell（严禁 /bin/sh -c、/bin/zsh -c 或任何命令拼接）；
//   参数含空格与元字符也按字面量传给子进程，不会被 shell 解释；
// - 可选工作目录与最小化受控环境变量：默认不继承宿主全量环境，
//   仅提供 PATH / HOME / TMPDIR 最小集合；
// - stderr 捕获字节上限：默认受 ProtocolQuotas 约束（可配置），
//   供超时/崩溃诊断使用，绝不无界增长。
//

import Foundation
import PluginSDK

/// 外部进程启动规格错误。
public enum ExternalProcessSpecError: Error, Equatable, Sendable, CustomStringConvertible {
    /// executableURL 为空。
    case executableURLMissing
    /// 可执行文件不存在。
    case executableNotFound(String)
    /// 路径存在但不是普通文件（如目录）。
    case executableNotARegularFile(String)
    /// stderr 捕获字节上限必须为正数。
    case stderrLimitNonPositive(Int)
    /// 环境变量键非法（空键）。
    case invalidEnvironmentKey

    public var description: String {
        switch self {
        case .executableURLMissing: return "executableURL 不能为空"
        case .executableNotFound(let path): return "可执行文件不存在：\(path)"
        case .executableNotARegularFile(let path): return "路径不是普通文件：\(path)"
        case .stderrLimitNonPositive(let limit): return "stderr 捕获字节上限必须为正数，实际 \(limit)"
        case .invalidEnvironmentKey: return "环境变量键不能为空"
        }
    }
}

/// 外部进程启动规格：直接启动（不经 shell）的全部输入。
/// 全部字段在构造时校验；arguments 逐条按字面量直传 Foundation.Process，
/// 不做任何 shell 语义解释（$()、反引号、分号等都只是普通字符）。
public struct ExternalProcessSpec: Sendable, Hashable {
    /// 插件可执行文件 URL（直接启动，不经 shell）。
    public let executableURL: URL
    /// argv（不含程序名；每条按字面量传递）。
    public let arguments: [String]
    /// 可选工作目录（缺省继承宿主当前目录）。
    public let workingDirectoryURL: URL?
    /// 受控环境变量（nil 表示使用最小化默认集合）。
    public let environment: [String: String]?
    /// stderr 捕获字节上限（BoundedStderrBuffer；默认 256 KiB）。
    public let stderrLimitBytes: Int

    /// 1.0 默认 stderr 捕获上限（受 ProtocolQuotas 约束）。
    public static let defaultStderrLimitBytes = ProtocolQuotas.maxChunkBytes

    /// 公开构造：校验可执行文件存在且为普通文件、stderr 上限为正数。
    public init(
        executableURL: URL?,
        arguments: [String],
        workingDirectoryURL: URL? = nil,
        environment: [String: String]? = nil,
        stderrLimitBytes: Int = ExternalProcessSpec.defaultStderrLimitBytes
    ) throws {
        guard let executableURL else { throw ExternalProcessSpecError.executableURLMissing }
        let path = executableURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw ExternalProcessSpecError.executableNotFound(path)
        }
        guard !isDirectory.boolValue else {
            throw ExternalProcessSpecError.executableNotARegularFile(path)
        }
        guard stderrLimitBytes >= 1 else {
            throw ExternalProcessSpecError.stderrLimitNonPositive(stderrLimitBytes)
        }
        if let environment {
            for key in environment.keys where key.isEmpty {
                throw ExternalProcessSpecError.invalidEnvironmentKey
            }
        }
        self.executableURL = executableURL
        self.arguments = arguments
        self.workingDirectoryURL = workingDirectoryURL
        self.environment = environment
        self.stderrLimitBytes = stderrLimitBytes
    }

    /// 以路径构造的便捷入口。
    public init(
        executablePath: String,
        arguments: [String],
        workingDirectoryURL: URL? = nil,
        environment: [String: String]? = nil,
        stderrLimitBytes: Int = ExternalProcessSpec.defaultStderrLimitBytes
    ) throws {
        try self.init(
            executableURL: URL(fileURLWithPath: executablePath),
            arguments: arguments,
            workingDirectoryURL: workingDirectoryURL,
            environment: environment,
            stderrLimitBytes: stderrLimitBytes
        )
    }

    /// 再次校验（启动前防御性复核：可执行文件存在且为普通文件、
    /// stderr 上限为正数）。
    public func validate() throws {
        guard executableURL.path.isEmpty == false else {
            throw ExternalProcessSpecError.executableURLMissing
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: executableURL.path, isDirectory: &isDirectory
        ) else {
            throw ExternalProcessSpecError.executableNotFound(executableURL.path)
        }
        guard !isDirectory.boolValue else {
            throw ExternalProcessSpecError.executableNotARegularFile(executableURL.path)
        }
        guard stderrLimitBytes >= 1 else {
            throw ExternalProcessSpecError.stderrLimitNonPositive(stderrLimitBytes)
        }
    }

    /// 最小化受控环境：PATH / HOME / TMPDIR（不继承宿主全量环境，
    /// 也不做任何 shell 包装；此处仅读取环境变量值）。
    public static func makeMinimalEnvironment() -> [String: String] {
        var environment: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"
        ]
        let hostEnvironment = Foundation.ProcessInfo.processInfo.environment
        if let home = hostEnvironment["HOME"] { environment["HOME"] = home }
        if let temporary = hostEnvironment["TMPDIR"] { environment["TMPDIR"] = temporary }
        return environment
    }

    /// 实际传给子进程的环境变量（显式指定优先，缺省为最小集合）。
    public var resolvedEnvironment: [String: String] {
        environment ?? Self.makeMinimalEnvironment()
    }
}
