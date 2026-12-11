//
// ClipboardPanelSeams.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/ClipboardPanel
//
// 剪贴板面板缝隙（T47）：本域自建值类型与三组缝隙协议，宿主装配层
// （ClipboardPanelBridge）负责映射 T27-06 系统剪贴板服务与面板
// 呈现占位入口；本文件不导入 PlatformServices 与生产 Clipboard
// Feature，格式一律复用 T46 领域格式值类型 ClipboardFormatData。
// - 变化观察：订阅当前快照变化、回传新快照值类型、取消订阅幂等；
// - 剪贴板写入：整表替换条目格式集（条目集即全部格式项）；
// - 面板呈现：显示 / 隐藏与关闭回调（关闭回调由呈现方在用户关闭
//   时触发，控制器据此推进代次并丢弃在途结果）。
//

import Foundation
import PluginSDK

// MARK: - 快照值类型

/// 剪贴板面板快照：系统变更计数与当前格式集的原子组合。
/// 变更计数单调递增语义由宿主装配层（T27-06 服务）保证，
/// 本类型只透传不改写；格式为空的快照由控制器跳过不记录。
public struct ClipboardPanelSnapshot: Sendable, Equatable {
    /// 系统剪贴板变更计数（每次内容变化后递增）。
    public let changeCount: Int64
    /// 当前条目格式集（多格式保真，顺序即装配层映射顺序）。
    public let formats: [ClipboardFormatData]

    /// 公开构造。
    public init(changeCount: Int64, formats: [ClipboardFormatData]) {
        self.changeCount = changeCount
        self.formats = formats
    }
}

// MARK: - 订阅凭据

/// 变化订阅凭据：装配层据此注销已注册的变化回调；`cancel()` 幂等，
/// 析构时自动取消。可跨并发域传递（形态对齐 T27-06 变化观察凭据）。
public final class ClipboardPanelSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: (@Sendable () -> Void)?

    /// 公开构造：`cancellation` 由装配层实现，负责移除回调。
    public init(cancellation: @escaping @Sendable () -> Void) {
        self.cancellation = cancellation
    }

    deinit {
        cancel()
    }

    /// 取消订阅；重复取消无副作用。
    public func cancel() {
        lock.lock()
        let action = cancellation
        cancellation = nil
        lock.unlock()
        action?()
    }
}

// MARK: - 缝隙协议

/// 变化观察缝隙：订阅系统剪贴板快照变化（宿主装配层映射 T27-06
/// 服务的 subscribeToChanges 订阅面）。回传的快照须携带变化后的
/// 新变更计数与完整格式集；同计数重复投递由控制器再行去重。
public protocol ClipboardPanelObserving: Sendable {
    /// 订阅变化；返回可取消的订阅凭据，取消后不再投递新快照
    /// （在途迟到投递由控制器按代次丢弃）。
    @discardableResult
    func subscribeToChanges(
        handler: @escaping @Sendable (ClipboardPanelSnapshot) -> Void
    ) throws -> ClipboardPanelSubscription
}

/// 剪贴板写入缝隙：整表替换系统剪贴板内容（宿主装配层映射
/// T27-06 服务的 writeItems 写入面）。`formats` 为完整格式集，
/// 不做增量合并；写入失败抛 `PluginError`。
public protocol ClipboardPanelWriting: Sendable {
    /// 整表写入格式集（至少一项，由领域条目构造保证）。
    func writeFormats(_ formats: [ClipboardFormatData]) throws
}

/// 面板呈现缝隙：显示 / 隐藏面板与关闭回调登记。`dismissPanel`
/// 不得同步触发关闭回调（用户主动关闭才经关闭回调通知控制器，
/// 两条通路在控制器内收敛为同一代次推进语义）。
public protocol ClipboardPanelPresenting: Sendable {
    /// 显示面板。
    func presentPanel() throws

    /// 隐藏面板（不触发关闭回调）。
    func dismissPanel() throws

    /// 登记用户关闭回调；多次登记以最后一次为准。
    func setCloseHandler(_ handler: @escaping @Sendable () -> Void)
}

// MARK: - 不可用兜底实现

/// 不可用观察实现：真实装配前显式拒绝，不伪造变化投递。
public struct UnavailableClipboardPanelObserver: ClipboardPanelObserving {
    /// 公开构造。
    public init() {}

    public func subscribeToChanges(
        handler: @escaping @Sendable (ClipboardPanelSnapshot) -> Void
    ) throws -> ClipboardPanelSubscription {
        throw PluginError.dependencyUnavailable("系统剪贴板变化观察真实装配尚未接入")
    }
}

/// 不可用写入实现：真实装配前显式拒绝，不触碰系统剪贴板。
public struct UnavailableClipboardPanelWriter: ClipboardPanelWriting {
    /// 公开构造。
    public init() {}

    public func writeFormats(_ formats: [ClipboardFormatData]) throws {
        throw PluginError.dependencyUnavailable("系统剪贴板写入真实装配尚未接入")
    }
}

/// 不可用呈现实现：真实窗口 UI 接入前显式拒绝呈现请求，
/// 关闭回调登记为空操作（永不触发）。
public struct UnavailableClipboardPanelPresenter: ClipboardPanelPresenting {
    /// 公开构造。
    public init() {}

    public func presentPanel() throws {
        throw PluginError.dependencyUnavailable("剪贴板面板真实窗口尚未接入")
    }

    public func dismissPanel() throws {
        throw PluginError.dependencyUnavailable("剪贴板面板真实窗口尚未接入")
    }

    public func setCloseHandler(_ handler: @escaping @Sendable () -> Void) {
        // 无窗口可关闭：登记被忽略，关闭事件永不触发。
    }
}

// MARK: - 缝隙共享语义

/// 缝隙调用共享语义：`PluginError` 原样透传，其余错误收敛为
/// dependencyUnavailable（与 T27-06 剪贴板原语同口径，消息不回显
/// 装配层原始错误内容）。
enum ClipboardPanelSeamSupport {
    /// 同步缝隙调用并收敛错误。
    static func call<T>(_ operation: () throws -> T, unavailableMessage: String) throws -> T {
        do {
            return try operation()
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.dependencyUnavailable(unavailableMessage)
        }
    }
}
