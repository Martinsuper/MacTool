import AppKit
import Foundation
import PluginSDK

/// PassVault 插件实例：清单命令全部转发至 pv_ffi 桥接（pv-ipc 方法名由
/// 命令后缀连字符还原为下划线，见 PassVaultCatalog）。
/// open/settings 打开本进程窗口；保险库未打开且为其他命令时以 invalidState 拒绝。
@MainActor
final class PassVaultInstance: PluginModule, NativePlugin {
    private let manifest: PluginManifest
    private var bridge: PassVaultBridge?
    private var windowController: PassVaultWindowController?
    private var active = false
    /// vault.db 不存在（尚未建库/加入网格）时为 true，其余命令不可用。
    private var needsSetup = false
    private let testMode = ProcessInfo.processInfo.environment["MACTOOL_PLUGIN_TEST_MODE"] == "1"

    init(manifest: PluginManifest) {
        self.manifest = manifest
    }

    func register(in registrar: any PluginRegistrar) throws {
        for command in manifest.contributions.commands {
            let definition = CommandDefinition<JSONValue, JSONValue>(id: command.id,
                inputSchema: command.inputSchema, outputSchema: command.outputSchema, effect: .localMutation)
            try registrar.command(definition, handler: PassVaultCommand { [weak self] params in
                guard let self else { throw PluginError.invalidState("插件已停止") }
                return try await self.handle(commandID: command.id.rawValue, params: params)
            })
        }
    }

    func activate(context: any PluginContext) async throws {
        try Task.checkCancellation()
        if !testMode {
            try PassVaultPaths.migrateLegacyIfNeeded()
            try PassVaultPaths.ensureDirectory()
            try Task.checkCancellation()
            if FileManager.default.fileExists(atPath: PassVaultPaths.vaultPath.path) {
                PassVaultPaths.tightenPermissions()
                // 打开失败直接抛错：插件不进入激活态，由宿主呈现失败原因，
                // 而不是以一个不可用的半开状态响应命令。
                bridge = try PassVaultBridge.open(
                    vaultPath: PassVaultPaths.vaultPath.path,
                    socketPath: PassVaultPaths.socketPath.path)
                PassVaultPaths.tightenPermissions()
                needsSetup = false
            } else {
                bridge = nil
                needsSetup = true
            }
        }
        active = true
    }

    func deactivate(reason: DeactivationReason) async {
        guard active else { return }
        active = false
        windowController?.close()
        windowController = nil
        bridge?.close()
        bridge = nil
        needsSetup = false
    }

    private func handle(commandID: String, params: JSONValue) async throws -> JSONValue {
        guard active else { throw PluginError.invalidState("插件未激活") }
        let prefix = PassVaultCatalog.pluginID + "."
        // 命令 ID 中的后缀为连字符形式（平台 ID 格式不允许下划线），
        // 转发给 pv-ipc 前需还原为下划线方法名。
        let suffix = String(commandID.dropFirst(prefix.count))
        if suffix == "open" || suffix == "settings" {
            openWindow(selectSettingsTab: suffix == "settings")
            return statusJSON
        }
        if suffix == "manage" {
            return try await manage(params)
        }
        let method = PassVaultCatalog.ipcMethodName(forManifestSuffix: suffix)
        return try await performForHost(method: method, params: params)
    }

    // MARK: - 宿主管理（manage 命令）

    /// 宿主管理协议：仅状态与锁定/同步动作进宿主统一页；保险库条目 CRUD
    /// 与凭据仍只在主窗口（涉及解锁态与口令投放，宿主设置页不承载）。
    private func manage(_ params: JSONValue) async throws -> JSONValue {
        guard let request = PluginManagementRequest(json: params) else {
            return PluginManagementDescriptor.failure("管理请求缺少 operation")
        }
        switch request.operation {
        case .describe:
            return managementDescriptor().jsonValue
        case .action:
            return try await performManagementAction(request.actionID)
        case .upsert, .remove, .move:
            return PluginManagementDescriptor.failure("保险库条目请在密码库窗口中管理")
        case .setHotkey:
            return PluginManagementDescriptor.failure("未知快捷键")
        }
    }

    private func managementDescriptor() -> PluginManagementDescriptor {
        PluginManagementDescriptor(
            status: [
                .init(key: "vault", label: "保险库",
                      value: needsSetup ? "尚未创建" : (bridge != nil ? "已打开" : "未打开")),
                .init(key: "directory", label: "数据目录", value: PassVaultPaths.directory.path),
            ],
            actions: [
                .init(key: "unlock", title: "解锁保险库"),
                .init(key: "lock", title: "锁定保险库", needsConfirmation: true),
                .init(key: "syncNow", title: "立即同步"),
                .init(key: "syncStatus", title: "同步状态"),
            ]
        )
    }

    private func performManagementAction(_ id: String?) async throws -> JSONValue {
        let method: String
        switch id {
        case "lock": method = "lock"
        case "unlock": method = "unlock"
        case "syncNow": method = "sync_now"
        case "syncStatus": method = "sync_status"
        default: return PluginManagementDescriptor.failure("未知动作")
        }
        do {
            let result = try await performForHost(method: method, params: .object([:]))
            let message = id == "syncStatus" ? "同步状态：\(Self.scalarSummary(result))" : nil
            return managementDescriptor().jsonValue(message: message)
        } catch let error as PluginError {
            return PluginManagementDescriptor.failure(error.message)
        }
    }

    /// 同步状态对象 → 单行摘要（仅标量键值；非对象回退泛化文案）。
    private static func scalarSummary(_ json: JSONValue) -> String {
        guard case .object(let object) = json else { return "已获取" }
        let parts = object.keys.sorted().compactMap { key -> String? in
            switch object[key] {
            case .string(let s)?: return "\(key)=\(s)"
            case .bool(let b)?: return "\(key)=\(b)"
            case .number(let n)?: return "\(key)=\(n.intValue.map { String(Int($0)) } ?? String(n.doubleValue))"
            default: return nil
            }
        }
        return parts.isEmpty ? "已获取" : parts.joined(separator: "；")
    }

    // MARK: - UI 数据路径（供窗口经 ViewModel 调用，禁止 UI 直接持桥）

    /// UI 只读状态：保险库是否尚未创建。
    var uiNeedsSetup: Bool { needsSetup }

    /// UI 只读状态：保险库文件路径。
    var uiVaultPath: String { PassVaultPaths.vaultPath.path }

    /// UI 只读状态：守护进程 socket 路径。
    var uiSocketPath: String { PassVaultPaths.socketPath.path }

    /// 原始分发：校验激活态/桥后于后台线程调 pv_dispatch（可能等待 Touch ID 数分钟）。
    private func dispatchRaw(method: String, params: JSONValue) async throws -> JSONValue {
        guard active else { throw PluginError.invalidState("插件未激活") }
        guard let bridge else { throw PluginError.invalidState("保险库尚未打开") }
        // 桥内部锁保证与 deactivate 的 close 不竞态。
        return try await Task.detached(priority: .userInitiated) {
            try bridge.dispatch(method: method, params: params)
        }.value
    }

    /// 宿主命令路径：把桥错误映射为 invalidState 并保留错误文本。
    func performForHost(method: String, params: JSONValue) async throws -> JSONValue {
        do {
            return try await dispatchRaw(method: method, params: params)
        } catch let error as PassVaultBridgeError {
            throw PluginError.invalidState(error.description)
        }
    }

    /// UI 路径：失败以描述文本返回，不抛错（ViewModel 统一写入消息条）。
    /// Swift 的 Result 失败类型必须符合 Error，故用载体而非裸 String。
    func performForUI(method: String, params: JSONValue) async -> Result<JSONValue, PassVaultUIError> {
        do {
            return .success(try await dispatchRaw(method: method, params: params))
        } catch let error as PassVaultBridgeError {
            return .failure(PassVaultUIError(message: error.description))
        } catch let error as PluginError {
            return .failure(PassVaultUIError(message: error.message))
        } catch {
            return .failure(PassVaultUIError(message: "\(error)"))
        }
    }

    /// 建库/入网格成功后打开桥并清除“待设置”标记（已有桥先关）。
    func openBridgeAfterSetup() throws {
        try PassVaultPaths.ensureDirectory()
        bridge?.close()
        bridge = try PassVaultBridge.open(
            vaultPath: PassVaultPaths.vaultPath.path,
            socketPath: PassVaultPaths.socketPath.path)
        PassVaultPaths.tightenPermissions()
        needsSetup = false
    }

    private var statusJSON: JSONValue {
        .object([
            "feature": .string("passvault"),
            "active": .bool(active),
            "testMode": .bool(testMode),
            "needsSetup": .bool(needsSetup),
            "vaultOpen": .bool(bridge != nil),
            "processID": .number(.int(Int64(ProcessInfo.processInfo.processIdentifier)))
        ])
    }

    private func openWindow(selectSettingsTab: Bool = false) {
        let controller = windowController ?? PassVaultWindowController(instance: self)
        windowController = controller
        controller.show(selectSettingsTab: selectSettingsTab)
    }
}

private struct PassVaultCommand: CommandHandler {
    let action: @MainActor @Sendable (JSONValue) async throws -> JSONValue

    init(_ action: @escaping @MainActor @Sendable (JSONValue) async throws -> JSONValue) {
        self.action = action
    }

    func execute(_ input: JSONValue, context: any OperationContext) async throws -> JSONValue {
        try context.checkCancellation()
        return try await action(input)
    }
}

/// UI 路径失败载体：仅携带描述文本（见 performForUI）。
struct PassVaultUIError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

// 真实窗口见 PassVaultWindowController.swift（SwiftUI 主窗口）。
