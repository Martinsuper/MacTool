//
// ExtensionHostComposition.swift
// MacTool App · PluginPlatform（宿主集成装配面）
//
// 单共享 Extension Host 的宿主装配（W2 T2.1）：
// - ExtensionHostScriptLocator 按 env → Bundle → 开发仓库相对路径定位 host.mjs；
// - HostCapabilityPermissionPolicy 基于 PluginCatalog 裁决能力批准与目的地集；
// - ExtensionHostComposition 持有唯一 SharedExtensionHostSupervisor、能力后端全链
//   （PlatformCapabilitySuite → CapabilityAuthorizationRouter → ExternalCapabilityBridge）、
//   宿主 UI 四件套与 MCP 网关，并供生产激活器复用同一监管器创建多路复用会话。
//

import AppKit
import ExtensionTransport
import Foundation
import PlatformServices
import PluginKernel
import PluginSDK
import PluginUI

// MARK: - Extension Host 脚本定位

/// 共享 Extension Host 入口脚本定位器（顺序固定，首个存在的普通文件胜出）。
enum ExtensionHostScriptLocator {
    /// 显式覆盖环境变量名。
    static let environmentVariableName = "MACTOOL_EXTENSION_HOST_SCRIPT"
    /// 仓库内开发相对路径（相对仓库根）。
    static let developmentRelativePath = "Runtime/ExtensionHost/dist/host.mjs"

    /// 按顺序展开候选路径（不做存在性校验，供诊断与测试）。
    static func candidatePaths(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main
    ) -> [URL] {
        var paths: [URL] = []
        if let raw = environment[environmentVariableName], !raw.isEmpty {
            paths.append(URL(fileURLWithPath: raw))
        }
        if let bundled = bundle.url(forResource: "host", withExtension: "mjs") {
            paths.append(bundled)
        }
        if let bundled = bundle.url(forResource: "host", withExtension: "mjs", subdirectory: "dist") {
            paths.append(bundled)
        }
        paths.append(contentsOf: developmentCandidatePaths(bundle: bundle))
        return paths
    }

    /// 开发仓库相对路径候选：bundle 祖先链、当前目录、本文件源码祖先链依次向上查找。
    private static func developmentCandidatePaths(bundle: Bundle) -> [URL] {
        var bases: [URL] = []
        var cursor = bundle.bundleURL
        while cursor.path != "/" {
            bases.append(cursor)
            cursor = cursor.deletingLastPathComponent()
        }
        bases.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))
        var source = URL(fileURLWithPath: #filePath, isDirectory: false)
        for _ in 0..<6 {
            bases.append(source)
            source = source.deletingLastPathComponent()
        }
        return bases.map { $0.appendingPathComponent(developmentRelativePath) }
    }

    /// 定位首个存在的普通文件；全部不存在时返回 nil。
    static func locate(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main,
        fileManager: FileManager = .default
    ) -> URL? {
        candidatePaths(environment: environment, bundle: bundle).first { url in
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
    }
}

// MARK: - 宿主能力授权策略

/// 基于 PluginCatalog 的系统授权策略：清单已声明（且未被管理存储显式停用）的
/// 能力予以放行；process.exec 的目的地集取清单声明本身；可选覆盖闭包供测试注入。
final class HostCapabilityPermissionPolicy: SystemPermissionPolicy, @unchecked Sendable {
    /// 单项批准覆盖：返回 nil 表示沿用清单裁决。
    typealias ApprovalOverride = @Sendable (CapabilityID, PluginID) async -> Bool?
    /// 目的地集覆盖：返回 nil 表示无目的地限制（须配合外层非 nil 覆盖才有意义）。
    typealias DestinationsOverride = @Sendable (CapabilityID, PluginID) async -> Set<String>?

    private let catalog: PluginCatalog
    private let managementStore: PluginManagementStore?
    private let approvalOverride: ApprovalOverride?
    private let destinationsOverride: DestinationsOverride?
    private let lock = NSLock()
    private var revocationHandlers: [@Sendable (CapabilityID) -> Void] = []

    init(
        catalog: PluginCatalog,
        managementStore: PluginManagementStore? = nil,
        approvalOverride: ApprovalOverride? = nil,
        destinationsOverride: DestinationsOverride? = nil
    ) {
        self.catalog = catalog
        self.managementStore = managementStore
        self.approvalOverride = approvalOverride
        self.destinationsOverride = destinationsOverride
    }

    /// 清单声明且未显式停用即批准；覆盖闭包的非 nil 结果优先。
    func isApproved(_ capability: CapabilityID, for caller: PluginID) async -> Bool {
        if let approvalOverride, let verdict = await approvalOverride(capability, caller) {
            return verdict
        }
        guard let manifest = catalog.manifest(for: caller),
            manifest.capabilities.contains(where: { $0.id == capability }) else {
            return false
        }
        if let managementStore, let record = try? managementStore.record(for: caller), !record.enabledIntent {
            return false
        }
        return true
    }

    /// process.exec 返回清单声明的目的地白名单；其余能力无目的地限制。
    func approvedDestinations(for capability: CapabilityID, caller: PluginID) async -> Set<String>? {
        if let destinationsOverride {
            return await destinationsOverride(capability, caller)
        }
        guard capability == StandardCapabilityID.processExec,
            let manifest = catalog.manifest(for: caller),
            let declaration = manifest.capabilities.first(where: { $0.id == capability }) else {
            return nil
        }
        return Set(declaration.destinations)
    }

    /// 登记撤回回调（路由订阅在途子操作级联收敛）。
    func registerRevocationHandler(_ handler: @escaping @Sendable (CapabilityID) -> Void) async {
        lock.withLock { revocationHandlers.append(handler) }
    }

    /// 触发撤回：通知全部已登记处理器（测试与系统权限变更入口）。
    func revoke(_ capability: CapabilityID) {
        lock.lock()
        let handlers = revocationHandlers
        lock.unlock()
        for handler in handlers { handler(capability) }
    }
}

// MARK: - 弱引用盒（解耦装配期循环引用）

/// 装配期弱引用盒：suite 委托与 MCP 执行器在 composition 构造完成前创建，
/// 经盒在构造尾部回填 self，避免初始化期强捕获与循环引用。
private final class ExtensionHostCompositionBox: @unchecked Sendable {
    weak var composition: ExtensionHostComposition?
}

// MARK: - 宿主装配

/// 单共享 Extension Host 宿主装配：监管器、能力全链、宿主 UI 四件套与 MCP 网关。
@MainActor
final class ExtensionHostComposition {
    /// 测试注入选项（宿主脚本/Node/剪贴板/策略/MCP socket/面板呈现）。
    struct Options {
        var hostScriptPath: String?
        var nodeExecutableURL: URL?
        /// 内置 Node 路径注入（nil 时取缺省捆绑位置，见 defaultBundledNodePath）。
        var bundledNodePath: String?
        var clipboardAdapter: (any ClipboardPasteboardAdapter)?
        var permissionPolicy: (any SystemPermissionPolicy)?
        var mcpSocketPath: String?
        var presentsPanels: Bool = true
        /// 额外注入 Extension Host 子进程的环境变量（供隔离测试/多插件并存）。
        var additionalEnvironment: [String: String] = [:]
        /// 插件秘密存储注入（缺省为真实钥匙串；测试注入内存替身避免钥匙串弹窗）。
        var secretStore: (any PluginSecretStore)?
        /// 生物识别注入（缺省为 LocalAuthentication；测试注入固定结果替身）。
        var biometricAuthenticator: (any BiometricAuthenticating)?
    }

    let catalog: PluginCatalog
    let platformDirectory: URL
    let sessionID: SessionID
    /// 唯一共享 Extension Host 监管器（懒启动单 Node 子进程）。
    let supervisor: SharedExtensionHostSupervisor
    /// 生效的系统授权策略（注入优先，否则清单策略）。
    let permissionPolicy: any SystemPermissionPolicy
    let capabilityRegistry: CapabilityBackendRegistry
    let capabilitySuite: PlatformCapabilitySuite
    let capabilityRouter: CapabilityAuthorizationRouter
    let capabilityBridge: ExternalCapabilityBridge
    let commandPaletteModel: CommandPaletteModel
    let commandPaletteController: CommandPalettePanelController
    let hudPresenter: HUDPresenter
    let approvalController: HostApprovalPanelController
    let uiResponder: ExtensionHostUIResponder
    let mcpRegistry: MCPGatewayRegistry
    let mcpServer: MCPGatewayServer
    /// 注入监管器的捆绑 Node 路径（缺省 Contents/Resources/runtime/node）。
    let bundledNodePath: String?
    /// 是否真实呈现宿主面板（无头测试模式为 false：建窗登记但不前置）。
    let presentsPanels: Bool
    /// 插件热键自定义覆盖持久化存储（`<dataDir>/extension-host-hotkeys.json`）。
    let hotkeyOverridesStore: ExtensionHostHotkeyOverridesStore
    /// 插件热键注册表（随命令面板刷新同步，运行时服务启动时挂载监听）。
    let hotkeyRegistry: ExtensionHostHotkeyRegistry

    /// 命令执行器（平台在宿主创建后注入 host.invokeCommand；激活器先行注入兜底）。
    var commandExecutor: MCPGatewayCommandExecutor?
    /// 状态栏更新回调（AppDelegate 注入；未注入时仅回执 updated）。
    var statusBarUpdateHandler: (@MainActor (JSONValue) -> Void)?
    /// 当前代次提供者（激活器注入至协调器；热重载同代次重导入使用）。
    var currentGenerationProvider: (@MainActor (PluginID) -> GenerationID?)?
    /// 插件 ID → webviewRoot 绝对 URL 表（统一 PluginSchemeHandler 注册源）。
    private(set) var webViewRoots: [String: URL] = [:]

    private let managementStore: PluginManagementStore
    private var extensionHostSessions: [PluginID: MultiplexedPluginSessionAdapter] = [:]
    private var trackedGenerations: [PluginID: GenerationID] = [:]
    private var runtimeServicesStarted = false

    /// 缺省捆绑 Node 位置：<Bundle>/Resources/runtime/node（发行版可选内置，
    /// 不存在时 NodeRuntimeLocator 自动回落环境变量与 Homebrew 路径）。
    static func defaultBundledNodePath(bundle: Bundle = .main) -> String? {
        bundle.resourceURL?.appendingPathComponent("runtime/node").path
    }

    /// 解析生效的宿主脚本路径（注入 → 定位器 → 开发相对路径字面量）。
    static func resolvedHostScriptPath(_ injected: String?) -> String {
        if let injected, !injected.isEmpty { return injected }
        if let located = ExtensionHostScriptLocator.locate() { return located.path }
        return ExtensionHostScriptLocator.developmentRelativePath
    }

    /// 组装共享监管器与能力全链、UI 四件套及 MCP 网关（不启动任何进程/监听）。
    ///
    /// - Throws: 监管器构造失败（有界 stderr 缓冲创建失败）时透传。
    init(
        catalog: PluginCatalog,
        platformDirectory: URL,
        managementStore: PluginManagementStore,
        operations: OperationCoordinator,
        sessionID: SessionID,
        options: Options = Options()
    ) throws {
        self.catalog = catalog
        self.platformDirectory = platformDirectory
        self.managementStore = managementStore
        self.sessionID = sessionID
        let resolvedBundledNodePath = options.bundledNodePath ?? Self.defaultBundledNodePath()
        self.bundledNodePath = resolvedBundledNodePath
        self.presentsPanels = options.presentsPanels
        self.supervisor = try SharedExtensionHostSupervisor(
            nodeExecutableURL: options.nodeExecutableURL,
            bundledNodePath: resolvedBundledNodePath,
            hostScriptPath: Self.resolvedHostScriptPath(options.hostScriptPath),
            hostSessionID: sessionID,
            additionalEnvironment: options.additionalEnvironment
        )
        let policy: any SystemPermissionPolicy = options.permissionPolicy
            ?? HostCapabilityPermissionPolicy(catalog: catalog, managementStore: managementStore)
        self.permissionPolicy = policy

        let coordinatorBox = ExtensionHostCompositionBox()
        let clipboardHandler = ClipboardCapabilityHandler(
            pasteboard: options.clipboardAdapter ?? NSPasteboardClipboardAdapter()
        )
        let suite = PlatformCapabilitySuite(
            clipboard: clipboardHandler,
            kvStorage: KVStorageCapabilityHandler(
                dataRoot: platformDirectory.appendingPathComponent("kv", isDirectory: true)
            ),
            secrets: BiometricSecretsCapabilityHandler(
                store: options.secretStore ?? KeychainPluginSecretStore(),
                biometric: options.biometricAuthenticator ?? LocalAuthBiometricAuthenticator()
            ),
            system: SystemCapabilityHandler(),
            processExec: SafeProcessExecHandler(
                allowedExecutablesProvider: { pluginID in
                    SafeProcessExecHandler.allowedExecutables(from: catalog.manifest(for: pluginID))
                }
            ),
            fileNetwork: nil,
            uiDelegate: { capability, input, context in
                try await Task { @MainActor in
                    guard let host = coordinatorBox.composition else {
                        throw PluginError.dependencyUnavailable("宿主 Extension Host 装配已释放")
                    }
                    return try await host.uiResponder.handle(
                        capability: capability, input: input, callerPluginID: context.callerPluginID
                    )
                }.value
            }
        )
        self.capabilitySuite = suite
        let registry = CapabilityBackendRegistry()
        PlatformCapabilityBackendAdapter.register(suite, into: registry)
        self.capabilityRegistry = registry
        let router = CapabilityAuthorizationRouter(
            catalog: catalog,
            operations: operations,
            sessionID: sessionID,
            operationIDFactory: { try CommandRouter.hostGeneratedOperationID() },
            systemPolicy: policy,
            backends: registry
        )
        self.capabilityRouter = router
        self.capabilityBridge = ExternalCapabilityBridge(router: router)

        let model = CommandPaletteModel(
            entries: [],
            onInvokeEntry: { [coordinatorBox] entry in
                await coordinatorBox.composition?.invokeCommandPaletteEntry(entry)
            },
            onEvent: { [coordinatorBox] event in
                coordinatorBox.composition?.handleCommandPaletteEvent(event)
            }
        )
        self.commandPaletteModel = model
        self.commandPaletteController = CommandPalettePanelController(model: model)
        self.hudPresenter = HUDPresenter(presentsPanel: options.presentsPanels)
        self.approvalController = HostApprovalPanelController(presentsPanel: options.presentsPanels)
        self.uiResponder = ExtensionHostUIResponder()
        let store = managementStore
        let mcpRegistry = MCPGatewayRegistry(catalog: catalog) { pluginID in
            (try? store.record(for: pluginID))?.enabledIntent ?? false
        }
        self.mcpRegistry = mcpRegistry
        self.mcpServer = MCPGatewayServer(
            socketPath: options.mcpSocketPath
                ?? platformDirectory.appendingPathComponent("mcp.sock").path,
            registry: mcpRegistry,
            executor: { pluginID, commandID, input in
                try await Task { @MainActor in
                    guard let host = coordinatorBox.composition,
                        let executor = host.commandExecutor else {
                        throw PluginError.invalidState("宿主命令执行器尚未装配")
                    }
                    return try await executor(pluginID, commandID, input)
                }.value
            }
        )

        let overridesStore = ExtensionHostHotkeyOverridesStore(
            fileURL: platformDirectory.appendingPathComponent("extension-host-hotkeys.json")
        )
        self.hotkeyOverridesStore = overridesStore
        self.hotkeyRegistry = ExtensionHostHotkeyRegistry(overridesStore: overridesStore)
        coordinatorBox.composition = self
        uiResponder.host = self
        hotkeyRegistry.onInvoke = { [coordinatorBox] pluginID, commandID in
            guard let host = coordinatorBox.composition, let executor = host.commandExecutor else { return }
            _ = try? await executor(pluginID, commandID, .object([:]))
        }
        approvalController.onDecision = { [weak uiResponder] id, decision in
            uiResponder?.resumeApproval(id: id, decision: decision)
        }
        Task { await router.observeRevocations() }
    }

    // MARK: 会话工厂与热重载

    /// 为单个 extensionHost 插件创建多路复用会话（复用唯一共享监管器）。
    func makeExtensionHostSession(pluginID: PluginID) throws -> MultiplexedPluginSessionAdapter {
        guard let manifest = catalog.manifest(for: pluginID),
            case .extensionHost(let execution) = manifest.execution else {
            throw PluginError.invalidState("非 Extension Host 插件不应建立多路复用会话：\(pluginID.rawValue)")
        }
        let packageDirectory = PluginPlatformPackageLayout.packageDirectory(
            platformDirectory: platformDirectory, pluginID: pluginID, version: manifest.version
        )
        _ = PluginPlatformPackageLayout.updateCurrentSymlink(
            platformDirectory: platformDirectory, pluginID: pluginID, version: manifest.version
        )
        let dataDirectory = platformDirectory
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
            .appendingPathComponent("data", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let adapter = MultiplexedPluginSessionAdapter(
            sessionID: sessionID,
            descriptor: MultiplexedPluginSessionDescriptor(
                pluginID: pluginID,
                pluginVersion: manifest.version,
                entryPath: execution.entry,
                packageDir: packageDirectory.path,
                dataDir: dataDirectory.path,
                webviewRoot: execution.webviewRoot
            ),
            transport: supervisor
        )
        extensionHostSessions[pluginID] = adapter
        refreshWebViewRoots()
        return adapter
    }

    /// 记录插件当前激活代次（激活器在协调器激活成功后回填，供热重载兜底）。
    func noteActiveGeneration(pluginID: PluginID, generation: GenerationID) {
        trackedGenerations[pluginID] = generation
    }

    /// 会话结束回收记录（停用后热重载不可达，直到下次激活重建会话）。
    func noteSessionEnded(pluginID: PluginID) {
        extensionHostSessions.removeValue(forKey: pluginID)
        trackedGenerations.removeValue(forKey: pluginID)
        refreshCommandPalette()
    }

    /// 开发热重载：同代次调用会话 reload（Node 侧以代次查询强制全新导入），
    /// 并刷新命令面板/WebView 根映射（MCP 注册表实时读目录，无需重建）。
    func reloadExtensionHostPlugin(pluginID: PluginID) async throws {
        guard let manifest = catalog.manifest(for: pluginID),
            case .extensionHost = manifest.execution else {
            throw PluginError.invalidState("插件不是 Extension Host 类型，拒绝热重载：\(pluginID.rawValue)")
        }
        guard let adapter = extensionHostSessions[pluginID] else {
            throw PluginError.invalidState("插件会话不存在，无法热重载（尚未激活）：\(pluginID.rawValue)")
        }
        guard let generation = currentGenerationProvider?(pluginID) ?? trackedGenerations[pluginID] else {
            throw PluginError.invalidState("插件当前代次未知，无法热重载：\(pluginID.rawValue)")
        }
        let granted: [JSONValue] = manifest.capabilities.map {
            .object(["capabilityID": .string($0.id.rawValue)])
        }
        _ = try await adapter.reload(generation: generation, grantedCapabilities: granted)
        trackedGenerations[pluginID] = generation
        refreshCommandPalette()
        refreshWebViewRoots()
    }

    /// 刷新 webviewRoot 表：每个 extensionHost 插件的包内根目录绝对 URL。
    func refreshWebViewRoots() {
        var roots: [String: URL] = [:]
        for manifest in catalog.allManifests {
            guard case .extensionHost(let execution) = manifest.execution,
                let webviewRoot = execution.webviewRoot else { continue }
            let packageDirectory = PluginPlatformPackageLayout.packageDirectory(
                platformDirectory: platformDirectory, pluginID: manifest.id, version: manifest.version
            )
            roots[manifest.id.rawValue] = packageDirectory.appendingPathComponent(webviewRoot)
        }
        webViewRoots = roots
    }

    /// extHost 入站 UI 更新：回推视图到活跃交互容器（命令面板视图栈）。
    func handleInboundUIUpdate(_ payload: JSONValue, pluginID: PluginID) throws -> JSONValue {
        guard case .object(let object) = payload,
            case .string(let viewSessionID)? = object["viewSessionID"],
            let viewJSON = object["view"] else {
            throw PluginError.invalidState("ui.view.update 入站参数不可解析")
        }
        let view: InteractiveUIView
        do {
            view = try InteractiveUIView(json: viewJSON, path: .root)
        } catch {
            throw PluginError.invalidState("ui.view.update 视图不可解析")
        }
        uiResponder.applyView(view, sessionID: viewSessionID, pluginID: pluginID)
        return .object(["ok": .bool(true)])
    }

    // MARK: 命令面板

    /// 按管理存储启用意图汇总已启用插件命令并刷新面板条目与 WebView 根。
    func refreshCommandPalette() {
        let enabledIDs = Set(
            ((try? managementStore.allRecords()) ?? []).filter(\.enabledIntent).map(\.pluginID)
        )
        var entries: [CommandPaletteEntry] = []
        for manifest in catalog.allManifests where enabledIDs.contains(manifest.id) {
            for command in manifest.contributions.commands {
                entries.append(.pluginCommand(
                    title: command.title,
                    subtitle: command.subtitle,
                    keywords: command.keywords,
                    pluginID: manifest.id.rawValue,
                    pluginName: manifest.name,
                    commandID: command.id.rawValue
                ))
            }
        }
        commandPaletteModel.setEntries(entries)
        hotkeyRegistry.refresh(catalog: catalog, enabledPluginIDs: enabledIDs)
        refreshWebViewRoots()
    }

    /// 展示命令面板（先刷新目录再前置）。
    func showCommandPalette() {
        refreshCommandPalette()
        commandPaletteController.show()
    }

    /// 切换命令面板展示。
    func toggleCommandPalette() {
        if commandPaletteController.isVisible {
            commandPaletteController.hide()
        } else {
            showCommandPalette()
        }
    }

    /// 面板条目确认回调：经宿主命令执行器执行（空参对象）。
    func invokeCommandPaletteEntry(_ entry: CommandPaletteEntry) async {
        guard let rawPluginID = entry.pluginID, let rawCommandID = entry.commandID,
            let pluginID = try? PluginID(rawPluginID), let commandID = try? CommandID(rawCommandID),
            let executor = commandExecutor else { return }
        _ = try? await executor(pluginID, commandID, .object([:]))
    }

    /// 面板交互事件回调：转发回当前视图归属插件的 UI 事件入口，回推视图刷新面板。
    func handleCommandPaletteEvent(_ event: InteractiveUIEvent) {
        guard let view = commandPaletteModel.currentView,
            let pluginID = uiResponder.activeViewOrigins[view.id],
            let adapter = extensionHostSessions[pluginID] else { return }
        let sessionID = view.id
        Task { [adapter] in
            guard let result = try? await adapter.sendUIEvent(viewSessionID: sessionID, event: event),
                let newView = result.view else { return }
            uiResponder.applyView(newView, sessionID: sessionID, pluginID: pluginID)
            commandPaletteModel.replaceTopView(newView)
        }
    }

    // MARK: 运行时服务生命周期

    /// 幂等启动运行时服务（插件热键监听 + MCP 网关监听；失败仅记一行脱敏日志）。
    func startRuntimeServicesIfNeeded() {
        hotkeyRegistry.installMonitorsIfNeeded()
        guard !runtimeServicesStarted else { return }
        do {
            try mcpServer.start()
            runtimeServicesStarted = true
        } catch {
            NSLog("MacTool extension host composition: MCP gateway unavailable")
        }
    }

    /// 优雅停机：停 MCP、收起宿主 UI、关闭全部托管 WebView 并同步关闭共享监管器。
    func shutdown() async {
        hotkeyRegistry.removeAllMonitors()
        mcpServer.stop()
        runtimeServicesStarted = false
        hudPresenter.hide()
        commandPaletteController.hide()
        approvalController.reset()
        uiResponder.closeAllWebViews()
        await supervisor.shutdown(gracePeriodMs: 2_000)
    }
}

// MARK: - UI 能力响应器

/// ui.* / status-bar.update 能力到宿主 UI 容器的路由（由 PlatformCapabilitySuite 委托）。
@MainActor
final class ExtensionHostUIResponder {
    weak var host: ExtensionHostComposition?
    /// 活跃交互视图（viewSessionID → 视图）与归属插件。
    private(set) var activeViews: [String: InteractiveUIView] = [:]
    private(set) var activeViewOrigins: [String: PluginID] = [:]
    /// 托管 WebView 窗口管理表（windowID → 控制器）。
    private(set) var webViewControllers: [String: ManagedWebViewPanelController] = [:]
    private var approvalContinuations: [String: CheckedContinuation<ApprovalDecision, Never>] = [:]

    /// 渲染/更新活跃视图：登记归属并推入/替换命令面板视图栈。
    func applyView(
        _ view: InteractiveUIView, sessionID: String, pluginID: PluginID?,
        presentsPanelIfEnabled: Bool = false
    ) {
        let isUpdate = activeViews[sessionID] != nil
        activeViews[sessionID] = view
        if let pluginID { activeViewOrigins[sessionID] = pluginID }
        guard let model = host?.commandPaletteModel else { return }
        if isUpdate {
            model.replaceTopView(view)
        } else {
            model.pushView(view)
        }
        if presentsPanelIfEnabled, host?.presentsPanels == true {
            host?.commandPaletteController.show()
        }
    }

    /// 关闭并清空全部托管 WebView 窗口。
    func closeAllWebViews() {
        let controllers = Array(webViewControllers.values)
        webViewControllers.removeAll()
        for controller in controllers { controller.close() }
    }

    /// 统一 UI 能力入口（suite 委托至此；caller 为宿主权威身份）。
    func handle(capability: CapabilityID, input: JSONValue, callerPluginID: PluginID) async throws -> JSONValue {
        switch capability {
        case StandardCapabilityID.uiHud: return try handleHUD(input: input)
        case StandardCapabilityID.uiToast: return try handleToast(input: input)
        case StandardCapabilityID.uiViewRender: return try handleViewRender(input: input, caller: callerPluginID)
        case StandardCapabilityID.uiViewUpdate: return try handleViewUpdate(input: input, caller: callerPluginID)
        case StandardCapabilityID.uiWebviewOpen: return try handleWebViewOpen(input: input, caller: callerPluginID)
        case StandardCapabilityID.uiWebviewPostMessage: return try handleWebViewPostMessage(input: input)
        case StandardCapabilityID.uiWebviewClose: return try handleWebViewClose(input: input)
        case StandardCapabilityID.uiApprovalRequest: return try await handleApproval(input: input)
        case StandardCapabilityID.uiDialogOpenFile: return try handleOpenFileDialog(input: input)
        case StandardCapabilityID.uiDialogSaveFile: return try handleSaveFileDialog(input: input)
        case StandardCapabilityID.statusBarUpdate:
            host?.statusBarUpdateHandler?(input)
            return .object(["updated": .bool(true)])
        default:
            throw PluginError.permissionDenied("能力 \(capability.rawValue) 不属于宿主 UI 路由范围")
        }
    }

    // MARK: 输出构造助手

    private func objectInput(_ input: JSONValue, capability: CapabilityID) throws -> [String: JSONValue] {
        guard case .object(let object) = input else {
            throw PluginError.invalidState("能力 \(capability.rawValue) 输入必须为对象")
        }
        return object
    }

    private func stringField(_ object: [String: JSONValue], _ key: String) -> String? {
        if case .string(let value)? = object[key] { return value }
        return nil
    }

    private func boolField(_ object: [String: JSONValue], _ key: String) -> Bool? {
        if case .bool(let value)? = object[key] { return value }
        return nil
    }

    private func intField(_ object: [String: JSONValue], _ key: String) -> Int? {
        switch object[key] {
        case .number(.int(let value)): return Int(value)
        case .number(.double(let value)): return Int(value)
        default: return nil
        }
    }

    // MARK: 各能力处理

    private func handleHUD(input: JSONValue) throws -> JSONValue {
        let object = try objectInput(input, capability: StandardCapabilityID.uiHud)
        guard let message = stringField(object, "message"), !message.isEmpty else {
            throw PluginError.invalidState("能力 ui.hud 缺少 message")
        }
        let duration = min(max(intField(object, "durationMs") ?? 1800, 200), 10_000)
        host?.hudPresenter.show(HUDMessageSpec(
            message: message, icon: stringField(object, "icon"), durationMs: duration
        ))
        return .object(["shown": .bool(true)])
    }

    private func handleToast(input: JSONValue) throws -> JSONValue {
        let object = try objectInput(input, capability: StandardCapabilityID.uiToast)
        guard let title = stringField(object, "title"), !title.isEmpty else {
            throw PluginError.invalidState("能力 ui.toast 缺少 title")
        }
        let message = stringField(object, "message").map { ": \($0)" } ?? ""
        host?.hudPresenter.show(message: title + message, durationMs: 2500)
        return .object(["shown": .bool(true)])
    }

    private func handleViewRender(input: JSONValue, caller: PluginID) throws -> JSONValue {
        let object = try objectInput(input, capability: StandardCapabilityID.uiViewRender)
        guard let viewJSON = object["view"] else {
            throw PluginError.invalidState("能力 ui.view.render 缺少 view")
        }
        let view = try decodedView(viewJSON)
        let sessionID = stringField(object, "viewSessionID") ?? view.id
        applyView(view, sessionID: sessionID, pluginID: caller, presentsPanelIfEnabled: true)
        return .object(["viewSessionID": .string(sessionID)])
    }

    private func handleViewUpdate(input: JSONValue, caller: PluginID) throws -> JSONValue {
        let object = try objectInput(input, capability: StandardCapabilityID.uiViewUpdate)
        guard let viewJSON = object["view"] else {
            throw PluginError.invalidState("能力 ui.view.update 缺少 view")
        }
        let view = try decodedView(viewJSON)
        let sessionID = stringField(object, "viewSessionID") ?? view.id
        applyView(view, sessionID: sessionID, pluginID: caller)
        return .object(["updated": .bool(true)])
    }

    private func decodedView(_ json: JSONValue) throws -> InteractiveUIView {
        do {
            return try InteractiveUIView(json: json, path: .root)
        } catch {
            throw PluginError.invalidState("交互视图不可解析")
        }
    }

    /// 打开规格解析：调用方显式字段优先，缺省按 viewID 从清单 contributions.views 继承，
    /// 再回落宿主内置默认（960x680/standard/不可钉）。
    private func resolvedWebViewSpec(
        object: [String: JSONValue], caller: PluginID, viewID: String
    ) -> ManagedWebViewOpenSpec {
        let contribution = host?.catalog.manifest(for: caller)?.contributions.views
            .first { $0.id == viewID }
        let window = contribution?.window
        let style = stringField(object, "style").flatMap(ViewWindowStyle.init(rawValue:))
            ?? window?.style ?? .standard
        return ManagedWebViewOpenSpec(
            viewID: viewID,
            title: stringField(object, "title") ?? contribution?.title,
            entry: stringField(object, "entry") ?? contribution?.entry,
            width: min(max(intField(object, "width") ?? window?.width ?? 960, 200), 3840),
            height: min(max(intField(object, "height") ?? window?.height ?? 680, 160), 2160),
            style: style,
            pinnable: boolField(object, "pinnable") ?? window?.pinnable ?? false
        )
    }

    /// 同 windowID 复用已打开窗口：更新标题、入口变化时加载新页并前置（不重复建窗）。
    private func reuseWebView(
        _ controller: ManagedWebViewPanelController,
        spec: ManagedWebViewOpenSpec, host: ExtensionHostComposition
    ) {
        if let title = spec.title { controller.managedWindow.title = title }
        if spec.entry != controller.spec.entry { controller.load(entry: spec.entry) }
        if host.presentsPanels { controller.show() }
    }

    private func handleWebViewOpen(input: JSONValue, caller: PluginID) throws -> JSONValue {
        let object = try objectInput(input, capability: StandardCapabilityID.uiWebviewOpen)
        guard let viewID = stringField(object, "viewID"), !viewID.isEmpty else {
            throw PluginError.invalidState("能力 ui.webview.open 缺少 viewID")
        }
        guard let host else {
            throw PluginError.dependencyUnavailable("宿主 Extension Host 装配不可用")
        }
        let spec = resolvedWebViewSpec(object: object, caller: caller, viewID: viewID)
        let requestedWindowID = stringField(object, "windowID")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let windowID = requestedWindowID.flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(caller.rawValue)/\(viewID)"
        if let existing = webViewControllers[windowID] {
            reuseWebView(existing, spec: spec, host: host)
            return .object(["windowID": .string(windowID)])
        }
        let controller = ManagedWebViewPanelController(
            spec: spec,
            pluginID: caller.rawValue,
            schemeRoots: host.webViewRoots
        )
        controller.onInvoke = { [weak self, weak host] commandID, argsJSON in
            guard let self, let host else { return nil }
            return await self.invokeFromWebView(
                host: host, pluginID: caller, commandID: commandID, argsJSON: argsJSON
            )
        }
        controller.onDialog = { [weak self] kind, optionsJSON in
            await self?.dialogFromWebView(kind: kind, optionsJSON: optionsJSON, caller: caller) ?? nil
        }
        controller.onClose = { [weak self] in
            self?.webViewControllers.removeValue(forKey: windowID)
        }
        webViewControllers[windowID] = controller
        if host.presentsPanels { controller.show() }
        controller.load(entry: spec.entry)
        return .object(["windowID": .string(windowID)])
    }

    /// WebView 结构化错误信封（插件侧桥接层据此还原可读错误文案）。
    private static func encodedWebViewError(_ message: String) -> String {
        StrictJSON.encodeString(.object(["__mactoolBridgeError": .string(message)]))
    }

    /// WebView invoke 转发：解析命令 ID（全量或后缀）后经宿主执行器执行并编码结果。
    internal func invokeFromWebView(
        host: ExtensionHostComposition, pluginID: PluginID, commandID: String, argsJSON: String?
    ) async -> String? {
        guard let resolved = resolveWebViewCommand(pluginID: pluginID, raw: commandID) else {
            return Self.encodedWebViewError("未知或无权限的插件命令：\(commandID)")
        }
        guard let executor = host.commandExecutor else {
            return Self.encodedWebViewError("宿主命令执行器尚未就绪")
        }
        let input: JSONValue
        if let argsJSON, !argsJSON.isEmpty,
            let parsed = try? StrictJSON.parse(Data(argsJSON.utf8)) {
            input = parsed
        } else {
            input = .object([:])
        }
        do {
            let output = try await executor(pluginID, resolved, input)
            return StrictJSON.encodeString(output)
        } catch {
            let raw = (error as? PluginError)?.message ?? error.localizedDescription
            let message = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "命令执行失败" : raw
            return Self.encodedWebViewError(message)
        }
    }

    /// 命令解析：先按全量 CommandID 查目录，再按插件内后缀拼全量查目录（须归属一致）。
    private func resolveWebViewCommand(pluginID: PluginID, raw: String) -> CommandID? {
        let catalog = host?.catalog
        for candidate in [raw, "\(pluginID.rawValue).\(raw)"] {
            guard let commandID = try? CommandID(candidate),
                catalog?.command(for: commandID)?.pluginID == pluginID else { continue }
            return commandID
        }
        return nil
    }

    private func handleWebViewPostMessage(input: JSONValue) throws -> JSONValue {
        let object = try objectInput(input, capability: StandardCapabilityID.uiWebviewPostMessage)
        guard let windowID = stringField(object, "windowID"),
            let event = stringField(object, "event"), !event.isEmpty else {
            throw PluginError.invalidState("能力 ui.webview.post-message 缺少 windowID/event")
        }
        guard let controller = webViewControllers[windowID] else {
            return .object(["delivered": .bool(false)])
        }
        let payloadJSON = object["payload"].map(StrictJSON.encodeString) ?? ""
        controller.pushEvent(event, payloadJSON: payloadJSON)
        return .object(["delivered": .bool(true)])
    }

    private func handleWebViewClose(input: JSONValue) throws -> JSONValue {
        let object = try objectInput(input, capability: StandardCapabilityID.uiWebviewClose)
        guard let windowID = stringField(object, "windowID") else {
            throw PluginError.invalidState("能力 ui.webview.close 缺少 windowID")
        }
        guard let controller = webViewControllers.removeValue(forKey: windowID) else {
            return .object(["closed": .bool(false)])
        }
        controller.close()
        return .object(["closed": .bool(true)])
    }

    // MARK: 审批与对话框

    private func handleApproval(input: JSONValue) async throws -> JSONValue {
        guard let host else {
            throw PluginError.dependencyUnavailable("宿主 Extension Host 装配不可用")
        }
        let spec = try approvalSpec(input: input)
        let id = "approval-\(UUID().uuidString)"
        let decision: ApprovalDecision = await withCheckedContinuation { continuation in
            approvalContinuations[id] = continuation
            host.approvalController.submit(id: id, spec: spec)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(spec.timeoutSeconds) * 1_000_000_000)
                _ = self?.host?.approvalController.tick(now: Date())
            }
        }
        var output: [String: JSONValue] = ["approved": .bool(decision.approved)]
        if let reason = decision.reason { output["reason"] = .string(reason) }
        return .object(output)
    }

    /// 审批决议回调（宿主控制器 onDecision 转发）：唤醒等待的能力请求。
    func resumeApproval(id: String, decision: ApprovalDecision) {
        approvalContinuations.removeValue(forKey: id)?.resume(returning: decision)
    }

    private func approvalSpec(input: JSONValue) throws -> ApprovalRequestSpec {
        if let spec = try? ApprovalRequestSpec(json: input, path: .root) {
            return spec
        }
        guard case .object(let object) = input else {
            throw PluginError.invalidState("能力 ui.approval.request 输入必须为对象")
        }
        let timeout = min(max(intField(object, "timeoutSeconds") ?? 120, 5), 1800)
        return ApprovalRequestSpec(
            title: stringField(object, "title") ?? "审批请求",
            reason: stringField(object, "reason") ?? "",
            fields: [],
            timeoutSeconds: timeout,
            approveLabel: stringField(object, "approveLabel") ?? "批准",
            rejectLabel: stringField(object, "rejectLabel") ?? "拒绝"
        )
    }

    private func handleOpenFileDialog(input: JSONValue) throws -> JSONValue {
        let object = try objectInput(input, capability: StandardCapabilityID.uiDialogOpenFile)
        let panel = NSOpenPanel()
        if let title = stringField(object, "title") { panel.title = title }
        panel.canChooseFiles = boolField(object, "canChooseFiles") ?? true
        panel.canChooseDirectories = boolField(object, "canChooseDirectories") ?? false
        panel.allowsMultipleSelection = boolField(object, "allowsMultipleSelection") ?? false
        guard panel.runModal() == .OK else {
            return .object(["cancelled": .bool(true), "paths": .array([])])
        }
        let paths = panel.urls.map { JSONValue.string($0.path) }
        return .object(["cancelled": .bool(false), "paths": .array(paths)])
    }

    private func handleSaveFileDialog(input: JSONValue) throws -> JSONValue {
        let object = try objectInput(input, capability: StandardCapabilityID.uiDialogSaveFile)
        let panel = NSSavePanel()
        if let title = stringField(object, "title") { panel.title = title }
        if let defaultName = stringField(object, "defaultName") { panel.nameFieldStringValue = defaultName }
        guard panel.runModal() == .OK, let url = panel.url else {
            return .object(["cancelled": .bool(true)])
        }
        return .object(["cancelled": .bool(false), "path": .string(url.path)])
    }

    /// WebView dialog 桥转发：解析参数后复用同一对话框实现并编码结果。
    private func dialogFromWebView(
        kind: ManagedWebViewDialogKind, optionsJSON: String, caller: PluginID
    ) async -> String? {
        let input = (try? StrictJSON.parse(Data(optionsJSON.utf8))) ?? .object([:])
        let output: JSONValue
        do {
            switch kind {
            case .open: output = try handleOpenFileDialog(input: input)
            case .save: output = try handleSaveFileDialog(input: input)
            }
        } catch {
            return nil
        }
        _ = caller
        return StrictJSON.encodeString(output)
    }
}
