//
// ChunkedResourceClient.swift
// MacTool 插件平台 · PluginKernel 模块 · Resources/Chunked
//
// 分块资源通信的客户端（docs/plugin-implementation-tasks.md T24；
// docs/plugin-sdk-protocol.md 第 11 节）：
// - 分片上传：create → 按块顺序 write（逐块 SHA-256）→ seal（总长度
//   与整对象摘要）；任一步失败都释放租约，不遗留占用；
// - 分片下载：按 4 路上限滑动窗口并发 read，每块校验长度、摘要与
//   结束标志，按偏移从 0 顺序重组；窗口内最多缓存 4 块，内存工作集
//   有界（大对象本体由 T23 溢出目录落盘）；
// - 全部操作使用 SDK `ResourceAccess` 契约与冻结 DTO 值类型；取消由
//   操作上下文 `checkCancellation()` 主动检查，不使用真实 Task.sleep。
//

import Foundation
import PluginSDK

// MARK: - 配置

/// 分块客户端配置：协商后的单块字节数与读取并发窗口。
public struct ChunkedResourceClientConfiguration: Sendable, Hashable {
    /// 单块字节数（1...`ProtocolQuotas.maxChunkBytes`）。
    public let chunkBytes: Int
    /// 读取并发窗口（1...`ProtocolQuotas.maxResourceReadsInFlight`）。
    public let maxConcurrentReads: Int

    /// 1.0 默认配置：256 KiB 块、4 路并发读取。
    public static let defaults = ChunkedResourceClientConfiguration(
        unchecked: ProtocolQuotas.maxChunkBytes,
        ProtocolQuotas.maxResourceReadsInFlight
    )

    /// 公开构造：窗口只能收紧、不能放大。
    public init(
        chunkBytes: Int = ProtocolQuotas.maxChunkBytes,
        maxConcurrentReads: Int = ProtocolQuotas.maxResourceReadsInFlight
    ) throws {
        guard chunkBytes >= 1, chunkBytes <= ProtocolQuotas.maxChunkBytes else {
            throw PluginError.quotaExceeded(
                "单块字节数 \(chunkBytes) 必须落在 1...\(ProtocolQuotas.maxChunkBytes) 内"
            )
        }
        guard maxConcurrentReads >= 1,
            maxConcurrentReads <= ProtocolQuotas.maxResourceReadsInFlight
        else {
            throw PluginError.quotaExceeded(
                "读取并发窗口 \(maxConcurrentReads) 必须落在 1..."
                    + "\(ProtocolQuotas.maxResourceReadsInFlight) 内"
            )
        }
        self.init(unchecked: chunkBytes, maxConcurrentReads)
    }

    private init(unchecked chunkBytes: Int, _ maxConcurrentReads: Int) {
        self.chunkBytes = chunkBytes
        self.maxConcurrentReads = maxConcurrentReads
    }
}

// MARK: - 下载接收器

/// 下载重组接收器：客户端按偏移从 0 递增顺序交付块。
public protocol ChunkedDownloadSink: Sendable {
    /// 写入一块（`offset` 必须等于已写入字节数）。
    func write(_ data: Data, atOffset offset: Int64) throws
}

/// 内存接收器：按序追加，供小对象与测试使用。
public final class ChunkedDataSink: ChunkedDownloadSink, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    /// 公开构造。
    public init() {}

    /// 已写入字节数。
    public var byteLength: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return Int64(buffer.count)
    }

    /// 已重组内容（快照）。
    public var content: Data {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    public func write(_ data: Data, atOffset offset: Int64) throws {
        lock.lock()
        defer { lock.unlock() }
        guard offset == Int64(buffer.count) else {
            throw ChunkedResourceError.sinkOutOfOrder(
                expected: Int64(buffer.count), actual: offset
            )
        }
        buffer.append(data)
    }
}

// MARK: - 上传结果

/// 分片上传结果：密封后的不可变资源摘要。
public struct ChunkedUploadOutcome: Sendable, Hashable {
    /// 数据对象标识。
    public let resourceID: ResourceID
    /// 密封前的可写租约标识（调用方仍需释放）。
    public let leaseID: LeaseID
    /// 总字节数。
    public let byteLength: Int64
    /// 整对象 SHA-256（64 位小写十六进制）。
    public let sha256: String

    /// 公开构造。
    public init(
        resourceID: ResourceID, leaseID: LeaseID,
        byteLength: Int64, sha256: String
    ) {
        self.resourceID = resourceID
        self.leaseID = leaseID
        self.byteLength = byteLength
        self.sha256 = sha256
    }
}

// MARK: - 客户端

/// 分块资源客户端：分片上传与滑动窗口下载重组。
/// 无可变状态（配置为常量），Sendable。
public final class ChunkedResourceClient: Sendable {
    private let access: any ResourceAccess
    private let configuration: ChunkedResourceClientConfiguration

    /// 公开构造：`access` 应为宿主按插件身份构造的绑定访问（如
    /// T23 `ScopedResourceAccess`）。
    public init(
        access: any ResourceAccess,
        configuration: ChunkedResourceClientConfiguration = .defaults
    ) {
        self.access = access
        self.configuration = configuration
    }

    // MARK: 上传

    /// 分片上传：create → 顺序 write → seal。
    /// 失败时尽力释放租约；成功时租约被密封为只读，调用方仍应释放。
    public func upload(
        _ content: Data,
        purpose: String,
        media: ResourceMediaMetadata,
        operation: any OperationContext
    ) async throws -> ChunkedUploadOutcome {
        try operation.checkCancellation()
        let lease = try await access.create(
            ResourceCreateRequest(
                purpose: purpose,
                media: media,
                expectedByteLength: Int64(content.count)
            ),
            operation: operation
        )
        do {
            var offset = 0
            while offset < content.count {
                try operation.checkCancellation()
                let upperBound = Swift.min(offset + configuration.chunkBytes, content.count)
                let chunk = content.subdata(in: offset..<upperBound)
                let confirmation = try await access.write(
                    ResourceWriteRequest(
                        resourceID: lease.resourceID,
                        leaseID: lease.leaseID,
                        offset: Int64(offset),
                        data: chunk,
                        sha256: ResourceObjectStore.sha256Hex(chunk)
                    ),
                    operation: operation
                )
                guard confirmation.committedOffset == Int64(upperBound) else {
                    throw ChunkedResourceError.unexpectedCommittedOffset(
                        expected: Int64(upperBound),
                        actual: confirmation.committedOffset,
                        operationID: operation.identity.operationID
                    )
                }
                offset = upperBound
            }
            let sealed = try await access.seal(
                ResourceSealRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    totalByteLength: Int64(content.count),
                    sha256: ResourceObjectStore.sha256Hex(content)
                ),
                operation: operation
            )
            return ChunkedUploadOutcome(
                resourceID: sealed.resourceID,
                leaseID: lease.leaseID,
                byteLength: sealed.byteLength,
                sha256: sealed.sha256
            )
        } catch {
            _ = try? await access.release(
                ResourceReleaseRequest(
                    resourceID: lease.resourceID, leaseID: lease.leaseID
                ),
                operation: operation
            )
            throw error
        }
    }

    // MARK: 下载

    /// 分片下载并重组到接收器：按 `maxConcurrentReads` 滑动窗口并发读取，
    /// 窗口内最多缓存 4 块；每块校验长度、摘要与结束标志，按偏移从 0
    /// 顺序写入；返回总字节数。
    @discardableResult
    public func download(
        resourceID: ResourceID,
        leaseID: LeaseID,
        byteLength: Int64,
        into sink: any ChunkedDownloadSink,
        operation: any OperationContext
    ) async throws -> Int64 {
        guard byteLength >= 0 else {
            throw PluginError.invalidState("下载总长度不能为负数")
        }
        guard byteLength > 0 else { return 0 }
        let chunkSize = Int64(configuration.chunkBytes)
        let totalChunks = (byteLength + chunkSize - 1) / chunkSize
        try await withThrowingTaskGroup(
            of: (index: Int, data: Data).self
        ) { group in
            var nextToSubmit = 0
            var nextToEmit = 0
            var pending: [Int: Data] = [:]
            while nextToEmit < totalChunks {
                try operation.checkCancellation()
                while nextToSubmit < totalChunks,
                    nextToSubmit - nextToEmit < configuration.maxConcurrentReads {
                    let index = nextToSubmit
                    let offset = Int64(index) * chunkSize
                    let length = Swift.min(chunkSize, byteLength - offset)
                    let isFinalChunk = index == totalChunks - 1
                    group.addTask {
                        let data = try await self.readChunk(
                            resourceID: resourceID,
                            leaseID: leaseID,
                            offset: offset,
                            length: length,
                            expectsFinal: isFinalChunk,
                            operation: operation
                        )
                        return (index, data)
                    }
                    nextToSubmit += 1
                }
                guard let completed = try await group.next() else { break }
                pending[completed.index] = completed.data
                while let data = pending.removeValue(forKey: nextToEmit) {
                    try sink.write(
                        data, atOffset: Int64(nextToEmit) * chunkSize
                    )
                    nextToEmit += 1
                }
            }
        }
        return byteLength
    }

    /// 分片下载并返回完整内容（测试与小对象便捷入口）。
    public func downloadAll(
        resourceID: ResourceID,
        leaseID: LeaseID,
        byteLength: Int64,
        operation: any OperationContext
    ) async throws -> Data {
        let sink = ChunkedDataSink()
        try await download(
            resourceID: resourceID,
            leaseID: leaseID,
            byteLength: byteLength,
            into: sink,
            operation: operation
        )
        return sink.content
    }

    // MARK: 内部实现

    /// 读取单块并校验长度、摘要与结束标志。
    private func readChunk(
        resourceID: ResourceID,
        leaseID: LeaseID,
        offset: Int64,
        length: Int64,
        expectsFinal: Bool,
        operation: any OperationContext
    ) async throws -> Data {
        let chunk = try await access.read(
            ResourceReadRequest(
                resourceID: resourceID,
                leaseID: leaseID,
                offset: offset,
                length: length
            ),
            operation: operation
        )
        let actualLength = Int64(chunk.data.count)
        guard actualLength == length else {
            throw ChunkedResourceError.downloadChunkLengthMismatch(
                offset: offset, expected: length, actual: actualLength
            )
        }
        guard chunk.isFinal == expectsFinal else {
            throw ChunkedResourceError.downloadFinalFlagMismatch(offset: offset)
        }
        guard ResourceObjectStore.sha256Hex(chunk.data) == chunk.sha256 else {
            throw ChunkedResourceError.downloadChunkDigestMismatch(offset: offset)
        }
        return chunk.data
    }
}
