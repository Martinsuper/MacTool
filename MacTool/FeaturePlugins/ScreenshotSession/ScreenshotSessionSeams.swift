//
// ScreenshotSessionSeams.swift
// MacTool 插件平台 · FeaturePlugins 模块 · ScreenshotSession
//
// 截图会话缝隙协议（T48，docs/plugin-implementation-tasks.md T48）：
// - 显示器/窗口枚举、单帧采集、权限状态查询与覆盖窗口呈现四组缝隙
//   均在本层定义，真实系统能力由 App 接线层实现并映射类型；
// - 单帧采集为异步缝隙，实现须协作响应任务取消（取消后确定性抛错，
//   不返回迟到帧）；权限查询只读既有状态快照，绝不弹窗授权；
// - 覆盖窗口呈现回传不透明令牌，关闭按令牌精确执行且至多一次；
// - 本文件仅导入 Foundation 与 PluginSDK，不依赖平台服务层类型。
//

import Foundation
import PluginSDK

// MARK: - 覆盖窗口令牌

/// 覆盖窗口令牌：呈现缝隙签发的不透明句柄，关闭后不可复用。
public struct ScreenshotOverlayToken: Sendable, Hashable {
    /// 令牌原始值（非空、可见 ASCII，由呈现缝隙生成）。
    public let rawValue: String

    /// 公开构造；非空校验由会话协调器在接收呈现结果时执行。
    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

// MARK: - 缝隙协议

/// 显示器/窗口枚举缝隙：返回当前可采集目标的元数据。
public protocol ScreenshotTargetEnumerating: Sendable {
    /// 枚举显示器信息。
    func listDisplays() async throws -> [ScreenshotDisplayInfo]

    /// 枚举窗口信息。
    func listWindows() async throws -> [ScreenshotWindowInfo]
}

/// 单帧采集缝隙：异步请求一帧，须协作响应任务取消。
/// 实现在任务取消后须确定性抛错（`CancellationError` 或 cancelled
/// 类别的 `PluginError`），不得返回迟到帧；协调器仍会对返回帧做
/// 终态与上限校验，迟到帧一律丢弃。
public protocol ScreenshotFrameCapturing: Sendable {
    /// 请求指定目标的单帧描述（仅元数据与摘要，不含像素正文）。
    func captureFrame(target: ScreenshotTarget) async throws -> ScreenshotFrameDescriptor
}

/// 权限状态查询缝隙：只读返回 `screen.capture` 绑定能力的既有状态
/// 快照；实现不得触发授权弹窗。
public protocol ScreenshotPermissionQuerying: Sendable {
    /// 返回绑定能力（截图采集）的当前权限状态快照。
    func screenCapturePermissionSnapshot() async -> PermissionStatusSnapshot
}

/// 覆盖窗口呈现缝隙：呈现覆盖窗口并回传令牌，或按令牌关闭。
/// 关闭须按令牌精确执行；同一令牌重复关闭无副作用。
public protocol ScreenshotOverlayPresenting: Sendable {
    /// 呈现目标的覆盖窗口；尺寸由枚举信息确定，返回覆盖令牌。
    func presentOverlay(
        target: ScreenshotTarget, size: ScreenshotSize
    ) async throws -> ScreenshotOverlayToken

    /// 关闭指定覆盖令牌对应的窗口；重复关闭无副作用。
    func closeOverlay(token: ScreenshotOverlayToken) async throws
}
