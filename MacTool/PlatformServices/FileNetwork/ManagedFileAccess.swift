//
// ManagedFileAccess.swift
// MacTool 插件平台 · PlatformServices 模块 · FileNetwork
//
// 受管文件访问（T26）：
// - 按（插件, 账户）注入允许根目录；每次请求先校验相对路径（拒绝绝对路径、
//   `..` 段、空段、控制字符、路径分隔符与 scheme），再对标准化并对符号链接
//   解引用后的 URL 做根目录包含复核，越界一律 permissionDenied；
// - 读写只经可注入后端协议执行；单次操作字节上限可注入（默认
//   ProtocolQuotas.maxChunkBytes），超限 quotaExceeded；越界/超限绝不触达后端；
// - 输出只含规范化相对路径与字节数，不回传根外路径。
//

import Foundation
import PluginSDK

// MARK: - 后端协议

/// 受管文件后端：只接受已完成边界校验的解析后 URL；真实实现由宿主注入，
/// 测试注入记录调用的假后端（不触碰生产数据）。
public protocol FileAccessBackend: Sendable {
    /// 读取文件；后端仍需遵守 maximumBytes 上限。
    func readFile(at resolvedURL: URL, maximumBytes: Int) async throws -> Data

    /// 写入文件；返回实际写入字节数。父目录的创建由后端在已校验
    /// URL 的根内范围内负责。
    func writeFile(_ data: Data, to resolvedURL: URL) async throws -> Int
}

// MARK: - 结果

/// 受管读取结果：内容仅在进程内交给调用方，不会写入能力输出摘要。
public struct ManagedFileRead: Sendable, Hashable {
    /// 读取到的字节。
    public let data: Data
    /// 字节数。
    public let byteCount: Int
    /// 规范化后的相对路径（不含根外路径）。
    public let normalizedRelativePath: String
}

/// 受管写入结果。
public struct ManagedFileWrite: Sendable, Hashable {
    /// 写入字节数。
    public let byteCount: Int
    /// 规范化后的相对路径。
    public let normalizedRelativePath: String
}

// MARK: - 受管访问

/// 受管文件访问器：根目录按（插件, 账户）隔离注入，线程安全。
public final class ManagedFileAccess: @unchecked Sendable {
    /// 单次操作默认字节上限，与协议分块额度对齐。
    public static let defaultMaximumBytesPerOperation = ProtocolQuotas.maxChunkBytes

    /// 当前生效的单次操作字节上限。
    public let maximumBytesPerOperation: Int

    private let backend: any FileAccessBackend
    private let lock = NSLock()
    private var roots: [String: URL] = [:]

    /// 公开构造；注入的上限至少为 1 字节。
    public init(
        backend: any FileAccessBackend,
        maximumBytesPerOperation: Int = ManagedFileAccess.defaultMaximumBytesPerOperation
    ) {
        self.backend = backend
        self.maximumBytesPerOperation = max(1, maximumBytesPerOperation)
    }

    /// 为（插件, 账户）注入允许根目录；重复注入以最后一次为准。
    public func setRoot(_ rootDirectory: URL, for plugin: PluginID, account: PluginAccountID) {
        let key = FileNetworkSupport.scopeKey(plugin: plugin, account: account)
        let canonical = rootDirectory.standardizedFileURL
        lock.lock()
        roots[key] = canonical
        lock.unlock()
    }

    /// 已配置根目录数量（诊断用）。
    public var configuredRootCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return roots.count
    }

    // MARK: 读取

    /// 受管读取；`maximumBytes` 为本次请求上限，不得超过注入上限。
    public func read(
        plugin: PluginID,
        account: PluginAccountID,
        relativePath: String,
        maximumBytes: Int? = nil,
        context: FileNetworkBackendContext? = nil
    ) async throws -> ManagedFileRead {
        try context?.checkCancellation()
        let requested = maximumBytes ?? maximumBytesPerOperation
        guard requested >= 1 else {
            throw FileNetworkSupport.denied("读取字节上限必须为正数")
        }
        guard requested <= maximumBytesPerOperation else {
            throw FileNetworkSupport.quota(
                "读取上限 \(requested) 超过单次操作上限 \(maximumBytesPerOperation)"
            )
        }
        let (resolved, normalized) = try resolve(
            plugin: plugin, account: account, relativePath: relativePath
        )
        try context?.checkCancellation()
        let data = try await backend.readFile(at: resolved, maximumBytes: requested)
        try context?.checkCancellation()
        guard data.count <= requested else {
            throw FileNetworkSupport.quota("读取结果超过本次操作字节上限")
        }
        return ManagedFileRead(
            data: data, byteCount: data.count, normalizedRelativePath: normalized
        )
    }

    // MARK: 写入

    /// 受管写入；写入内容超过单次操作上限时拒绝且不触达后端。
    public func write(
        plugin: PluginID,
        account: PluginAccountID,
        relativePath: String,
        data: Data,
        context: FileNetworkBackendContext? = nil
    ) async throws -> ManagedFileWrite {
        try context?.checkCancellation()
        guard data.count <= maximumBytesPerOperation else {
            throw FileNetworkSupport.quota(
                "写入 \(data.count) 字节超过单次操作上限 \(maximumBytesPerOperation)"
            )
        }
        let (resolved, normalized) = try resolve(
            plugin: plugin, account: account, relativePath: relativePath
        )
        try context?.checkCancellation()
        let written = try await backend.writeFile(data, to: resolved)
        try context?.checkCancellation()
        guard written >= 0, written <= maximumBytesPerOperation else {
            throw FileNetworkSupport.quota("后端报告的写入字节数超出上限")
        }
        return ManagedFileWrite(byteCount: written, normalizedRelativePath: normalized)
    }

    // MARK: 路径解析与边界复核

    /// 校验相对路径并返回（解析后 URL, 规范化相对路径）。
    /// 任何拒绝都发生在后端调用之前。
    private func resolve(
        plugin: PluginID, account: PluginAccountID, relativePath: String
    ) throws -> (URL, String) {
        guard !relativePath.isEmpty else {
            throw FileNetworkSupport.denied("文件路径不能为空")
        }
        guard !relativePath.hasPrefix("/"), !relativePath.hasPrefix("\\"),
            !relativePath.contains("://") else {
            throw FileNetworkSupport.denied("拒绝绝对路径或带 scheme 的路径")
        }

        let segments = relativePath.split(
            separator: "/", omittingEmptySubsequences: false
        ).map(String.init)
        var normalized: [String] = []
        for segment in segments {
            guard !segment.isEmpty else {
                throw FileNetworkSupport.denied("路径含空段")
            }
            guard segment != ".", segment != ".." else {
                throw FileNetworkSupport.denied("路径含越界分量")
            }
            guard !segment.contains("\\") else {
                throw FileNetworkSupport.denied("路径含非法分隔符")
            }
            for scalar in segment.unicodeScalars {
                let value = scalar.value
                if value < 0x20 || value == 0x7F {
                    throw FileNetworkSupport.denied("路径含控制字符")
                }
            }
            normalized.append(segment)
        }

        let key = FileNetworkSupport.scopeKey(plugin: plugin, account: account)
        lock.lock()
        let root = roots[key]
        lock.unlock()
        guard let root else {
            throw FileNetworkSupport.denied("该插件/账户未配置允许根目录")
        }

        var candidate = root
        for segment in normalized {
            candidate = candidate.appendingPathComponent(segment)
        }
        // 对既有路径解引用符号链接；不存在的文件只解析已存在的祖先路径。
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalTarget = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard canonicalTarget == canonicalRoot
            || canonicalTarget.hasPrefix(canonicalRoot + "/") else {
            throw FileNetworkSupport.denied("解析后的路径逃逸允许根目录")
        }
        return (URL(fileURLWithPath: canonicalTarget), normalized.joined(separator: "/"))
    }
}
