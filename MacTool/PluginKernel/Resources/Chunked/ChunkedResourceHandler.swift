//
// ChunkedResourceHandler.swift
// MacTool 插件平台 · PluginKernel 模块 · Resources/Chunked
//
// 分块资源通信的服务端处理器（docs/plugin-implementation-tasks.md T24；
// docs/plugin-sdk-protocol.md 第 8.1、11、12 节）：
// - 对接 T05 冻结方法 DTO：resource.create / read / write / seal /
//   retain / release；params 严格解码后转 T23 `KernelResourceAccess`，
//   result 以冻结 DTO 的线上结构返回；
// - 校验顺序：先做单块字节数与 Base64 预检（超限 quotaExceeded），
//   再严格解码 DTO，随后校验块摘要与解码正文一致（invalidState），
//   最后经并发门闩进入 T23 存储（写入最多 1 块、读取最多 4 块）；
// - seal 的总长度与整对象 SHA-256 由 T23 存储校验，全部匹配才密封为
//   不可变只读资源；同偏移同摘要重试只确认已写偏移，异内容拒绝；
// - `ExternalResourceInboundBridge` 把处理器注册为 T20 入站请求处理器
//   （`ExternalPluginSessionProtocol.setInboundRequestHandler`），宿主
//   组装时按插件身份构造，插件不能自报身份。
//

import Foundation
import PluginSDK

// MARK: - 操作上下文解析

/// 操作上下文解析器：把线上 `OperationWireContext` 转成宿主侧操作
/// 上下文（身份、预算、事件与能力出口由宿主装配）。插件不能借
/// params 自报身份；解析器必须交叉核对会话、代次与操作归属。
public protocol ChunkedOperationContextResolving: Sendable {
    /// 解析线上上下文；失败抛结构化 `PluginError`。
    func resolveOperationContext(
        _ wireContext: OperationWireContext
    ) async throws -> any OperationContext
}

// MARK: - 处理器

/// 分块资源通信处理器：严格 DTO 解码 + 并发窗口门闩 + T23 资源引擎。
/// 无可变状态（全部状态在门闩 actor 与 T23 actor 内），Sendable。
public final class ChunkedResourceHandler: Sendable {
    /// T23 资源访问引擎（资源存储 + 租约追踪）。
    public let engine: KernelResourceAccess
    /// 分块并发窗口门闩。
    public let gate: ChunkedTransferGate
    /// 协商后的单块字节上限（≤ `ProtocolQuotas.maxChunkBytes`）。
    public let maxChunkBytes: Int
    private let contextResolver: any ChunkedOperationContextResolving

    /// 公开构造：单块上限必须落在 1...`ProtocolQuotas.maxChunkBytes`；
    /// 门闩缺省按 4 块读 / 1 块写与显式拒绝模式创建。
    public init(
        engine: KernelResourceAccess,
        contextResolver: any ChunkedOperationContextResolving,
        gate: ChunkedTransferGate? = nil,
        maxChunkBytes: Int = ProtocolQuotas.maxChunkBytes
    ) throws {
        guard maxChunkBytes >= 1, maxChunkBytes <= ProtocolQuotas.maxChunkBytes else {
            throw PluginError.quotaExceeded(
                "单块上限 \(maxChunkBytes) 必须落在 1...\(ProtocolQuotas.maxChunkBytes) 内"
            )
        }
        self.engine = engine
        self.contextResolver = contextResolver
        if let gate {
            self.gate = gate
        } else {
            self.gate = try ChunkedTransferGate()
        }
        self.maxChunkBytes = maxChunkBytes
    }

    // MARK: 方法分发

    /// 按线上方法名分发；未知方法返回 invalidState。
    public func handle(
        method: String, params: JSONValue, pluginID: PluginID
    ) async throws -> JSONValue {
        guard let protocolMethod = ProtocolMethod(rawValue: method) else {
            throw PluginError.invalidState("未知的资源方法：\(method)")
        }
        switch protocolMethod {
        case .resourceCreate:
            return try await create(pluginID: pluginID, params: params)
        case .resourceRead:
            return try await read(pluginID: pluginID, params: params)
        case .resourceWrite:
            return try await write(pluginID: pluginID, params: params)
        case .resourceSeal:
            return try await seal(pluginID: pluginID, params: params)
        case .resourceRetain:
            return try await retain(pluginID: pluginID, params: params)
        case .resourceRelease:
            return try await release(pluginID: pluginID, params: params)
        default:
            throw PluginError.invalidState("方法 \(method) 不属于资源方法目录")
        }
    }

    // MARK: resource.create

    /// 创建可写资源：额度与能力批准由宿主裁决，处理器只做严格解码与
    /// 身份绑定转发。
    public func create(
        pluginID: PluginID, params: JSONValue
    ) async throws -> JSONValue {
        let dto = try ChunkedResourceError.decode {
            try ResourceCreateParams(json: params, path: .root)
        }
        let operation = try await contextResolver.resolveOperationContext(dto.context)
        let request = try ResourceCreateRequest(
            purpose: dto.purpose,
            media: dto.media,
            expectedByteLength: dto.expectedByteLength
        )
        let lease = try await engine.create(
            request, ownerPluginID: pluginID, operation: operation
        )
        return Self.createResultJSON(lease)
    }

    // MARK: resource.read

    /// 有界读取一块：先按协商上限校验长度，再经读取门闩（最多 4 块
    /// 在途）进入 T23；结果携带 Base64 正文、实际长度、块摘要与结束标志。
    public func read(
        pluginID: PluginID, params: JSONValue
    ) async throws -> JSONValue {
        let dto = try ChunkedResourceError.decode {
            try ResourceReadParams(json: params, path: .root)
        }
        guard dto.length <= Int64(maxChunkBytes) else {
            throw ChunkedResourceError.readLengthTooLarge(
                length: dto.length, limit: maxChunkBytes
            )
        }
        let operation = try await contextResolver.resolveOperationContext(dto.context)
        let request = try ResourceReadRequest(
            resourceID: dto.resourceID,
            leaseID: dto.leaseID,
            offset: dto.offset,
            length: dto.length
        )
        let permit = try await gate.acquire(
            direction: .read, resourceID: dto.resourceID
        )
        do {
            let chunk = try await engine.read(
                request, ownerPluginID: pluginID, operation: operation
            )
            await gate.release(permit)
            return Self.readResultJSON(chunk)
        } catch {
            await gate.release(permit)
            throw error
        }
    }

    // MARK: resource.write

    /// 顺序写入一块：预检 Base64 解码字节数（超限 quotaExceeded）→
    /// 严格 DTO 解码 → 块摘要与正文比对（不符 invalidState）→ 写入
    /// 门闩（最多 1 块在途）→ T23 顺序追加（偏移连续性、同偏移同摘要
    /// 幂等、异内容拒绝均由存储层执行）。
    public func write(
        pluginID: PluginID, params: JSONValue
    ) async throws -> JSONValue {
        try preflightWriteChunkSize(params)
        let dto = try ChunkedResourceError.decode {
            try ResourceWriteParams(json: params, path: .root)
        }
        guard let data = Data(base64Encoded: dto.dataBase64) else {
            throw PluginError.invalidState("写入块不是合法的 Base64 数据")
        }
        guard data.count <= maxChunkBytes else {
            throw ChunkedResourceError.chunkTooLarge(
                byteCount: data.count, limit: maxChunkBytes
            )
        }
        let operation = try await contextResolver.resolveOperationContext(dto.context)
        guard ResourceObjectStore.sha256Hex(data) == dto.sha256 else {
            throw ChunkedResourceError.chunkDigestMismatch(
                resourceID: dto.resourceID, offset: dto.offset
            )
        }
        let request = try ResourceWriteRequest(
            resourceID: dto.resourceID,
            leaseID: dto.leaseID,
            offset: dto.offset,
            data: data,
            sha256: dto.sha256
        )
        let permit = try await gate.acquire(
            direction: .write, resourceID: dto.resourceID
        )
        do {
            let confirmation = try await engine.write(
                request, ownerPluginID: pluginID, operation: operation
            )
            await gate.release(permit)
            return .object([
                "committedOffset": .number(.int(confirmation.committedOffset))
            ])
        } catch {
            await gate.release(permit)
            throw error
        }
    }

    // MARK: resource.seal

    /// 密封：总字节数与整对象 SHA-256 全部匹配才产出不可变只读资源；
    /// 已密封资源拒绝再次 seal（由 T23 存储裁决）。
    public func seal(
        pluginID: PluginID, params: JSONValue
    ) async throws -> JSONValue {
        let dto = try ChunkedResourceError.decode {
            try ResourceSealParams(json: params, path: .root)
        }
        let operation = try await contextResolver.resolveOperationContext(dto.context)
        let request = try ResourceSealRequest(
            resourceID: dto.resourceID,
            leaseID: dto.leaseID,
            totalByteLength: dto.totalByteLength,
            sha256: dto.sha256
        )
        let sealed = try await engine.seal(
            request, ownerPluginID: pluginID, operation: operation
        )
        return .object([
            "resourceID": .string(sealed.resourceID.rawValue),
            "byteLength": .number(.int(sealed.byteLength)),
            "sha256": .string(sealed.sha256)
        ])
    }

    // MARK: resource.retain

    /// 续持：只在自身获准持有范围内签发延长租约，不能改写 owner。
    public func retain(
        pluginID: PluginID, params: JSONValue
    ) async throws -> JSONValue {
        let dto = try ChunkedResourceError.decode {
            try ResourceRetainParams(json: params, path: .root)
        }
        let operation = try await contextResolver.resolveOperationContext(dto.context)
        let request = try ResourceRetainRequest(
            resourceID: dto.resourceID,
            leaseID: dto.leaseID,
            purpose: dto.purpose,
            requestedDurationMs: dto.requestedDurationMs
        )
        let retained = try await engine.retain(
            request, ownerPluginID: pluginID, operation: operation
        )
        var object: [String: JSONValue] = [
            "newLeaseID": .string(retained.newLeaseID.rawValue)
        ]
        if let expiresInMs = retained.expiresInMs {
            object["expiresInMs"] = .number(.int(expiresInMs))
        }
        return .object(object)
    }

    // MARK: resource.release

    /// 释放：幂等确认；跨插件 / 跨操作越权由 T23 租约追踪拒绝。
    public func release(
        pluginID: PluginID, params: JSONValue
    ) async throws -> JSONValue {
        let dto = try ChunkedResourceError.decode {
            try ResourceReleaseParams(json: params, path: .root)
        }
        let operation = try await contextResolver.resolveOperationContext(dto.context)
        let request = ResourceReleaseRequest(
            resourceID: dto.resourceID, leaseID: dto.leaseID
        )
        let released = try await engine.release(
            request, ownerPluginID: pluginID, operation: operation
        )
        return .object(["released": .bool(released)])
    }

    // MARK: 内部实现

    /// 写入预检：Base64 可解码且超过协商上限时返回 quotaExceeded。
    /// 非法 Base64 留给 DTO 解码返回 invalidState（不误报额度）。
    private func preflightWriteChunkSize(_ params: JSONValue) throws {
        guard case .object(let object) = params,
            case .string(let encoded)? = object["dataBase64"],
            let data = Data(base64Encoded: encoded),
            data.count > maxChunkBytes
        else { return }
        throw ChunkedResourceError.chunkTooLarge(
            byteCount: data.count, limit: maxChunkBytes
        )
    }

    private static func createResultJSON(_ lease: ResourceLease) -> JSONValue {
        var object: [String: JSONValue] = [
            "resourceID": .string(lease.resourceID.rawValue),
            "leaseID": .string(lease.leaseID.rawValue),
            "access": .string(lease.access.rawValue)
        ]
        if let byteLength = lease.byteLength {
            object["byteLength"] = .number(.int(byteLength))
        }
        if let expiresInMs = lease.expiresInMs {
            object["expiresInMs"] = .number(.int(expiresInMs))
        }
        return .object(object)
    }

    private static func readResultJSON(_ chunk: ResourceReadChunk) -> JSONValue {
        .object([
            "dataBase64": .string(chunk.data.base64EncodedString()),
            "actualLength": .number(.int(chunk.actualLength)),
            "sha256": .string(chunk.sha256),
            "isFinal": .bool(chunk.isFinal)
        ])
    }
}

// MARK: - T20 入站请求处理器注册

/// 外部插件入站资源桥：把 `ChunkedResourceHandler` 注册为 T20
/// `ExternalPluginSessionProtocol` 的入站请求处理器（插件 → 宿主）。
/// 处理器按插件身份绑定，插件不能自报身份。
public struct ExternalResourceInboundBridge: Sendable {
    /// 分块资源处理器。
    public let handler: ChunkedResourceHandler
    /// 绑定的插件命名空间 ID（由宿主裁决）。
    public let pluginID: PluginID

    /// 公开构造。
    public init(handler: ChunkedResourceHandler, pluginID: PluginID) {
        self.handler = handler
        self.pluginID = pluginID
    }

    /// 资源方法 → 入站处理器映射（供会话一次性注册）。
    public func inboundRequestHandlers() -> [String: ExternalInboundRequestHandler] {
        let methods: [ProtocolMethod] = [
            .resourceCreate, .resourceRead, .resourceWrite,
            .resourceSeal, .resourceRetain, .resourceRelease
        ]
        let pluginID = self.pluginID
        let handler = self.handler
        var result: [String: ExternalInboundRequestHandler] = [:]
        for method in methods {
            let methodName = method.rawValue
            result[methodName] = { params in
                try await handler.handle(
                    method: methodName, params: params, pluginID: pluginID
                )
            }
        }
        return result
    }

    /// 注册到外部会话；nil 移除由会话负责（本桥只负责注册）。
    public func register(on session: any ExternalPluginSessionProtocol) async {
        for (method, inboundHandler) in inboundRequestHandlers() {
            await session.setInboundRequestHandler(method, inboundHandler)
        }
    }
}
