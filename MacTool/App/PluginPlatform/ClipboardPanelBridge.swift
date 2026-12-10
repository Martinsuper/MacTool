//
// ClipboardPanelBridge.swift
// MacTool App · PluginPlatform 接线（T47）
//
// 以 T27-06 系统剪贴板访问服务实现剪贴板面板三组缝隙，类型映射
// 仅限本接线层：
// - 观察：SystemClipboardAccessService.subscribeToChanges 订阅面
//   （变更计数去重基线由服务承担，控制器再按计数复核去重）；
// - 写入：writeItems 整表替换（条目格式集逐项映射内容类型）；
// - 呈现：无真实窗口 UI 的占位入口，仅记录显隐状态与调用计数，
//   用户关闭经 simulateUserClose 回传关闭事件给控制器。
// 不改生产 Clipboard Feature、不新增窗口；有真实窗口后只需替换
// 呈现占位实现，内核控制器与命令面不变。
//

import Foundation
import PlatformServices
import PluginKernel
import PluginSDK

// MARK: - 呈现占位

/// 面板呈现占位实现：仅记录显隐状态与呈现 / 隐藏调用次数，
/// 并在 simulateUserClose 时回传最终关闭事件（经登记的关闭回调）。
final class ClipboardPanelPlaceholderPresenter: ClipboardPanelPresenting, @unchecked Sendable {
    private let lock = NSLock()
    private var visibleFlag = false
    private var presentCountValue = 0
    private var dismissCountValue = 0
    private var closeHandler: (@Sendable () -> Void)?

    /// 当前记录的可见状态。
    var isVisible: Bool {
        lock.lock()
        defer { lock.unlock() }
        return visibleFlag
    }

    /// 显示调用次数。
    var presentCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return presentCountValue
    }

    /// 隐藏调用次数。
    var dismissCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return dismissCountValue
    }

    func presentPanel() throws {
        lock.lock()
        visibleFlag = true
        presentCountValue += 1
        lock.unlock()
    }

    func dismissPanel() throws {
        lock.lock()
        visibleFlag = false
        dismissCountValue += 1
        lock.unlock()
    }

    func setCloseHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        closeHandler = handler
        lock.unlock()
    }

    /// 模拟用户关闭面板：记录隐藏并回传关闭事件（仅在可见时触发，
    /// 与控制器关闭回调的代次推进语义对齐）。
    func simulateUserClose() {
        lock.lock()
        let wasVisible = visibleFlag
        let handler = closeHandler
        if wasVisible {
            visibleFlag = false
        }
        lock.unlock()
        if wasVisible {
            handler?()
        }
    }
}

// MARK: - 接线

/// 剪贴板面板接线：把平台服务装配面适配为内核面板缝隙。
struct ClipboardPanelBridge: Sendable {
    /// 系统剪贴板访问服务（变化订阅与整表写入）。
    let clipboardService: SystemClipboardAccessService
    /// 面板呈现占位实现（无真实窗口 UI）。
    let presenter: ClipboardPanelPlaceholderPresenter

    /// 构造：调用方装配已通过宿主权限门禁的平台服务实例与呈现占位。
    init(
        clipboardService: SystemClipboardAccessService,
        presenter: ClipboardPanelPlaceholderPresenter = ClipboardPanelPlaceholderPresenter()
    ) {
        self.clipboardService = clipboardService
        self.presenter = presenter
    }

    /// 装配面板控制器（观察 / 写入缝隙由本接线实现，呈现为占位）。
    func makePanelController(
        store: ClipboardDomainStore
    ) -> ClipboardPanelController {
        ClipboardPanelController(
            store: store,
            observer: self,
            writer: self,
            presenter: presenter
        )
    }

    // MARK: 类型映射（仅本接线层）

    /// 平台快照 → 内核面板快照：条目格式逐项映射统一类型标识，
    /// 空字节条目过滤（内核层空格式集快照跳过不记录）。
    static func panelSnapshot(
        from snapshot: ClipboardSnapshot
    ) -> ClipboardPanelSnapshot {
        let formats = snapshot.items.compactMap { item -> ClipboardFormatData? in
            guard !item.data.isEmpty else { return nil }
            return try? ClipboardFormatData(
                uniformTypeIdentifier: item.contentType.uniformTypeIdentifier,
                data: item.data
            )
        }
        return ClipboardPanelSnapshot(
            changeCount: snapshot.changeCount, formats: formats
        )
    }

    /// 内核格式集 → 平台条目集：已知统一类型标识还原具名内容类型，
    /// 其余经 customType 校验后以自定义类型透传。
    static func clipboardItems(
        from formats: [ClipboardFormatData]
    ) throws -> [ClipboardItemData] {
        try formats.map { format in
            ClipboardItemData(
                contentType: try contentType(
                    forUniformTypeIdentifier: format.uniformTypeIdentifier
                ),
                data: format.data
            )
        }
    }

    /// 统一类型标识 → 平台内容类型（具名情形为冻结值）。
    static func contentType(
        forUniformTypeIdentifier identifier: String
    ) throws -> ClipboardContentType {
        switch identifier {
        case ClipboardFormatData.plainTextUniformTypeIdentifier:
            return .plainText
        case "public.html":
            return .html
        case "public.png":
            return .png
        case "public.file-url":
            return .fileURL
        default:
            return try ClipboardContentType.customType(identifier)
        }
    }
}

// MARK: - 观察缝隙映射

extension ClipboardPanelBridge: ClipboardPanelObserving {
    @discardableResult
    func subscribeToChanges(
        handler: @escaping @Sendable (ClipboardPanelSnapshot) -> Void
    ) throws -> ClipboardPanelSubscription {
        let subscriptionID = try clipboardService.subscribeToChanges { snapshot in
            handler(Self.panelSnapshot(from: snapshot))
        }
        return ClipboardPanelSubscription(cancellation: { [clipboardService] in
            _ = clipboardService.unsubscribe(subscriptionID: subscriptionID)
        })
    }
}

// MARK: - 写入缝隙映射

extension ClipboardPanelBridge: ClipboardPanelWriting {
    func writeFormats(_ formats: [ClipboardFormatData]) throws {
        try clipboardService.writeItems(Self.clipboardItems(from: formats))
    }
}
