//
// ScreenshotSessionBridge.swift
// MacTool App · PluginPlatform 接线（T48）
//
// 以 T27-04 平台服务实现截图会话四组缝隙，类型映射仅限本接线层：
// - 枚举与单帧采集走 ScreenCaptureService（其内部已做权限门禁与
//   独占协调，采集只回传句柄元数据）；
// - 权限状态走 SystemPermissionStateAdapter 只读快照查询，不弹窗；
// - 覆盖窗口走 ManagedWindowRegistry 创建/关闭，令牌原始值互通；
// - 内核侧帧字节数以宽高 × RGBA 四通道估算、内容摘要以帧元数据
//   指纹确定性生成（平台后端不回传像素正文，摘要不冒充像素摘要）；
// - 不改生产截图 Feature，不新增窗口 UI 与真实采集路径。
//

import Foundation
import PlatformServices
import PluginKernel
import PluginSDK

/// 截图会话接线：把平台服务装配面适配为内核会话缝隙。
struct ScreenshotSessionBridge: Sendable {
    /// 绑定截图采集能力（如 `screen.capture`）。
    let capabilityID: CapabilityID
    /// 屏幕采集服务（枚举与单帧采集）。
    let captureService: ScreenCaptureService
    /// 权限状态适配器（只读快照查询）。
    let statusAdapter: SystemPermissionStateAdapter
    /// 受管窗口注册表（覆盖窗口呈现与关闭）。
    let windowRegistry: ManagedWindowRegistry
    /// 采集占位持有者标识（与平台服务的独占持有者口径一致）。
    let holderID: String

    /// 公开构造；调用方装配已通过宿主权限门禁的平台服务实例。
    init(
        capabilityID: CapabilityID,
        captureService: ScreenCaptureService,
        statusAdapter: SystemPermissionStateAdapter,
        windowRegistry: ManagedWindowRegistry,
        holderID: String = "screenshot-session-bridge"
    ) {
        self.capabilityID = capabilityID
        self.captureService = captureService
        self.statusAdapter = statusAdapter
        self.windowRegistry = windowRegistry
        self.holderID = holderID
    }

    /// 装配会话协调器（四组缝隙均由本接线实现，类型映射不外泄）。
    func makeSessionCoordinator(
        clock: any OperationClock = SystemMonotonicOperationClock(),
        frameByteLimitPolicy: ScreenshotFrameByteLimitPolicy = .standard
    ) -> ScreenshotSessionCoordinator {
        ScreenshotSessionCoordinator(
            capabilityID: capabilityID,
            clock: clock,
            targetEnumerator: self,
            frameCapturer: self,
            permissionQuery: self,
            overlayPresenter: self,
            frameByteLimitPolicy: frameByteLimitPolicy
        )
    }
}

// MARK: - 枚举缝隙映射

extension ScreenshotSessionBridge: ScreenshotTargetEnumerating {
    func listDisplays() async throws -> [ScreenshotDisplayInfo] {
        try await captureService.listDisplays().map {
            ScreenshotDisplayInfo(
                id: $0.displayID,
                label: $0.displayID,
                size: ScreenshotSize(width: $0.size.width, height: $0.size.height),
                isMain: $0.isMain
            )
        }
    }

    func listWindows() async throws -> [ScreenshotWindowInfo] {
        try await captureService.listWindows().map {
            ScreenshotWindowInfo(
                id: $0.windowID,
                owningApplicationLabel: "",
                titleDigest: "",
                bounds: ScreenshotBounds(
                    x: 0, y: 0, width: $0.size.width, height: $0.size.height
                )
            )
        }
    }
}

// MARK: - 单帧采集缝隙映射

extension ScreenshotSessionBridge: ScreenshotFrameCapturing {
    func captureFrame(target: ScreenshotTarget) async throws -> ScreenshotFrameDescriptor {
        let platformTarget: ScreenCaptureTarget
        switch target {
        case .display(let id): platformTarget = .display(id: id)
        case .window(let id): platformTarget = .window(id: id)
        }
        let frame = try await captureService.captureFrame(
            target: platformTarget, holderID: holderID
        )
        let byteCount = Self.estimatedByteCount(width: frame.width, height: frame.height)
        return ScreenshotFrameDescriptor(
            target: target,
            width: frame.width,
            height: frame.height,
            byteCount: byteCount,
            contentDigest: Self.metadataDigest(of: frame, byteCount: byteCount),
            capturedAtMilliseconds: frame.capturedAtMilliseconds
        )
    }

    /// RGBA 估算字节数：宽 × 高 × 4，溢出时饱和为 Int64 上限。
    static func estimatedByteCount(width: Int, height: Int) -> Int64 {
        let pixels = Int64(width).multipliedReportingOverflow(by: Int64(height))
        guard !pixels.overflow else { return Int64.max }
        let bytes = pixels.partialValue.multipliedReportingOverflow(by: 4)
        guard !bytes.overflow else { return Int64.max }
        return bytes.partialValue
    }

    /// 帧元数据指纹（FNV-1a 64）：对目标/尺寸/时间戳/估算字节的
    /// 确定性摘要；平台后端不回传像素，本摘要不声称为像素摘要。
    static func metadataDigest(of frame: ScreenCaptureFrame, byteCount: Int64) -> String {
        let targetKey = frame.displayID ?? frame.windowID ?? frame.target.identifier
        let material = "\(targetKey)|\(frame.width)x\(frame.height)"
            + "|\(frame.capturedAtMilliseconds)|\(byteCount)"
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in material.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return "meta-\(String(hash, radix: 16))"
    }
}

// MARK: - 权限查询与覆盖呈现映射

extension ScreenshotSessionBridge: ScreenshotPermissionQuerying {
    func screenCapturePermissionSnapshot() async -> PermissionStatusSnapshot {
        statusAdapter.snapshot(for: capabilityID)
    }
}

extension ScreenshotSessionBridge: ScreenshotOverlayPresenting {
    func presentOverlay(
        target: ScreenshotTarget, size: ScreenshotSize
    ) async throws -> ScreenshotOverlayToken {
        let token = try windowRegistry.createWindow(width: size.width, height: size.height)
        return ScreenshotOverlayToken(rawValue: token.rawValue)
    }

    func closeOverlay(token: ScreenshotOverlayToken) async throws {
        guard let managedToken = try? ManagedWindowToken(token.rawValue) else { return }
        // 注册表关闭幂等：重复关闭返回 false；后端关闭失败时登记
        // 已移除，协调器已认领恰一次关闭，此处不重试。
        _ = try? windowRegistry.closeWindow(token: managedToken)
    }
}
