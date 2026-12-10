//
// PluginManagementBackend.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 插件管理数据存储后端（T31）：
// - 后端只负责原始字节的读取与原子写入，不理解记录语义；
//   序列化（StrictJSON）与模式版本校验由 PluginManagementStore 承担；
// - 文件实现沿 PluginSettingsStore 先例：目录由调用方注入，
//   Data.write(.atomic) 原子落盘，目录不存在时在首次写入创建；
// - 后端读写失败原样透传（不包装、不改写），存储层保证失败时
//   内存快照与已损坏状态保持不变。
//

import Foundation
import PluginSDK

/// 插件管理数据存储后端：读取/原子写入整份管理数据的原始字节。
public protocol PluginManagementBackend: Sendable {
    /// 读取当前原始字节；从未写入（无数据）时返回 nil。
    func readManagementData() throws -> Data?

    /// 原子写入整份原始字节（覆盖旧字节须是单次原子替换）。
    func writeManagementData(_ data: Data) throws
}

/// 内存后端：整份字节保存在内存中（测试与无持久化场景）。
public final class InMemoryPluginManagementBackend: PluginManagementBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?

    /// 以可选初始字节构造（便于注入损坏数据做诊断测试）。
    public init(initialData: Data? = nil) {
        storedData = initialData
    }

    public func readManagementData() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedData
    }

    public func writeManagementData(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        storedData = data
    }
}

/// 文件后端：字节落盘到注入目录下的固定文件（原子写）。
public final class FilePluginManagementBackend: PluginManagementBackend, @unchecked Sendable {
    /// 管理数据文件名（固定，避免调用方拼接任意路径）。
    public static let fileName = "plugin-management.json"

    /// 调用方注入的目录（由宿主装配时给出，如 Application Support 下的
    /// platform 目录；测试注入临时存储根目录）。
    public let directory: URL

    /// 数据文件完整 URL。
    public var fileURL: URL {
        directory.appendingPathComponent(Self.fileName)
    }

    /// 公开构造：仅接受目录，文件名固定。
    public init(directory: URL) {
        self.directory = directory
    }

    public func readManagementData() throws -> Data? {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
    }

    public func writeManagementData(_ data: Data) throws {
        let url = fileURL
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: [.atomic])
    }
}
