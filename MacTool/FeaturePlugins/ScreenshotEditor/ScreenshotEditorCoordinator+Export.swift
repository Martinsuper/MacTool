//
// ScreenshotEditorCoordinator+Export.swift
// MacTool 插件平台 · FeaturePlugins 模块 · ScreenshotEditor
//
// 会话预览与原图导出（自 ScreenshotEditorCoordinator.swift 拆出；
// T49-03/T49-04，docs/plugin-implementation-tasks.md T49）：
// - generatePreview：经注入缩略图缝隙刷新预览并做双重额度校验；
// - export：经注入编解码器编码当前视口与元素清单，经资源面密封为
//   不可变资源并回传生产者（及可选消费者）租约；
// - revertExporting/releaseProducerLease：导出失败回滚助手。
//

import CryptoKit
import Foundation
import PluginSDK

extension ScreenshotEditorCoordinator {
    // MARK: - 预览（T49-03）

    /// 生成（或刷新）当前源帧预览：经注入缝隙取预览信息，预览字节与
    /// 会话总量双重额度校验，超限拒绝且保留既有预览与会话。
    /// 预览为派生数据：不递增版本、不进入撤销栈、不做版本锁校验。
    public func generatePreview(
        sessionID: SessionID,
        maxPixelDimension: Int = 2048
    ) async throws -> ScreenshotEditorSessionRecord {
        guard maxPixelDimension >= 1 else {
            throw PluginError.invalidState("预览最长边上限必须 ≥ 1")
        }
        guard let initial = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        guard initial.status == .editing, let source = initial.editable.sourceFrame else {
            throw PluginError.invalidState(
                "仅编辑中且已装配源帧的会话可生成预览（状态 \(initial.status.rawValue)）")
        }
        guard let generator = thumbnailGenerator else {
            throw PluginError.dependencyUnavailable("未装配缩略图生成缝隙")
        }
        let previewInfo: ScreenshotEditorPreviewInfo
        do {
            previewInfo = try await generator.makePreview(
                source: source, maxPixelDimension: maxPixelDimension)
        } catch is CancellationError {
            throw PluginError.cancelled("截图预览生成已取消")
        } catch {
            throw wrapSeamError(error, context: "截图预览生成失败")
        }
        if Task.isCancelled {
            throw PluginError.cancelled("截图预览生成已取消")
        }

        guard var current = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        guard current.status == .editing else {
            throw PluginError.invalidState(
                "会话状态已变更（\(current.status.rawValue)），预览结果已丢弃")
        }
        guard current.editable.sourceFrame == source else {
            throw PluginError.staleGeneration("源帧已更换，预览结果已过期")
        }
        guard previewInfo.width <= maxPixelDimension,
            previewInfo.height <= maxPixelDimension else {
            throw PluginError.invalidState(
                "预览尺寸 \(previewInfo.width)x\(previewInfo.height) 超过上限 "
                    + "\(maxPixelDimension)")
        }
        guard previewInfo.byteCount <= limits.maxPreviewBytes else {
            throw PluginError.quotaExceeded(
                "预览字节 \(previewInfo.byteCount) 超过预览上限 "
                    + "\(limits.maxPreviewBytes)")
        }
        let total = committedUsageBytes(editable: current.editable, preview: previewInfo)
        guard total <= limits.maxSessionBytes else {
            throw PluginError.quotaExceeded(
                "生成预览使会话总量 \(total) 超过上限 \(limits.maxSessionBytes)")
        }
        current.preview = previewInfo
        sessions[sessionID] = current
        return makeRecord(current)
    }

    // MARK: - 原图导出（T49-04）

    /// 原图导出：经注入编解码器编码当前视口+元素清单，字节经 T23 资源面
    /// 写为密封不可变资源并回传生产者租约；指定消费者时先行结果作用域
    /// 交接（消费者租约先行签发，生产者随后释放亦不影响存活）。
    /// 成功：会话收敛 closed（版本不变）；失败 / 取消 / 资源额度不足：
    /// 会话回 editing 继续可编辑，已创建资源回滚不泄漏。
    public func export(
        sessionID: SessionID,
        expectedVersion: Int64,
        format: ScreenshotEditorExportFormat,
        operation: any OperationContext,
        consumer: ScreenshotEditorExportConsumer? = nil
    ) async throws -> ScreenshotEditorExportResult {
        guard var state = sessions[sessionID] else {
            throw unknownSessionError(sessionID)
        }
        guard state.status == .editing else {
            throw PluginError.invalidState(
                "仅编辑中会话可导出（当前状态 \(state.status.rawValue)）")
        }
        try ensureVersion(state, expectedVersion: expectedVersion)
        guard let sourceFrame = state.editable.sourceFrame else {
            throw PluginError.invalidState("会话尚未装配源帧，不可导出")
        }
        guard let codec else {
            throw PluginError.dependencyUnavailable("未装配截图编解码缝隙")
        }
        guard let engine = resourceEngine, let ownerPluginID else {
            throw PluginError.dependencyUnavailable("未装配导出资源引擎")
        }
        let sessionVersionAtExport = state.version
        let input = ScreenshotEditorCodecInput(
            sourceFrame: sourceFrame,
            viewport: state.editable.viewportRect,
            elements: state.editable.elements,
            format: format)
        state.status = .exporting
        sessions[sessionID] = state

        let output: ScreenshotEditorCodecOutput
        do {
            output = try await codec.encode(input)
        } catch is CancellationError {
            revertExporting(sessionID: sessionID)
            throw PluginError.cancelled("截图导出已取消")
        } catch {
            revertExporting(sessionID: sessionID)
            throw wrapSeamError(error, context: "截图原图编码失败")
        }
        if Task.isCancelled {
            revertExporting(sessionID: sessionID)
            throw PluginError.cancelled("截图导出已取消")
        }
        guard !output.data.isEmpty, output.width > 0, output.height > 0 else {
            revertExporting(sessionID: sessionID)
            throw PluginError.invalidState("编解码器返回无效输出（空字节或非正尺寸）")
        }

        var producerLeaseValue: ResourceLease?
        do {
            let media = try ResourceMediaMetadata(
                json: .object(["mediaType": .string(format.mediaType)]), path: .root)
            let lease = try await engine.create(
                ResourceCreateRequest(
                    purpose: "截图导出 \(format.rawValue)",
                    media: media,
                    expectedByteLength: Int64(output.data.count)),
                ownerPluginID: ownerPluginID,
                operation: operation)
            producerLeaseValue = lease
            let total = Int64(output.data.count)
            var offset: Int64 = 0
            while offset < total {
                if Task.isCancelled { throw CancellationError() }
                let end = min(offset + Int64(ProtocolQuotas.maxChunkBytes), total)
                let chunk = output.data.subdata(in: Int(offset)..<Int(end))
                _ = try await engine.write(
                    ResourceWriteRequest(
                        resourceID: lease.resourceID,
                        leaseID: lease.leaseID,
                        offset: offset,
                        data: chunk,
                        sha256: FeatureDigest.sha256Hex(chunk)),
                    ownerPluginID: ownerPluginID,
                    operation: operation)
                offset = end
            }
            let sealed = try await engine.seal(
                ResourceSealRequest(
                    resourceID: lease.resourceID,
                    leaseID: lease.leaseID,
                    totalByteLength: total,
                    sha256: FeatureDigest.sha256Hex(output.data)),
                ownerPluginID: ownerPluginID,
                operation: operation)
            var consumerLeaseValue: ResourceLease?
            if let consumer {
                consumerLeaseValue = try await engine.handoffToResultScope(
                    ResourceHandoffRequest(
                        resourceID: sealed.resourceID,
                        sourceLeaseID: lease.leaseID,
                        targetPluginID: consumer.pluginID,
                        targetOperationID: consumer.operationID,
                        purpose: consumer.purpose,
                        requestedDurationMilliseconds: consumer.durationMilliseconds,
                        targetScope: consumer.targetScope),
                    ownerPluginID: ownerPluginID,
                    operation: operation)
            }
            let producerReadOnly = try ResourceLease(
                resourceID: lease.resourceID,
                leaseID: lease.leaseID,
                access: .readOnly,
                byteLength: sealed.byteLength,
                expiresInMs: lease.expiresInMs)
            guard var current = sessions[sessionID], current.status == .exporting else {
                throw PluginError.invalidState("导出会话已失效")
            }
            current.status = .closed
            sessions[sessionID] = current
            return ScreenshotEditorExportResult(
                sessionID: sessionID,
                sessionVersion: sessionVersionAtExport,
                format: format,
                sealed: sealed,
                producerLease: producerReadOnly,
                consumerLease: consumerLeaseValue,
                pixelWidth: output.width,
                pixelHeight: output.height,
                viewport: input.viewport,
                elementCount: input.elements.count)
        } catch is CancellationError {
            await releaseProducerLease(
                producerLeaseValue, engine: engine,
                ownerPluginID: ownerPluginID, operation: operation)
            revertExporting(sessionID: sessionID)
            throw PluginError.cancelled("截图导出已取消")
        } catch {
            await releaseProducerLease(
                producerLeaseValue, engine: engine,
                ownerPluginID: ownerPluginID, operation: operation)
            revertExporting(sessionID: sessionID)
            throw wrapSeamError(error, context: "截图导出写入资源失败")
        }
    }

    /// 导出终结回收：仍在 exporting 时回 editing（失败保会话可继续编辑）。
    private func revertExporting(sessionID: SessionID) {
        guard var state = sessions[sessionID], state.status == .exporting else { return }
        state.status = .editing
        sessions[sessionID] = state
    }

    /// 导出失败回滚：尽力释放已创建的生产者租约（引用归零即销毁资源）。
    private func releaseProducerLease(
        _ lease: ResourceLease?,
        engine: any ResourceExportEngine,
        ownerPluginID: PluginID,
        operation: any OperationContext
    ) async {
        guard let lease else { return }
        _ = try? await engine.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            ownerPluginID: ownerPluginID,
            operation: operation)
    }
}
