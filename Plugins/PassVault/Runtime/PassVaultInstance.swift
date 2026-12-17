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
    private var approvalPanelController: PassVaultApprovalPanelController?
    /// 已点走审批抑制集：主窗与独立审批面板共享同一份引用（轮询唤出判定唯一数据源）。
    private let approvalDismissalTracker = PassVaultApprovalDismissalTracker()
    private let windowHotkey = PassVaultWindowHotkey()
    /// 弹窗审批常驻轮询：agent 披露请求到达时唤出窗口（窗口关着也要能点）。
    private var popupPollTask: Task<Void, Never>?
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
        try await bootstrap()
    }

    /// 激活自举体（不依赖宿主注入的 context）：activate 仅做协议转发。
    func bootstrap() async throws {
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
        if !testMode {
            windowHotkey.start { [weak self] in
                self?.toggleWindowFromHotkey()
            }
            startPopupPolling()
        }
    }

    func deactivate(reason: DeactivationReason) async {
        guard active else { return }
        active = false
        popupPollTask?.cancel()
        popupPollTask = nil
        windowHotkey.stop()
        windowController?.close()
        windowController = nil
        approvalPanelController?.close()
        approvalPanelController = nil
        approvalDismissalTracker.clear()
        bridge?.close()
        bridge = nil
        needsSetup = false
    }

    /// 常驻轮询弹窗审批注册表：主窗可见走横幅刷新，不可见且有新待办时弹独立审批面板。
    /// 查询走静态 C API（不占 dispatch 锁），与阻塞中的 resolve 并发安全。
    /// 用户已点走（失焦收起/关窗/快捷键收起，经共享 tracker 记账）的同一审批
    /// 不再自动重弹——否则点走后下一轮轮询即唤出抢焦点；出现新 ID 时才再次唤出，
    /// 手动唤窗（快捷键/open·settings 命令）在主窗 show 内清空 tracker。
    private func startPopupPolling() {
        popupPollTask?.cancel()
        popupPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { break }
                let pending = PassVaultBridge.listApprovals()
                self.approvalDismissalTracker.prune(pendingIDs: pending.map(\.id))
                if self.windowController?.isWindowVisible == true {
                    // 合并面：横幅呈现（面板不应与主窗同时可见，防御性收起）。
                    self.approvalPanelController?.hide()
                    self.windowController?.refreshPopupApprovals()
                } else if pending.contains(where: { !self.approvalDismissalTracker.isSuppressed($0.id) }) {
                    // 独立面：主窗不可见时弹小面板（不激活应用、不触发主窗 show 的清空）。
                    self.approvalPanelOrCreate().show()
                }
                self.approvalPanelController?.refreshApprovals()
            }
        }
    }

    /// 独立审批面板惰性创建（与主窗控制器同模式，停用时 close 并置空）。
    private func approvalPanelOrCreate() -> PassVaultApprovalPanelController {
        let controller = approvalPanelController
            ?? PassVaultApprovalPanelController(dismissalTracker: approvalDismissalTracker)
        approvalPanelController = controller
        return controller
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
            return setWindowHotkey(request)
        }
    }

    private func managementDescriptor() -> PluginManagementDescriptor {
        // 状态只留保险库开闭：数据目录长路径在自有窗口可看可复制，不在页内成卡；
        // 同步状态原为「只回文本」动作（无状态变化），删之——同步进行时状态行
        // 二期再进描述符。
        PluginManagementDescriptor(
            status: [
                .init(key: "vault", label: "保险库",
                      value: needsSetup ? "尚未创建" : (bridge != nil ? "已打开" : "未打开"))
            ],
            // 动作可用性按保险库状态经协议可选字段表达（宿主通用渲染禁用态）：
            // 未创建时解锁不可用（先在密码库窗口创建）；
            // 未打开时锁定/同步不可用；已打开时解锁不可用。
            actions: [
                .init(key: "unlock", title: "解锁保险库",
                      isEnabled: !needsSetup && bridge == nil,
                      disabledReason: needsSetup ? "尚未创建保险库，请先打开密码库完成创建" : "保险库已打开"),
                .init(key: "lock", title: "锁定保险库", needsConfirmation: true,
                      isEnabled: bridge != nil,
                      disabledReason: "保险库未打开",
                      confirmationMessage: "锁定后需重新解锁保险库才能访问条目，确定要锁定吗？"),
                .init(key: "syncNow", title: "立即同步",
                      isEnabled: bridge != nil,
                      disabledReason: "保险库未打开")
            ],
            hotkeys: [windowHotkeyItem()]
        )
    }

    private func windowHotkeyItem() -> PluginManagementHotkey {
        let shortcut = windowHotkey.shortcut
        let value: JSONValue = shortcut.map {
            .object(["key": .number(.int(Int64($0.key))), "modifiers": .number(.int(Int64($0.modifiers)))])
        } ?? .null
        return PluginManagementHotkey(
            key: "openWindow", title: "唤出快捷键", kind: "hotkey",
            label: shortcut?.label ?? "", value: value)
    }

    private func hotkeyInt(_ value: JSONValue?) -> Int64? {
        guard let value, case .number(let number) = value else { return nil }
        return number.intValue
    }

    private func setWindowHotkey(_ request: PluginManagementRequest) -> JSONValue {
        guard request.itemID == "openWindow" else {
            return PluginManagementDescriptor.failure("未知快捷键")
        }
        // value 缺省与 .null 均为清除；对象则按 {key, modifiers} 碳键码解析。
        let parsed: PassVaultHotkey??
        switch request.hotkeyValue {
        case nil, .null:
            parsed = .some(nil)
        case .object:
            let key = hotkeyInt(request.hotkeyValue?["key"])
            let modifiers = hotkeyInt(request.hotkeyValue?["modifiers"])
            parsed = key.flatMap { k in
                modifiers.flatMap { m in
                    (0...127).contains(k) && (0...0xFFFF).contains(m)
                        ? PassVaultHotkey(key: UInt32(k), modifiers: UInt32(m)) : nil
                }
            }
        default:
            parsed = nil
        }
        guard let parsed else {
            return PluginManagementDescriptor.failure("快捷键格式不正确")
        }
        guard windowHotkey.setShortcut(parsed) else {
            return PluginManagementDescriptor.failure("该快捷键已被占用或不适用")
        }
        return managementDescriptor().jsonValue
    }

    private func performManagementAction(_ id: String?) async throws -> JSONValue {
        let method: String
        switch id {
        case "lock": method = "lock"
        case "unlock": method = "unlock"
        case "syncNow": method = "sync_now"
        default: return PluginManagementDescriptor.failure("未知动作")
        }
        do {
            _ = try await performForHost(method: method, params: .object([:]))
            return managementDescriptor().jsonValue
        } catch let error as PluginError {
            return PluginManagementDescriptor.failure(error.message)
        }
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
        approvalPanelController?.hide()
        let controller = windowController
            ?? PassVaultWindowController(instance: self, dismissalTracker: approvalDismissalTracker)
        windowController = controller
        controller.show(selectSettingsTab: selectSettingsTab)
    }

    private func toggleWindowFromHotkey() {
        guard active else { return }
        // 快捷键唤出主窗即改走横幅处理审批（面板无记账收起）；本次为隐藏主窗时面板本不可见。
        approvalPanelController?.hide()
        let controller = windowController
            ?? PassVaultWindowController(instance: self, dismissalTracker: approvalDismissalTracker)
        windowController = controller
        controller.toggleShow()
    }

    /// 当前唤出快捷键展示标签（设置页只读展示，录制在宿主插件管理页）。
    var uiWindowHotkeyLabel: String {
        windowHotkey.shortcut?.label ?? ""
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
