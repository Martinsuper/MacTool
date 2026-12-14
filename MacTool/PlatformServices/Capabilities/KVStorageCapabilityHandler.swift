//
// KVStorageCapabilityHandler.swift
// MacTool 插件平台 · PlatformServices 模块 · Capabilities
//
// storage.kv.get / set / delete / list 标准能力后端（design 第 4 节）：
// - 按调用方插件隔离：数据只落在 <dataRoot>/<pluginID>/kv.json，
//   pluginID 只取宿主权威 PlatformCapabilityContext，绝不信任输入自报；
// - 每次操作整体读盘、修改后原子写回（.atomic），并发由实例锁串行化；
// - 配额：单值编码字节 ≤ 256 KiB、单插件总计 ≤ 4 MiB（键字节 + 值编码
//   字节），超限 quotaExceeded 且不落盘。
//

import Foundation
import PluginSDK

/// storage.kv.* 后端：插件隔离的落盘键值存储。
public final class KVStorageCapabilityHandler: PlatformCapabilityHandling, @unchecked Sendable {
    /// 单值字节上限（默认）。
    public static let defaultMaximumValueBytes = 256 * 1024
    /// 单插件总字节上限（默认）。
    public static let defaultMaximumTotalBytes = 4 * 1024 * 1024

    /// 数据根目录（其下按 pluginID 分子目录存放 kv.json）。
    public let dataRoot: URL
    /// 单值字节上限（注入值下限为 1；主要供测试收紧配额验证）。
    public let maximumValueBytes: Int
    /// 总字节上限（注入值下限为 1）。
    public let maximumTotalBytes: Int

    private let lock = NSLock()

    /// 公开构造：注入数据根与可选配额。
    public init(
        dataRoot: URL,
        maximumValueBytes: Int = KVStorageCapabilityHandler.defaultMaximumValueBytes,
        maximumTotalBytes: Int = KVStorageCapabilityHandler.defaultMaximumTotalBytes
    ) {
        self.dataRoot = dataRoot
        self.maximumValueBytes = max(1, maximumValueBytes)
        self.maximumTotalBytes = max(1, maximumTotalBytes)
    }

    /// 生产构造：默认数据根为用户应用支持目录下的 MacTool-Data。
    public convenience init(
        maximumValueBytes: Int = KVStorageCapabilityHandler.defaultMaximumValueBytes,
        maximumTotalBytes: Int = KVStorageCapabilityHandler.defaultMaximumTotalBytes
    ) {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? URL(fileURLWithPath: "/tmp")
        self.init(
            dataRoot: base.appendingPathComponent("MacTool-Data", isDirectory: true),
            maximumValueBytes: maximumValueBytes,
            maximumTotalBytes: maximumTotalBytes
        )
    }

    /// 指定插件的 kv.json 文件 URL（供诊断与测试落盘核验）。
    public func fileURL(for pluginID: PluginID) -> URL {
        dataRoot
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
            .appendingPathComponent("kv.json")
    }

    public func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: PlatformCapabilityContext
    ) async throws -> JSONValue {
        try context.checkCancellation()
        let object = try CapabilityJSONSupport.object(input, capability: capability)
        let pluginID = context.callerPluginID
        switch capability {
        case StandardCapabilityID.storageKVGet:
            let key = try Self.requiredKey(object, capability: capability)
            return try withLock {
                let store = try load(pluginID: pluginID)
                guard let value = store[key] else { return .object(["found": .bool(false)]) }
                return .object(["found": .bool(true), "value": value])
            }
        case StandardCapabilityID.storageKVSet:
            let key = try Self.requiredKey(object, capability: capability)
            let value = try CapabilityJSONSupport.requiredValue(
                "value", in: object, capability: capability
            )
            return try withLock {
                try setValue(key: key, value: value, pluginID: pluginID)
                return .object(["saved": .bool(true)])
            }
        case StandardCapabilityID.storageKVDelete:
            let key = try Self.requiredKey(object, capability: capability)
            return try withLock {
                var store = try load(pluginID: pluginID)
                let existed = store.removeValue(forKey: key) != nil
                if existed { try save(store, pluginID: pluginID) }
                return .object(["deleted": .bool(existed)])
            }
        case StandardCapabilityID.storageKVList:
            let prefix = try CapabilityJSONSupport.optionalString("prefix", in: object) ?? ""
            return try withLock {
                let store = try load(pluginID: pluginID)
                let keys = store.keys.filter { $0.hasPrefix(prefix) }.sorted()
                return .object(["keys": .array(keys.map(JSONValue.string))])
            }
        default:
            throw PluginError.permissionDenied(
                "能力 \(capability.rawValue) 不属于 KV 存储处理范围",
                operationID: context.childOperationID
            )
        }
    }

    /// 在实例锁内执行一次完整的读-改-写周期（文件操作均为同步小 IO）。
    private func withLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func setValue(key: String, value: JSONValue, pluginID: PluginID) throws {
        let valueSize = Self.encodedSize(value)
        guard valueSize <= maximumValueBytes else {
            throw PluginError.quotaExceeded(
                "KV 单值 \(valueSize) 字节超过上限 \(maximumValueBytes)"
            )
        }
        var store = try load(pluginID: pluginID)
        var total = Self.totalSize(of: store)
        if let existing = store[key] {
            total -= Self.entrySize(key: key, value: existing)
        }
        total += Self.entrySize(key: key, value: value)
        guard total <= maximumTotalBytes else {
            throw PluginError.quotaExceeded(
                "KV 总量 \(total) 字节超过上限 \(maximumTotalBytes)"
            )
        }
        store[key] = value
        try save(store, pluginID: pluginID)
    }

    /// 读取插件 KV 全表；文件不存在视为尚未写入（空表），损坏视为 invalidState。
    private func load(pluginID: PluginID) throws -> [String: JSONValue] {
        let url = fileURL(for: pluginID)
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PluginError.invalidState("KV 存储读取失败")
        }
        let parsed: JSONValue
        do {
            // 文件总量上限可达 4 MiB，默认 1 MiB 解码上限不够用，按配额构造边界。
            let bounds = JSONDecodeBounds(
                maxBytes: maximumTotalBytes + 1_048_576,
                maxDepth: 64,
                maxStringLength: 1_048_576,
                maxContainerElements: 600_000
            )
            parsed = try StrictJSON.parse(data, bounds: bounds)
        } catch {
            throw PluginError.invalidState("KV 存储文件损坏")
        }
        guard case .object(let object) = parsed else {
            throw PluginError.invalidState("KV 存储文件损坏")
        }
        return object
    }

    /// 原子写回插件 KV 全表（先建插件目录）。
    private func save(_ store: [String: JSONValue], pluginID: PluginID) throws {
        let directory = fileURL(for: pluginID).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            let data = Data(StrictJSON.encode(.object(store)))
            try data.write(to: fileURL(for: pluginID), options: [.atomic])
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.invalidState("KV 存储写入失败")
        }
    }

    // MARK: - 静态助手

    private static func requiredKey(
        _ object: [String: JSONValue], capability: CapabilityID
    ) throws -> String {
        let key = try CapabilityJSONSupport.requiredString(
            "key", in: object, capability: capability
        )
        guard key.utf8.count <= 1024 else {
            throw PluginError.invalidState("字段 key 超过长度上限")
        }
        return key
    }

    /// 值的编码字节数（单值/总量配额的计量口径）。
    private static func encodedSize(_ value: JSONValue) -> Int {
        StrictJSON.encode(value).count
    }

    private static func entrySize(key: String, value: JSONValue) -> Int {
        key.utf8.count + encodedSize(value)
    }

    private static func totalSize(of store: [String: JSONValue]) -> Int {
        store.reduce(0) { partial, entry in
            partial + entrySize(key: entry.key, value: entry.value)
        }
    }
}
