//
// LongShotPinBridge.swift
// MacTool App · PluginPlatform 接线（T50）
//
// 把 T50 内核面映射到既有公开面（类型映射仅限本接线层）：
// - 拼接来源映射：拼接计划的源帧标识经调用方提供的帧描述映射为
//   T49 编辑器导出帧描述（ScreenshotEditorFrameHeader）；
// - 拼接产物落盘：经 T26 受管文件面（ManagedFileAccess）按相对
//   路径写入，路径边界由受管面校验，本层不拼接绝对路径；
// - 拼接产物入资源：经 T23 资源引擎（KernelResourceAccess）
//   分块写入并密封，返回密封资源与只读租约；引用计数由资源面
//   托管，本层仅透传租约，释放遵循 T23 release 口径；
// - Finder 缝隙生产实现仅保留诚实不可用兜底（结构化拒绝），
//   真实 Finder 副作用装配归后续宿主接线，本波次不冒充执行。
//

import Foundation
import PlatformServices
import PluginKernel
import PluginSDK

/// 拼接产物入资源结果：密封资源 + 生产者只读租约（引用计数
/// 由 T23 资源面托管，本接线层不另行记账；释放经引擎 release）。
struct LongShotPinStoredResource: Sendable, Hashable {
    /// 已密封不可变资源。
    let sealed: SealedResource
    /// 生产者只读租约（调用方持有，负责释放）。
    let producerLease: ResourceLease
}

/// 长截图接线：持有资源引擎与受管文件面（均可缺省，缺省时
/// 对应写入诚实拒绝），把拼接计划与产物字节接到既有公开面。
struct LongShotPinBridge: Sendable {
    /// T23 资源引擎（拼接产物密封与租约面；缺省时入资源拒绝）。
    let resourceEngine: KernelResourceAccess?
    /// 入资源归属插件（与资源引擎同时注入时生效）。
    let ownerPluginID: PluginID?
    /// T26 受管文件访问（拼接产物相对路径写入；缺省时落盘拒绝）。
    let managedFiles: ManagedFileAccess?
    /// 受管写入归属插件（与受管文件面同时注入时生效）。
    let managedPluginID: PluginID?
    /// 受管写入归属账户（与受管文件面同时注入时生效）。
    let managedAccountID: PluginAccountID?

    /// 公开构造；调用方装配已通过宿主权限与资源面门禁的实例。
    init(
        resourceEngine: KernelResourceAccess? = nil,
        ownerPluginID: PluginID? = nil,
        managedFiles: ManagedFileAccess? = nil,
        managedPluginID: PluginID? = nil,
        managedAccountID: PluginAccountID? = nil
    ) {
        self.resourceEngine = resourceEngine
        self.ownerPluginID = ownerPluginID
        self.managedFiles = managedFiles
        self.managedPluginID = managedPluginID
        self.managedAccountID = managedAccountID
    }

    // MARK: - 拼接来源到 T49 编辑器帧描述的映射

    /// 把拼接计划的源帧映射为 T49 编辑器导出帧头（按计划源帧序）。
    /// 任一源帧缺少描述即结构化拒绝（不以伪造帧头代替）。
    func editorFrameHeaders(
        plan: LongShotStitchPlan,
        framesByID: [LongShotPinFrameID: ScreenshotFrameDescriptor]
    ) throws -> [ScreenshotEditorFrameHeader] {
        try plan.sourceFrameIDs.map { frameID in
            guard let descriptor = framesByID[frameID] else {
                throw PluginError.invalidState(
                    "拼接源帧缺少编辑器帧描述：\(frameID.rawValue)",
                    details: .object([
                        "reason": .string("missingSourceFrame"),
                        "frameID": .string(frameID.rawValue)
                    ]))
            }
            return try ScreenshotEditorFrameHeader(descriptor: descriptor)
        }
    }

    /// 单帧映射：源帧标识 + 帧描述 → T49 编辑器帧头。
    func editorFrameHeader(
        frameID: LongShotPinFrameID,
        framesByID: [LongShotPinFrameID: ScreenshotFrameDescriptor]
    ) throws -> ScreenshotEditorFrameHeader {
        guard let descriptor = framesByID[frameID] else {
            throw PluginError.invalidState(
                "拼接源帧缺少编辑器帧描述：\(frameID.rawValue)",
                details: .object([
                    "reason": .string("missingSourceFrame"),
                    "frameID": .string(frameID.rawValue)
                ]))
        }
        return try ScreenshotEditorFrameHeader(descriptor: descriptor)
    }

    // MARK: - 拼接产物经 T26 受管文件面落盘

    /// 经 T26 受管文件面把拼接产物字节写入相对路径并返回写入结果。
    /// 相对路径边界与字节上限由受管面校验；未装配受管面时诚实拒绝。
    func writeStitchedBytes(
        _ data: Data,
        relativePath: String
    ) async throws -> ManagedFileWrite {
        guard let managedFiles, let managedPluginID, let managedAccountID else {
            throw PluginError.dependencyUnavailable(
                "未装配受管文件面：拼接产物落盘不可用")
        }
        do {
            return try await managedFiles.write(
                plugin: managedPluginID,
                account: managedAccountID,
                relativePath: relativePath,
                data: data)
        } catch let error as PluginError {
            throw error
        } catch {
            // 错误消息不回显后端原始内容（可能含根外路径）。
            throw PluginError.dependencyUnavailable("拼接产物经受管文件面写入失败")
        }
    }

    // MARK: - 拼接产物经 T23 资源面密封为租约引用

    /// 经 T23 资源引擎把拼接产物字节分块写入、密封并返回租约引用。
    /// 租约引用计数由资源面托管（本层仅透传）；任一步失败即释放
    /// 已创建租约（T23 release 口径）后结构化抛出，不留半成品。
    func storeStitchedBytesAsResource(
        _ data: Data,
        purpose: String = "长截图拼接产物",
        mediaType: String = "image/png",
        operation: any OperationContext
    ) async throws -> LongShotPinStoredResource {
        guard let engine = resourceEngine, let ownerPluginID else {
            throw PluginError.dependencyUnavailable(
                "未装配导出资源引擎：拼接产物入资源不可用")
        }
        guard !data.isEmpty else {
            throw PluginError.invalidState("拼接产物字节不能为空")
        }
        if Task.isCancelled {
            throw PluginError.cancelled("拼接产物入资源已取消")
        }

        var createdLease: ResourceLease?
        do {
            let media = try ResourceMediaMetadata(
                json: .object(["mediaType": .string(mediaType)]), path: .root)
            let lease = try await engine.create(
                ResourceCreateRequest(
                    purpose: purpose,
                    media: media,
                    expectedByteLength: Int64(data.count)),
                ownerPluginID: ownerPluginID,
                operation: operation)
            createdLease = lease

            let total = Int64(data.count)
            var offset: Int64 = 0
            while offset < total {
                if Task.isCancelled { throw CancellationError() }
                let end = min(offset + Int64(ProtocolQuotas.maxChunkBytes), total)
                let chunk = data.subdata(in: Int(offset)..<Int(end))
                _ = try await engine.write(
                    ResourceWriteRequest(
                        resourceID: lease.resourceID,
                        leaseID: lease.leaseID,
                        offset: offset,
                        data: chunk,
                        sha256: ResourceObjectStore.sha256Hex(chunk)),
                    ownerPluginID: ownerPluginID,
                    operation: operation)
                offset = end
            }

            let sealed = try await engine.seal(
                ResourceSealRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    totalByteLength: total,
                    sha256: ResourceObjectStore.sha256Hex(data)),
                ownerPluginID: ownerPluginID,
                operation: operation)
            let producerLease = try ResourceLease(
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                access: .readOnly,
                byteLength: sealed.byteLength,
                expiresInMs: lease.expiresInMs)
            return LongShotPinStoredResource(
                sealed: sealed, producerLease: producerLease)
        } catch is CancellationError {
            await releaseCreatedLease(
                createdLease, engine: engine,
                ownerPluginID: ownerPluginID, operation: operation)
            throw PluginError.cancelled("拼接产物入资源已取消")
        } catch let error as PluginError {
            await releaseCreatedLease(
                createdLease, engine: engine,
                ownerPluginID: ownerPluginID, operation: operation)
            throw error
        } catch {
            await releaseCreatedLease(
                createdLease, engine: engine,
                ownerPluginID: ownerPluginID, operation: operation)
            throw PluginError.dependencyUnavailable("拼接产物写入资源失败")
        }
    }

    /// 失败回收：尽力释放已创建租约（释放失败不掩盖原始错误）。
    private func releaseCreatedLease(
        _ lease: ResourceLease?,
        engine: KernelResourceAccess,
        ownerPluginID: PluginID,
        operation: any OperationContext
    ) async {
        guard let lease else { return }
        _ = try? await engine.release(
            ResourceReleaseRequest(
                resourceID: lease.resourceID, leaseID: lease.leaseID),
            ownerPluginID: ownerPluginID,
            operation: operation)
    }

    // MARK: - Finder 缝隙装配（诚实不可用兜底）

    /// 装配 Finder 批量执行器：默认注入诚实拒绝兜底实现，
    /// 未装配真实 Finder 副作用前批量项逐项记 failed
    /// （dependencyUnavailable 类别），不冒充已执行。
    func makeFinderExecutor() -> LongShotFinderBatchExecutor {
        LongShotFinderBatchExecutor(
            actions: LongShotPinBridgeRejectingFinderActions())
    }

    /// 装配 Finder 批量执行器（注入缝隙由后续宿主接线提供真实实现）。
    func makeFinderExecutor(
        actions: any LongShotFinderFileActions
    ) -> LongShotFinderBatchExecutor {
        LongShotFinderBatchExecutor(actions: actions)
    }
}

// MARK: - Finder 诚实拒绝兜底缝隙

/// Finder 兜底实现：真实 Finder 副作用装配归后续宿主接线，
/// 本波次三动作一律结构化拒绝（dependencyUnavailable），绝不
/// 冒充已在 Finder 中定位、移入废纸篓或复制。
private struct LongShotPinBridgeRejectingFinderActions: LongShotFinderFileActions {
    func revealInFinder(file: LongShotFinderFileReference) async throws {
        throw PluginError.dependencyUnavailable(
            "Finder 定位显示真实装配尚未接入：拒绝执行未装配动作")
    }

    func moveToTrash(file: LongShotFinderFileReference) async throws {
        throw PluginError.dependencyUnavailable(
            "Finder 移入废纸篓真实装配尚未接入：拒绝执行未装配动作")
    }

    func copyToDirectory(
        file: LongShotFinderFileReference,
        destination: LongShotFinderCopyDestination
    ) async throws {
        throw PluginError.dependencyUnavailable(
            "Finder 复制到目录真实装配尚未接入：拒绝执行未装配动作")
    }
}
