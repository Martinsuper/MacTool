//
// TemporaryPluginStorage.swift
// MacTool 插件平台 · MacToolPlatformTests · TestKit
//
// 临时插件存储（docs/plugin-development.md 第 10 节：TestKit 注入
// 临时存储；自动测试默认离线，不触碰生产数据）：
// - 根目录固定在 FileManager.default.temporaryDirectory 下的 TestKit
//   专属命名空间内 + UUID 子目录，绝不触碰用户生产数据目录；
// - 路径边界检查：拒绝绝对路径、`..` 与 `.` 分量、空路径，并复核
//   标准化后的路径不逃逸根目录；
// - cleanup() 幂等删除根目录并在 ResourceCounter 上核销
//   openStorages 计数；未清理即销毁会保留计数（泄漏可检出）。
//

import CoreTypes
import Foundation
import PluginSDK

/// 临时插件存储：系统临时目录下的隔离存储。
public final class TemporaryPluginStorage: @unchecked Sendable, CustomStringConvertible {
    /// TestKit 临时存储的顶层命名空间目录名。
    public static let rootNamespace = "MacToolTestKit-TemporaryPluginStorage"

    /// 关联的资源计数器（openStorages 类别）。
    public let counter: ResourceCounter
    /// 隔离存储标识（默认 UUID）。
    public let identifier: String
    /// 存储根目录（临时目录命名空间下的 UUID 子目录）。
    public let rootDirectoryURL: URL

    private let lock = NSLock()
    private var cleanedUpFlag = false

    /// 公开构造：创建根目录并在计数器登记 openStorages。
    /// identifier 仅允许不含路径分隔符与 ".." 的非空字符串。
    public init(counter: ResourceCounter, identifier: String = UUID().uuidString) throws {
        guard !identifier.isEmpty else {
            throw PluginError.invalidState("临时存储标识不能为空")
        }
        guard !identifier.contains("/"), !identifier.contains("\\"),
            !identifier.contains("..") else {
            throw PluginError.invalidState("临时存储标识不能包含路径分隔符或 ..")
        }
        self.counter = counter
        self.identifier = identifier
        self.rootDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(Self.rootNamespace, isDirectory: true)
            .appendingPathComponent(identifier, isDirectory: true)
        try FileManager.default.createDirectory(
            at: rootDirectoryURL, withIntermediateDirectories: true
        )
        counter.acquire(.storage, identifier: identifier)
    }

    /// 是否已清理。
    public var isCleanedUp: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cleanedUpFlag
    }

    public var description: String {
        "TemporaryPluginStorage(\(identifier), "
            + "root: \(rootDirectoryURL.lastPathComponent), cleanedUp: \(isCleanedUp))"
    }

    // MARK: 路径解析

    /// 解析相对路径并执行边界检查；拒绝绝对路径、`..`/`.` 分量与
    /// 空路径，并复核标准化路径不逃逸根目录。
    public func resolvedURL(for relativePath: String) throws -> URL {
        guard !relativePath.isEmpty else {
            throw PluginError.invalidState("相对路径不能为空")
        }
        guard !relativePath.hasPrefix("/") else {
            throw PluginError.invalidState("拒绝绝对路径：\(relativePath)")
        }
        let components = relativePath.split(separator: "/")
        guard !components.isEmpty else {
            throw PluginError.invalidState("相对路径不能为空")
        }
        for component in components where component == ".." || component == "." {
            throw PluginError.invalidState("拒绝越界路径分量：\(relativePath)")
        }
        var url = rootDirectoryURL
        for component in components {
            url = url.appendingPathComponent(String(component))
        }
        let rootPath = rootDirectoryURL.standardizedFileURL.path
        let resolvedPath = url.standardizedFileURL.path
        guard resolvedPath == rootPath || resolvedPath.hasPrefix(rootPath + "/") else {
            throw PluginError.invalidState("路径逃逸临时存储根目录：\(relativePath)")
        }
        return url
    }

    // MARK: 读写

    /// 写入数据（自动创建中间目录；原子写）。
    public func write(_ data: Data, to relativePath: String) throws {
        let url = try resolvedURL(for: relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    /// 读取数据（文件不存在时抛错）。
    public func read(from relativePath: String) throws -> Data {
        let url = try resolvedURL(for: relativePath)
        return try Data(contentsOf: url)
    }

    /// 文件是否存在。
    public func fileExists(at relativePath: String) throws -> Bool {
        FileManager.default.fileExists(atPath: try resolvedURL(for: relativePath).path)
    }

    /// 删除指定相对路径的文件或目录。
    public func removeItem(at relativePath: String) throws {
        try FileManager.default.removeItem(at: try resolvedURL(for: relativePath))
    }

    /// 列出根目录的直接内容（排序）。
    public func listContents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: rootDirectoryURL.path).sorted()
    }

    // MARK: 清理

    /// 幂等清理：删除根目录并核销 openStorages 计数。
    public func cleanup() {
        lock.lock()
        let already = cleanedUpFlag
        cleanedUpFlag = true
        lock.unlock()
        guard !already else { return }
        try? FileManager.default.removeItem(at: rootDirectoryURL)
        counter.release(.storage, identifier: identifier)
    }
}
