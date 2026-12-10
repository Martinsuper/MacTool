//
// ScreenshotEditorBridge.swift
// MacTool App · PluginPlatform 接线（T49）
//
// 把 T49 编辑协调器的缝隙映射到既有公开面（类型映射仅限本接线层）：
// - 开始编辑：T48 会话协调器已捕获帧直接装配编辑会话（帧描述互通）；
// - 后台导入：源标识即 T48 会话标识，捕获帧以「仅描述」导入取入
//   （T48 公开面不回传像素字节，字节由上游托管，额度按描述字节计）；
// - 导出写资源：T23 资源引擎（KernelResourceAccess）与归属插件注入
//   编辑协调器，导出字节密封回传租约；
// - 缩略图与真实像素编解码不在本波次实现，缝隙以 dependencyUnavailable
//   诚实拒绝（不伪造像素、不静默降级），待真实编解码器装配后替换。
//

import Foundation
import PluginKernel
import PluginSDK

/// 截图编辑接线：持有 T48 会话协调器与资源引擎，装配编辑协调器。
struct ScreenshotEditorBridge: Sendable {
    /// T48 截图采集会话协调器（帧描述来源）。
    let sessionCoordinator: ScreenshotSessionCoordinator
    /// T23 资源引擎（导出密封与租约交接面；缺省时导出诚实拒绝）。
    let resourceEngine: KernelResourceAccess?
    /// 导出资源归属插件（与资源引擎同时注入时生效）。
    let ownerPluginID: PluginID?

    /// 公开构造；调用方装配已通过宿主权限与资源面门禁的实例。
    init(
        sessionCoordinator: ScreenshotSessionCoordinator,
        resourceEngine: KernelResourceAccess? = nil,
        ownerPluginID: PluginID? = nil
    ) {
        self.sessionCoordinator = sessionCoordinator
        self.resourceEngine = resourceEngine
        self.ownerPluginID = ownerPluginID
    }

    /// 装配编辑协调器：导入缝隙映射到 T48 帧，导出缝隙映射到资源引擎，
    /// 缩略图/编解码为诚实拒绝兜底（真实像素路径未在本波次装配）。
    func makeEditorCoordinator(
        clock: any OperationClock,
        limits: ScreenshotEditorLimits = .defaults
    ) -> ScreenshotEditorCoordinator {
        ScreenshotEditorCoordinator(
            clock: clock,
            importSource: self,
            thumbnailGenerator: ScreenshotEditorBridgeRejectingThumbnail(),
            codec: ScreenshotEditorBridgeRejectingCodec(),
            resourceEngine: resourceEngine,
            ownerPluginID: ownerPluginID,
            limits: limits)
    }

    /// 由 T48 已捕获会话装配编辑会话：帧描述原样互通。
    func editorSession(
        fromCapturedSessionID sessionID: SessionID,
        editor: ScreenshotEditorCoordinator
    ) async throws -> ScreenshotEditorSessionRecord {
        let record = try await sessionCoordinator.sessionRecord(sessionID)
        guard record.status == .captured, let frame = record.frame else {
            throw PluginError.invalidState(
                "T48 会话未捕获帧，不可装配编辑会话（状态 \(record.status.rawValue)）")
        }
        return try await editor.startSession(frame: frame)
    }
}

// MARK: - 后台导入缝隙映射（T48 帧描述）

extension ScreenshotEditorBridge: ScreenshotEditorImportSource {
    /// 导入映射：源标识为 T48 会话标识；仅已捕获会话可取入其帧描述。
    /// 像素字节不在 T48 公开面内，故以仅描述导入交付（`data` 为 nil）。
    func importFrame(
        _ request: ScreenshotEditorImportRequest,
        progress: @escaping ScreenshotEditorImportProgressHandler
    ) async throws -> ScreenshotEditorImportedFrame {
        let sessionID: SessionID
        do {
            sessionID = try SessionID(request.sourceIdentifier)
        } catch {
            throw PluginError.invalidState(
                "导入源标识不是有效的 T48 会话标识：\(request.sourceIdentifier)")
        }
        let record = try await sessionCoordinator.sessionRecord(sessionID)
        guard record.status == .captured, let frame = record.frame else {
            throw PluginError.invalidState(
                "T48 会话未捕获帧，导入无源（状态 \(record.status.rawValue)）")
        }
        if Task.isCancelled {
            throw CancellationError()
        }
        progress(try ScreenshotEditorImportProgress(
            bytesReceived: frame.byteCount, totalBytes: frame.byteCount))
        return ScreenshotEditorImportedFrame(descriptor: frame, data: nil)
    }
}

// MARK: - 诚实拒绝兜底缝隙

/// 缩略图兜底：真实像素不可得时诚实拒绝，不伪造预览字节。
private struct ScreenshotEditorBridgeRejectingThumbnail: ScreenshotEditorThumbnailGenerating {
    func makePreview(
        source: ScreenshotFrameDescriptor,
        maxPixelDimension: Int
    ) async throws -> ScreenshotEditorPreviewInfo {
        throw PluginError.dependencyUnavailable(
            "截图预览像素不可得：T49 接线缝隙兜底，待真实缩略图生成器装配")
    }
}

/// 编解码兜底：真实像素编解码器不在本波次实现，诚实拒绝。
private struct ScreenshotEditorBridgeRejectingCodec: ScreenshotEditorCodec {
    func encode(_ input: ScreenshotEditorCodecInput) async throws -> ScreenshotEditorCodecOutput {
        throw PluginError.dependencyUnavailable(
            "截图原图编解码器未装配：T49 接线缝隙兜底，待真实像素编解码器装配")
    }
}
