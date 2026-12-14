//
// PlatformCapabilitySuite.swift
// MacTool 插件平台 · PlatformServices 模块 · Capabilities
//
// PlatformServices 全部标准能力后端的统一分发入口（design 第 4 节）：
// - 汇总剪贴板、KV、秘密/生物识别、系统、process.exec 后端，并按能力
//   路由 file.read/file.write/network.egress 到既有 FileNetwork 栈
//   （PlatformCapabilityContext → FileNetworkBackendContext 同形适配）；
// - UI 与状态栏能力（ui.* / status-bar.update）不在本模块实现真实界面，
//   经注入的 PlatformUICapabilityDelegate 闭包委托宿主装配层完成；
//   未注入委托时结构化 dependencyUnavailable，绝不伪造界面结果；
// - 本类型只依赖 PluginSDK 的 PlatformCapabilityHandling 与本模块既有
//   FileNetwork 处理器，不导入 PluginKernel / SwiftUI（模块边界）。
//

import Foundation
import PluginSDK

/// UI/状态栏能力委托：由宿主装配层（可触达 AppKit/SwiftUI）实现真实界面，
/// PlatformServices 只负责按能力分发与透传输入输出。
public typealias PlatformUICapabilityDelegate =
    @Sendable (CapabilityID, JSONValue, PlatformCapabilityContext) async throws -> JSONValue

/// PlatformServices 标准能力套件：统一 `PlatformCapabilityHandling` 分发。
public final class PlatformCapabilitySuite: PlatformCapabilityHandling, @unchecked Sendable {
    /// 剪贴板后端。
    public let clipboard: ClipboardCapabilityHandler
    /// KV 存储后端。
    public let kvStorage: KVStorageCapabilityHandler
    /// 秘密与生物识别后端。
    public let secrets: BiometricSecretsCapabilityHandler
    /// 系统能力后端。
    public let system: SystemCapabilityHandler
    /// process.exec 后端。
    public let processExec: SafeProcessExecHandler

    private let fileNetwork: FileNetworkCapabilityHandler?
    private let uiDelegate: PlatformUICapabilityDelegate?

    /// UI 与状态栏能力域集合（委托宿主装配层处理）。
    public static let uiCapabilities: [CapabilityID] = [
        StandardCapabilityID.uiHud, StandardCapabilityID.uiToast,
        StandardCapabilityID.uiViewRender, StandardCapabilityID.uiViewUpdate,
        StandardCapabilityID.uiWebviewOpen, StandardCapabilityID.uiWebviewPostMessage,
        StandardCapabilityID.uiWebviewClose, StandardCapabilityID.uiApprovalRequest,
        StandardCapabilityID.uiDialogOpenFile, StandardCapabilityID.uiDialogSaveFile,
        StandardCapabilityID.statusBarUpdate
    ]

    /// 本套件可分发的全部标准能力（权威目录全集）。
    public static let supportedCapabilities: [CapabilityID] = StandardCapabilityID.all

    /// 公开构造：逐项注入各后端；fileNetwork/uiDelegate 缺省为未装配状态。
    public init(
        clipboard: ClipboardCapabilityHandler,
        kvStorage: KVStorageCapabilityHandler,
        secrets: BiometricSecretsCapabilityHandler,
        system: SystemCapabilityHandler,
        processExec: SafeProcessExecHandler,
        fileNetwork: FileNetworkCapabilityHandler? = nil,
        uiDelegate: PlatformUICapabilityDelegate? = nil
    ) {
        self.clipboard = clipboard
        self.kvStorage = kvStorage
        self.secrets = secrets
        self.system = system
        self.processExec = processExec
        self.fileNetwork = fileNetwork
        self.uiDelegate = uiDelegate
    }

    /// 便捷装配：按注入的存储/秘密/系统缝隙与白名单提供者组装全部后端。
    public convenience init(
        dataRoot: URL,
        secretStore: any PluginSecretStore = KeychainPluginSecretStore(),
        biometric: any BiometricAuthenticating = LocalAuthBiometricAuthenticator(),
        systemService: any SystemCapabilityService = AppKitSystemCapabilityService(),
        allowedExecutablesProvider: @escaping SafeProcessExecHandler.AllowedExecutablesProvider,
        fileNetwork: FileNetworkCapabilityHandler? = nil,
        uiDelegate: PlatformUICapabilityDelegate? = nil
    ) {
        self.init(
            clipboard: ClipboardCapabilityHandler(),
            kvStorage: KVStorageCapabilityHandler(dataRoot: dataRoot),
            secrets: BiometricSecretsCapabilityHandler(store: secretStore, biometric: biometric),
            system: SystemCapabilityHandler(service: systemService),
            processExec: SafeProcessExecHandler(
                allowedExecutablesProvider: allowedExecutablesProvider
            ),
            fileNetwork: fileNetwork,
            uiDelegate: uiDelegate
        )
    }

    public func handle(
        capability: CapabilityID,
        input: JSONValue,
        context: PlatformCapabilityContext
    ) async throws -> JSONValue {
        try context.checkCancellation()
        switch capability {
        case StandardCapabilityID.clipboardRead, StandardCapabilityID.clipboardWrite:
            return try await clipboard.handle(
                capability: capability, input: input, context: context
            )
        case StandardCapabilityID.storageKVGet, StandardCapabilityID.storageKVSet,
            StandardCapabilityID.storageKVDelete, StandardCapabilityID.storageKVList:
            return try await kvStorage.handle(
                capability: capability, input: input, context: context
            )
        case StandardCapabilityID.secretsGet, StandardCapabilityID.secretsSet,
            StandardCapabilityID.secretsDelete, StandardCapabilityID.authBiometric:
            return try await secrets.handle(
                capability: capability, input: input, context: context
            )
        case StandardCapabilityID.systemOpen, StandardCapabilityID.systemFrontmostApp,
            StandardCapabilityID.systemSelectedText:
            return try await system.handle(
                capability: capability, input: input, context: context
            )
        case StandardCapabilityID.processExec:
            return try await processExec.handle(
                capability: capability, input: input, context: context
            )
        case StandardCapabilityID.fileRead, StandardCapabilityID.fileWrite,
            StandardCapabilityID.networkEgress:
            return try await handleFileNetwork(
                capability: capability, input: input, context: context
            )
        case _ where Self.uiCapabilities.contains(capability):
            return try await handleUI(
                capability: capability, input: input, context: context
            )
        default:
            throw PluginError.permissionDenied(
                "能力 \(capability.rawValue) 不属于 PlatformCapabilitySuite 分发范围",
                operationID: context.childOperationID
            )
        }
    }

    /// file.* / network.egress 路由：上下文同形转换为 FileNetwork 后端上下文。
    private func handleFileNetwork(
        capability: CapabilityID,
        input: JSONValue,
        context: PlatformCapabilityContext
    ) async throws -> JSONValue {
        guard let fileNetwork else {
            throw PluginError.dependencyUnavailable(
                "能力 \(capability.rawValue) 的文件网络后端尚未装配",
                operationID: context.childOperationID
            )
        }
        let backendContext = FileNetworkBackendContext(
            callerPluginID: context.callerPluginID,
            generation: context.generation,
            parentOperationID: context.parentOperationID,
            childOperationID: context.childOperationID,
            remainingBudgetMs: context.remainingBudgetMs,
            cancellationChecker: { context.isCancellationRequested }
        )
        return try await fileNetwork.handle(
            capability: capability, input: input, context: backendContext
        )
    }

    /// ui.* / status-bar.update 路由：委托宿主装配层界面实现。
    private func handleUI(
        capability: CapabilityID,
        input: JSONValue,
        context: PlatformCapabilityContext
    ) async throws -> JSONValue {
        guard let uiDelegate else {
            throw PluginError.dependencyUnavailable(
                "能力 \(capability.rawValue) 的 UI 委托尚未注入",
                operationID: context.childOperationID
            )
        }
        return try await uiDelegate(capability, input, context)
    }
}
