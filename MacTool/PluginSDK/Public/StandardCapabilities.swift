//
// StandardCapabilities.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 统一 TypeScript 平台 v1 标准能力目录与 PlatformServices 跨模块后端协议
// （docs/unified-ts-plugin-platform-design.md 第 4 节）：
// - 所有能力 ID 遵循 CoreTypes.CapabilityIDRole（小写 ASCII、点与短横线分段）；
// - PlatformCapabilityHandling 供 PlatformServices 实现、PluginKernel 桥接，
//   保持模块依赖严格单向（两者均只依赖 PluginSDK）。
//
// swiftlint:disable force_try
// 理由：能力常量均为已核对命名空间 ID 字面量，运行期不解析外部输入。

import CoreTypes
import Foundation

/// v1 标准能力 ID 常量。
public enum StandardCapabilityID {
    public static let clipboardRead = try! CapabilityID("clipboard.read")
    public static let clipboardWrite = try! CapabilityID("clipboard.write")

    public static let uiHud = try! CapabilityID("ui.hud")
    public static let uiToast = try! CapabilityID("ui.toast")
    public static let uiViewRender = try! CapabilityID("ui.view.render")
    public static let uiViewUpdate = try! CapabilityID("ui.view.update")
    public static let uiWebviewOpen = try! CapabilityID("ui.webview.open")
    public static let uiWebviewPostMessage = try! CapabilityID("ui.webview.post-message")
    public static let uiWebviewClose = try! CapabilityID("ui.webview.close")
    public static let uiApprovalRequest = try! CapabilityID("ui.approval.request")
    public static let uiDialogOpenFile = try! CapabilityID("ui.dialog.open-file")
    public static let uiDialogSaveFile = try! CapabilityID("ui.dialog.save-file")

    public static let networkEgress = try! CapabilityID("network.egress")
    public static let fileRead = try! CapabilityID("file.read")
    public static let fileWrite = try! CapabilityID("file.write")

    public static let storageKVGet = try! CapabilityID("storage.kv.get")
    public static let storageKVSet = try! CapabilityID("storage.kv.set")
    public static let storageKVDelete = try! CapabilityID("storage.kv.delete")
    public static let storageKVList = try! CapabilityID("storage.kv.list")

    public static let secretsGet = try! CapabilityID("secrets.get")
    public static let secretsSet = try! CapabilityID("secrets.set")
    public static let secretsDelete = try! CapabilityID("secrets.delete")
    public static let authBiometric = try! CapabilityID("auth.biometric")

    public static let systemOpen = try! CapabilityID("system.open")
    public static let systemFrontmostApp = try! CapabilityID("system.frontmost-app")
    public static let systemSelectedText = try! CapabilityID("system.selected-text")
    public static let statusBarUpdate = try! CapabilityID("status-bar.update")
    public static let processExec = try! CapabilityID("process.exec")

    /// 全部 v1 标准能力 ID 列表。
    public static let all: [CapabilityID] = [
        clipboardRead, clipboardWrite,
        uiHud, uiToast, uiViewRender, uiViewUpdate,
        uiWebviewOpen, uiWebviewPostMessage, uiWebviewClose,
        uiApprovalRequest, uiDialogOpenFile, uiDialogSaveFile,
        networkEgress, fileRead, fileWrite,
        storageKVGet, storageKVSet, storageKVDelete, storageKVList,
        secretsGet, secretsSet, secretsDelete, authBiometric,
        systemOpen, systemFrontmostApp, systemSelectedText, statusBarUpdate,
        processExec
    ]
}

// MARK: - 跨模块能力后端接口

/// 平台能力后端可见的权威调用上下文（不依赖 PluginKernel 内部类型）。
public struct PlatformCapabilityContext: Sendable {
    public let callerPluginID: PluginID
    public let generation: GenerationID
    public let parentOperationID: OperationID
    public let childOperationID: OperationID
    public let remainingBudgetMs: Int64
    private let cancellationChecker: @Sendable () -> Bool

    public init(
        callerPluginID: PluginID,
        generation: GenerationID,
        parentOperationID: OperationID,
        childOperationID: OperationID,
        remainingBudgetMs: Int64,
        cancellationChecker: @Sendable @escaping () -> Bool
    ) {
        self.callerPluginID = callerPluginID
        self.generation = generation
        self.parentOperationID = parentOperationID
        self.childOperationID = childOperationID
        self.remainingBudgetMs = remainingBudgetMs
        self.cancellationChecker = cancellationChecker
    }

    public var isCancellationRequested: Bool { cancellationChecker() }

    public func checkCancellation() throws {
        if cancellationChecker() {
            throw PluginError.cancelled("能力后端执行已被取消", operationID: childOperationID)
        }
    }
}

/// PlatformServices 向 PluginKernel 暴露的统一能力后端协议。
public protocol PlatformCapabilityHandling: Sendable {
    func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: PlatformCapabilityContext
    ) async throws -> JSONValue
}

// MARK: - 标准能力定义目录

/// 标准能力目录：提供 CapabilityDefinition 元数据与默认副作用类别。
public enum StandardCapabilities {
    private struct Descriptor {
        let id: CapabilityID
        let purpose: String
        let effect: EffectKind
        let inputSchema: JSONSchema?
    }

    private static let objectSchema = try! JSONSchema.parse(
        .object(["type": .string("object")])
    )

    private static let descriptors: [Descriptor] = [
        Descriptor(id: StandardCapabilityID.clipboardRead, purpose: "读取系统剪贴板", effect: .pure, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.clipboardWrite, purpose: "写入系统剪贴板", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.uiHud, purpose: "显示悬浮提示 HUD", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.uiToast, purpose: "显示通知 Toast", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.uiViewRender, purpose: "渲染交互式声明视图", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.uiViewUpdate, purpose: "更新交互式声明视图", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.uiWebviewOpen, purpose: "打开宿主托管 WebView 窗口", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.uiWebviewPostMessage, purpose: "向托管 WebView 推送消息", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.uiWebviewClose, purpose: "关闭托管 WebView 窗口", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.uiApprovalRequest, purpose: "发起用户审批弹窗请求", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.uiDialogOpenFile, purpose: "显示系统打开文件对话框", effect: .pure, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.uiDialogSaveFile, purpose: "显示系统保存文件对话框", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.networkEgress, purpose: "发起受控网络请求", effect: .remoteMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.fileRead, purpose: "读取插件授权目录文件", effect: .pure, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.fileWrite, purpose: "写入插件授权目录文件", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.storageKVGet, purpose: "读取插件隔离键值存储", effect: .pure, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.storageKVSet, purpose: "写入插件隔离键值存储", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.storageKVDelete, purpose: "删除插件隔离键值存储键", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.storageKVList, purpose: "列举插件隔离键值存储键", effect: .pure, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.secretsGet, purpose: "读取插件钥匙串凭据", effect: .pure, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.secretsSet, purpose: "保存插件钥匙串凭据", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.secretsDelete, purpose: "删除插件钥匙串凭据", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.authBiometric, purpose: "请求系统生物识别验证", effect: .pure, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.systemOpen, purpose: "使用系统打开 URL 或文件", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.systemFrontmostApp, purpose: "读取当前前置应用信息", effect: .pure, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.systemSelectedText, purpose: "读取当前选中文本", effect: .pure, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.statusBarUpdate, purpose: "更新宿主状态栏标题槽", effect: .localMutation, inputSchema: objectSchema),
        Descriptor(id: StandardCapabilityID.processExec, purpose: "受控执行白名单本地可执行程序", effect: .localMutation, inputSchema: objectSchema)
    ]

    public static let allDefinitions: [CapabilityDefinition] = descriptors.map { item in
        try! CapabilityDefinition(
            capabilityID: item.id,
            purpose: item.purpose,
            inputSchema: item.inputSchema,
            outputSchema: nil,
            effect: item.effect
        )
    }

    private static let byID: [CapabilityID: CapabilityDefinition] = Dictionary(
        uniqueKeysWithValues: allDefinitions.map { ($0.capabilityID, $0) }
    )

    /// 按能力 ID 查找标准定义；未知标准能力返回 nil。
    public static func definition(for capabilityID: CapabilityID) -> CapabilityDefinition? {
        byID[capabilityID]
    }
}

// swiftlint:enable force_try
