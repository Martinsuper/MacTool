//
// ResourceObjectStore.swift
// MacTool 插件平台 · PluginKernel 模块 · Resources/Core
//
// 资源对象存储（docs/plugin-implementation-tasks.md T23；
// docs/plugin-sdk-protocol.md 第 11、13 节）：
// - 不可变数据 vs 可写资源：创建时按预计长度预留配额，顺序追加写入
//   并逐块校验 SHA-256；`seal` 校验总长度与完整摘要后封存为不可变
//   只读数据，已密封资源拒绝再次写入（invalidState）；
// - 内容校验：块摘要逐块比对（相同偏移与相同摘要的重试只确认已写
//   内容，异内容拒绝、不覆盖）；完整摘要以 CryptoKit SHA-256 增量
//   计算，seal 与 verifyContent 复用（CryptoKit 为系统 framework，
//   Scripts/check-module-boundaries.sh 只拦截 Apple UI/内部模块与
//   宿主/未声明平台模块，导入安全）；
// - 配额预留与记账：全局 / 每插件 / 单对象字节上限三层配额；创建或
//   写入前先预留，超额抛 quotaExceeded 且绝不泄露占位；密封时精确
//   返还预留与实际长度的差额，销毁时精确返还配额；
// - 内存工作集：可配置内存阈值与可选溢出目录——超阈值落盘大对象
//   并从工作集扣减；未提供溢出目录而超阈值抛 quotaExceeded；
//   销毁时彻底删除溢出文件。
//
// 存储记录仅在本 actor 内触碰，不跨并发域传递；内核自身绝不使用
// 真实 Task.sleep 或轮询。
//

import CryptoKit
import Foundation
import PluginSDK

// MARK: - 额度与内存策略配置

/// 资源对象存储的额度与内存策略配置（对齐 `ProtocolQuotas` 的分块
/// 额度之上，整体字节额度由内核策略决定，1.0 默认值见 `defaults`）。
public struct ResourceObjectLimits: Sendable, Hashable {
    /// 单对象字节上限（创建预留与 seal 总长度都不得超过）。
    public let maxObjectBytes: Int64
    /// 每插件字节上限（同时活跃预留之和）。
    public let maxPluginBytes: Int64
    /// 全局字节上限（所有插件预留之和）。
    public let maxGlobalBytes: Int64
    /// 内存工作集阈值：未落盘对象字节之和超过该值时溢出落盘；
    /// 0 表示一切写入立即落盘（必须提供溢出目录）。
    public let memoryWorkingSetBytes: Int64

    /// 1.0 默认额度：单对象 64 MiB、每插件 256 MiB、全局 1 GiB、
    /// 内存工作集 8 MiB。
    public static let defaults = ResourceObjectLimits(
        unchecked:
            64 * 1024 * 1024,
            256 * 1024 * 1024,
            1024 * 1024 * 1024,
            8 * 1024 * 1024
    )

    /// 公开构造：字节额度必须为正数；内存工作集可为 0（全部落盘）。
    public init(
        maxObjectBytes: Int64,
        maxPluginBytes: Int64,
        maxGlobalBytes: Int64,
        memoryWorkingSetBytes: Int64
    ) throws {
        guard maxObjectBytes >= 1, maxPluginBytes >= 1, maxGlobalBytes >= 1 else {
            throw ResourceObjectError.invalidState("资源字节额度必须为正数")
        }
        guard memoryWorkingSetBytes >= 0 else {
            throw ResourceObjectError.invalidState("内存工作集阈值不能为负数")
        }
        self.init(
            unchecked: maxObjectBytes, maxPluginBytes,
            maxGlobalBytes, memoryWorkingSetBytes
        )
    }

    /// 已通过校验的内部构造。
    private init(unchecked maxObject: Int64, _ maxPlugin: Int64, _ maxGlobal: Int64, _ workingSet: Int64) {
        self.maxObjectBytes = maxObject
        self.maxPluginBytes = maxPlugin
        self.maxGlobalBytes = maxGlobal
        self.memoryWorkingSetBytes = workingSet
    }
}

// MARK: - 读取切片

/// 读取结果切片：数据、是否到末尾与对象总长度。
public struct ResourceObjectReadSlice: Sendable, Equatable {
    /// 实际读取的数据（可能短于请求长度：被总长度截断）。
    public let data: Data
    /// 是否已到数据末尾（offset + 实际长度 == 总长度）。
    public let isFinal: Bool
    /// 对象已提交总长度。
    public let totalByteLength: Int64
}

// MARK: - 存储实现

/// 资源对象存储 actor：不可变数据与可写资源的字节存储、配额预留、
/// 摘要校验与溢出落盘。线程安全（actor）。
public actor ResourceObjectStore {
    // MARK: 内部存储形态

    /// 对象存储形态：内存缓冲或溢出文件。
    enum StorageBacking {
        case memory(Data)
        case spilled(URL)
    }

    /// 单个资源对象的存储记录：仅在本 actor 内触碰，不跨并发域传递。
    final class ResourceObjectRecord {
        let resourceID: ResourceID
        let ownerPluginID: PluginID
        let purpose: String
        let media: ResourceMediaMetadata
        var backing: StorageBacking
        /// 已提交字节数（内存与溢出形态统一记账）。
        var committedBytes: Int64
        /// 当前配额预留（密封后收敛为实际长度）。
        var reservedBytes: Int64
        var isSealed = false
        /// 最近一块的起始偏移与摘要（同偏移同摘要重试去重）。
        var lastChunkStartOffset: Int64?
        var lastChunkDigest: String?
        /// 完整内容增量摘要（CryptoKit SHA-256）。
        var hasher = SHA256()

        init(
            resourceID: ResourceID,
            ownerPluginID: PluginID,
            purpose: String,
            media: ResourceMediaMetadata,
            expectedByteLength: Int64
        ) {
            self.resourceID = resourceID
            self.ownerPluginID = ownerPluginID
            self.purpose = purpose
            self.media = media
            self.backing = .memory(Data())
            self.committedBytes = 0
            self.reservedBytes = expectedByteLength
        }

        var isSpilled: Bool {
            if case .spilled = backing { return true }
            return false
        }

        var spillFileURL: URL? {
            if case .spilled(let url) = backing { return url }
            return nil
        }

        /// 未落盘部分的内存占用。
        var memoryBytes: Int64 {
            if case .memory(let data) = backing { return Int64(data.count) }
            return 0
        }
    }

    // MARK: 状态

    private var records: [ResourceID: ResourceObjectRecord] = [:]
    private var pluginReservedBytes: [PluginID: Int64] = [:]
    private var globalReservedBytes: Int64 = 0
    /// 未落盘对象占用的内存工作集（字节）。
    private var inMemoryBytes: Int64 = 0

    private let limits: ResourceObjectLimits
    private let spillDirectoryURL: URL?

    /// 公开构造：可注入溢出目录（如 TestKit `TemporaryPluginStorage`
    /// 的根目录子路径）；nil 表示禁止落盘（超工作集即拒绝）。
    public init(limits: ResourceObjectLimits = .defaults, spillDirectoryURL: URL? = nil) {
        self.limits = limits
        self.spillDirectoryURL = spillDirectoryURL
    }

    // MARK: 摘要辅助（T24 复用）

    /// 数据的 SHA-256（64 位小写十六进制）。
    public static func sha256Hex(_ data: Data) -> String {
        hexString(SHA256.hash(data: data))
    }

    private static func hexString(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 创建（配额预留）

    /// 创建可写资源对象：先校验单对象 / 每插件 / 全局三层配额并预留
    /// 预计长度；任何失败都不产生占位（不泄露配额）。
    public func create(
        resourceID: ResourceID,
        ownerPluginID: PluginID,
        purpose: String,
        media: ResourceMediaMetadata,
        expectedByteLength: Int64
    ) throws {
        guard records[resourceID] == nil else {
            throw ResourceObjectError.invalidState("资源对象已存在，拒绝重复创建")
        }
        guard expectedByteLength >= 0 else {
            throw ResourceObjectError.invalidState("预计长度不能为负数")
        }
        guard expectedByteLength <= limits.maxObjectBytes else {
            throw ResourceObjectError.quotaExceeded(
                "单对象预计长度 \(expectedByteLength) 超过单对象上限 "
                    + "\(limits.maxObjectBytes) 字节"
            )
        }
        let pluginUsage = pluginReservedBytes[ownerPluginID] ?? 0
        guard pluginUsage + expectedByteLength <= limits.maxPluginBytes else {
            throw ResourceObjectError.quotaExceeded(
                "插件 \(ownerPluginID.rawValue) 预留 \(pluginUsage) + \(expectedByteLength)"
                    + " 超过每插件上限 \(limits.maxPluginBytes) 字节"
            )
        }
        guard globalReservedBytes + expectedByteLength <= limits.maxGlobalBytes else {
            throw ResourceObjectError.quotaExceeded(
                "全局预留 \(globalReservedBytes) + \(expectedByteLength) 超过全局上限 "
                    + "\(limits.maxGlobalBytes) 字节"
            )
        }
        let record = ResourceObjectRecord(
            resourceID: resourceID,
            ownerPluginID: ownerPluginID,
            purpose: purpose,
            media: media,
            expectedByteLength: expectedByteLength
        )
        records[resourceID] = record
        pluginReservedBytes[ownerPluginID, default: 0] += expectedByteLength
        globalReservedBytes += expectedByteLength
    }

    // MARK: 追加写入

    /// 顺序追加写入一块：偏移必须连续；相同偏移与相同摘要的重试只
    /// 确认已写内容，异内容拒绝且不覆盖；块摘要不匹配拒绝写入；
    /// 超出创建预留抛 quotaExceeded；返回写入后的已提交偏移。
    @discardableResult
    public func append(
        resourceID: ResourceID,
        offset: Int64,
        data: Data,
        chunkSHA256: String
    ) throws -> Int64 {
        guard let record = records[resourceID] else {
            throw ResourceObjectError.resourceExpired("资源对象不存在或已销毁")
        }
        guard !record.isSealed else {
            throw ResourceObjectError.invalidState("已密封资源拒绝再次写入")
        }
        guard !data.isEmpty else {
            throw ResourceObjectError.invalidState("写入块不能为空")
        }
        guard offset >= 0 else {
            throw ResourceObjectError.invalidState("写入偏移不能为负数")
        }
        let digest = Self.sha256Hex(data)
        // 块摘要校验：调用方提供的 SHA-256 必须与本块内容一致；
        // 不匹配拒绝写入（不含糊、不落盘）。
        guard chunkSHA256 == digest else {
            throw ResourceObjectError.invalidState(
                "写入块 SHA-256 摘要与内容不匹配，拒绝写入"
            )
        }
        // 同偏移重试去重：与最近一块起点相同的写入，仅当摘要一致时
        // 确认已写内容；异内容拒绝且绝不覆盖。
        if let lastStart = record.lastChunkStartOffset, lastStart == offset {
            if record.lastChunkDigest == digest {
                return record.committedBytes
            }
            throw ResourceObjectError.invalidState(
                "相同偏移的异内容重写被拒绝（不覆盖已提交内容）"
            )
        }
        guard offset == record.committedBytes else {
            throw ResourceObjectError.invalidState(
                "写入偏移必须连续：预期 \(record.committedBytes)，实际 \(offset)"
            )
        }
        let chunkBytes = Int64(data.count)
        guard record.committedBytes + chunkBytes <= record.reservedBytes else {
            throw ResourceObjectError.quotaExceeded(
                "写入超出创建预留配额：预留 \(record.reservedBytes) 字节，"
                    + "已写 \(record.committedBytes) + 本块 \(chunkBytes) 字节"
            )
        }
        try ensureMemoryBudget(record: record, incomingBytes: chunkBytes)
        try writeChunk(record: record, data: data)
        record.hasher.update(data: data)
        record.committedBytes += chunkBytes
        record.lastChunkStartOffset = offset
        record.lastChunkDigest = digest
        return record.committedBytes
    }

    // MARK: 读取

    /// 有界读取：偏移不得越过已提交末尾；返回被总长度截断的切片。
    public func read(
        resourceID: ResourceID, offset: Int64, maxLength: Int64
    ) throws -> ResourceObjectReadSlice {
        guard let record = records[resourceID] else {
            throw ResourceObjectError.resourceExpired("资源对象不存在或已销毁")
        }
        guard offset >= 0, maxLength >= 0 else {
            throw ResourceObjectError.invalidState("读取偏移与长度不能为负数")
        }
        guard offset <= record.committedBytes else {
            throw ResourceObjectError.invalidState(
                "读取偏移 \(offset) 超出数据末尾 \(record.committedBytes)"
            )
        }
        let remaining = record.committedBytes - offset
        let take = min(maxLength, remaining)
        let data: Data
        switch record.backing {
        case .memory(let buffered):
            let lower = Int(offset)
            let upper = lower + Int(take)
            data = buffered.subdata(in: lower..<upper)
        case .spilled(let url):
            if take > 0 {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                try handle.seek(toFileOffset: UInt64(offset))
                data = handle.readData(ofLength: Int(take))
            } else {
                data = Data()
            }
        }
        return ResourceObjectReadSlice(
            data: data,
            isFinal: offset + take >= record.committedBytes,
            totalByteLength: record.committedBytes
        )
    }

    // MARK: 密封

    /// 密封：校验总长度与完整 SHA-256（增量摘要），产出不可变只读
    /// 数据；同时把配额预留精确收敛为实际长度。已密封资源拒绝再次
    /// seal；摘要不匹配（内容被篡改或摘要错误）拒绝密封。
    public func seal(
        resourceID: ResourceID, totalByteLength: Int64, sha256: String
    ) throws -> (byteLength: Int64, sha256: String) {
        guard let record = records[resourceID] else {
            throw ResourceObjectError.resourceExpired("资源对象不存在或已销毁")
        }
        guard !record.isSealed else {
            throw ResourceObjectError.invalidState("资源已密封，拒绝再次 seal")
        }
        guard totalByteLength == record.committedBytes else {
            throw ResourceObjectError.invalidState(
                "seal 总长度与已写内容不一致：声明 \(totalByteLength)，"
                    + "实际 \(record.committedBytes)"
            )
        }
        var hasher = record.hasher
        let hex = Self.hexString(hasher.finalize())
        record.hasher = hasher
        guard hex == sha256 else {
            throw ResourceObjectError.invalidState(
                "seal SHA-256 摘要不匹配（内容被篡改或摘要错误），拒绝密封"
            )
        }
        let delta = record.reservedBytes - record.committedBytes
        if delta > 0 {
            pluginReservedBytes[record.ownerPluginID, default: 0] -= delta
            globalReservedBytes -= delta
            record.reservedBytes = record.committedBytes
        }
        record.isSealed = true
        record.lastChunkStartOffset = nil
        record.lastChunkDigest = nil
        return (record.committedBytes, hex)
    }

    // MARK: 销毁

    /// 销毁对象：精确返还配额并彻底删除溢出文件；对象不存在时返回
    /// false（幂等）。
    @discardableResult
    public func destroy(resourceID: ResourceID) -> Bool {
        guard let record = records.removeValue(forKey: resourceID) else {
            return false
        }
        if case .spilled(let url) = record.backing {
            try? FileManager.default.removeItem(at: url)
        }
        inMemoryBytes -= record.memoryBytes
        pluginReservedBytes[record.ownerPluginID, default: 0] -= record.reservedBytes
        if (pluginReservedBytes[record.ownerPluginID] ?? 0) <= 0 {
            pluginReservedBytes.removeValue(forKey: record.ownerPluginID)
        }
        globalReservedBytes -= record.reservedBytes
        return true
    }

    // MARK: 诊断与 T24 校验辅助

    /// 对象诊断快照；对象不存在返回 nil。
    public func snapshot(resourceID: ResourceID) -> ResourceObjectSnapshot? {
        guard let record = records[resourceID] else { return nil }
        return ResourceObjectSnapshot(
            resourceID: record.resourceID,
            ownerPluginID: record.ownerPluginID,
            purpose: record.purpose,
            isSealed: record.isSealed,
            byteLength: record.committedBytes,
            reservedBytes: record.reservedBytes,
            isSpilled: record.isSpilled,
            spillFileURL: record.spillFileURL
        )
    }

    /// 读取完整内容（小对象辅助；T24 校验与测试复用，大对象请走
    /// 有界分块读取）。
    public func readFullContent(resourceID: ResourceID) throws -> Data {
        guard let record = records[resourceID] else {
            throw ResourceObjectError.resourceExpired("资源对象不存在或已销毁")
        }
        switch record.backing {
        case .memory(let buffered):
            return buffered
        case .spilled(let url):
            do {
                return try Data(contentsOf: url)
            } catch {
                throw ResourceObjectError.invalidState("溢出文件读取失败")
            }
        }
    }

    /// 每插件预留字节（配额记账诊断）。
    public func usageBytes(pluginID: PluginID) -> Int64 {
        pluginReservedBytes[pluginID] ?? 0
    }

    /// 全局预留字节。
    public func globalUsageBytes() -> Int64 {
        globalReservedBytes
    }

    /// 当前内存工作集（未落盘对象字节之和）。
    public func inMemoryWorkingSetBytes() -> Int64 {
        inMemoryBytes
    }

    // MARK: 内部实现（内存工作集与落盘）

    /// 内存工作集预算：未落盘总量加本块超过阈值时溢出落盘当前对象；
    /// 未提供溢出目录时拒绝（quotaExceeded）。
    private func ensureMemoryBudget(record: ResourceObjectRecord, incomingBytes: Int64) throws {
        guard case .memory = record.backing else { return }
        guard inMemoryBytes + incomingBytes > limits.memoryWorkingSetBytes else {
            return
        }
        guard let spillDirectoryURL else {
            throw ResourceObjectError.quotaExceeded(
                "内存工作集超限（阈值 \(limits.memoryWorkingSetBytes) 字节）"
                    + "且未提供溢出目录"
            )
        }
        try spill(record: record, spillDirectoryURL: spillDirectoryURL)
    }

    /// 把对象当前内存缓冲落盘并从工作集扣减（幂等：已落盘不处理）。
    private func spill(record: ResourceObjectRecord, spillDirectoryURL: URL) throws {
        guard case .memory(let buffered) = record.backing else { return }
        do {
            try FileManager.default.createDirectory(
                at: spillDirectoryURL, withIntermediateDirectories: true
            )
            let url = spillDirectoryURL
                .appendingPathComponent("\(record.resourceID.rawValue).spill")
            try buffered.write(to: url, options: .atomic)
            record.backing = .spilled(url)
            inMemoryBytes -= Int64(buffered.count)
        } catch {
            throw ResourceObjectError.invalidState("大对象落盘失败")
        }
    }

    /// 把一块追加到当前存储形态（内存缓冲或溢出文件）。
    private func writeChunk(record: ResourceObjectRecord, data: Data) throws {
        switch record.backing {
        case .memory(let buffered):
            var updated = buffered
            updated.append(data)
            record.backing = .memory(updated)
            inMemoryBytes += Int64(data.count)
        case .spilled(let url):
            do {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                throw ResourceObjectError.invalidState("溢出文件追加写入失败")
            }
        }
    }
}
