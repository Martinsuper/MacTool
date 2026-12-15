//
// ProductionPluginPlatform.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 生产插件平台组装（T39）：
// - 以 HostInstallNamespace.production 从 Application Support 派生
//   生产数据目录（platformDirectory），文件后端管理存储落在该目录，
//   包目录为 <platformDirectory>/packages/<插件ID>/<版本>/（与 T34
//   删除布局同口径）；
// - 装配 PluginCatalog、DependencyResolver、默认完整性验证器与
//   PluginPlatformHost 核心；宿主不查找具体业务 Controller，未安
//   装任何插件时启动/关闭路径同样完整可用；
// - 默认完整性口径（诚实，见 ProductionPluginPackageVerifier）：未
//   配置验签器时仅在开发未签名报告下放行并记录诊断，签名存在而无
//   法验签时由验证器拒绝、插件被跳过；决不冒充已验签状态。
//
// 本文件只导入 Foundation 与平台模块（PluginSDK / PluginKernel /
// PlatformServices），不导入 Features 业务源。

import Foundation
import PlatformServices
import PluginKernel
import PluginSDK
import PluginUI

// MARK: - 宿主架构标识

/// 宿主架构键（与清单 entrypoints / 完整性声明架构集合同口径）。
enum ProductionHostArchitecture {
    /// 当前编译架构对应的平台键。
    static var value: String {
        #if arch(arm64)
        return "macos-arm64"
        #elseif arch(x86_64)
        return "macos-x86_64"
        #else
        return "macos-unknown"
        #endif
    }
}

// MARK: - 生产时钟缝隙

/// 生产时钟缝隙：单调读数来自注入的系统单调时钟（同源于管理存储
/// 与操作协调器的 OperationClock），睡眠为有界真实睡眠；任务取消
/// 时确定性提前返回。测试不使用本实现（注入虚拟时钟）。
struct ProductionPluginPlatformClock: PluginPlatformClock {
    /// 系统单调时钟（读数来源）。
    let monotonicClock: SystemMonotonicOperationClock

    /// 当前单调毫秒。
    var nowMilliseconds: Int64 { monotonicClock.nowMilliseconds }

    /// 睡眠至截止期限（剩余量不大于零时立即返回）。
    func sleep(untilMilliseconds deadline: Int64) async {
        let remaining = deadline - nowMilliseconds
        guard remaining > 0 else { return }
        try? await Task.sleep(for: .milliseconds(remaining))
    }
}

// MARK: - 默认完整性验证器组装

/// 未配置验签器：恒判失败（结构化 invalid）。签名存在时完整性核验
/// 因此拒绝、插件被跳过；签名缺失时开发未签名报告路径与验签器
/// 无关，仍可通过并明确标记。决不冒充验签通过。
struct UnconfiguredPackageSignatureVerifier: PackageSignatureVerifier {
    /// 恒返回结构化失败（原因：发布者验签器未配置）。
    func verifyPackageSignature(
        _ signature: PackagePublisherSignature,
        signedBytes: Data
    ) -> PackageSignatureVerificationResult {
        .invalid(
            algorithm: signature.algorithm,
            reason: "发布者验签器未配置"
        )
    }
}

/// 排除 integrity.json 本体的目录后端装饰：integrity.json 不登记
/// 于自身清单内，须从枚举视图排除（与 T36 verify 后端同口径）；
/// 其余条目与字节读取委托真实目录后端（不跟随符号链接遍历）。
struct ProductionExcludingIntegrityFileBackend: PackageFileSystemBackend {
    /// 真实目录后端基座。
    let base: DirectoryPackageFileSystemBackend
    /// 枚举时排除的相对路径集合。
    let excludedRelativePaths: Set<String>

    /// 枚举包条目并排除指定相对路径（排序确定性由基座保证）。
    func enumeratePackageEntries() throws -> [PackageEnumeratedEntry] {
        try base.enumeratePackageEntries()
            .filter { !excludedRelativePaths.contains($0.relativePath) }
    }

    /// 读取普通文件字节（委托基座，含符号链接逃逸防护）。
    func readPackageFileBytes(relativePath: String) throws -> Data {
        try base.readPackageFileBytes(relativePath: relativePath)
    }
}

/// 默认完整性验证器缝隙实现：按包目录临时组装 T30 验证器（目录
/// 后端排除 integrity.json 本体），验签器缺省未配置实现；
/// verificationMode 由宿主注入（生产装配为开发模式口径，见组装处
/// 说明），未签名报告与已验签报告由报告结构严格区分。
struct ProductionPluginPackageVerifier: PluginPackageVerifying {
    /// 宿主架构标识（精确字符串比对）。
    let hostArchitecture: String
    /// 签名验证器（缺省未配置恒失败实现）。
    let signatureVerifier: any PackageSignatureVerifier

    /// 公开构造。
    init(
        hostArchitecture: String,
        signatureVerifier: any PackageSignatureVerifier =
            UnconfiguredPackageSignatureVerifier()
    ) {
        self.hostArchitecture = hostArchitecture
        self.signatureVerifier = signatureVerifier
    }

    /// 核验单个包：组装目录后端 + T30 验证器并执行完整核验。
    func verifyPackage(
        packageDirectory: URL,
        manifest: PluginManifest,
        integrityManifest: PackageIntegrityManifest,
        mode: PackageVerificationMode
    ) throws -> PackageVerificationReport {
        let backend = ProductionExcludingIntegrityFileBackend(
            base: DirectoryPackageFileSystemBackend(rootURL: packageDirectory),
            excludedRelativePaths: [PluginPlatformPackageLayout.integrityFileName]
        )
        let verifier = PackageIntegrityVerifier(
            fileSystem: backend,
            signatureVerifier: signatureVerifier,
            hostArchitecture: hostArchitecture
        )
        return try verifier.verify(
            integrityManifest: integrityManifest,
            pluginManifest: manifest,
            mode: mode
        )
    }
}

// MARK: - 诊断适配（接 PluginDiagnosticsCenter）

/// 宿主组装诊断适配器：把核心诊断事件写入 PluginDiagnosticsCenter
/// 时间线；失败事件生成结构化 PluginError 记录，阶段性成功事件以
/// 成功结果记录。无插件归属的宿主级事件只写脱敏日志行（仅阶段与
/// 类别令牌，不含路径/正文/凭据）。
final class ProductionPluginPlatformDiagnosticsSink: PluginPlatformDiagnosticsSink,
    @unchecked Sendable {
    /// 失败阶段集合（以结构化错误记录）。
    private static let failureStages: Set<PluginPlatformDiagnosticStage> = [
        .managementDataCorrupted,
        .packageLoadFailed,
        .integrityVerificationFailed,
        .catalogRegistrationFailed,
        .dependencyPlanFailed,
        .pluginSkipped,
        .activationFailed,
        .deactivationFailed,
        .shutdownTimedOut
    ]

    private let center: PluginDiagnosticsCenter

    /// 公开构造（注入诊断中心）。
    init(center: PluginDiagnosticsCenter) {
        self.center = center
    }

    /// 记录一条组装诊断事件（同步、非抛）。
    func record(_ event: PluginPlatformDiagnosticEvent) {
        guard let pluginID = event.pluginID else {
            NSLog(
                "MacTool plugin platform: stage=%@ category=%@",
                event.stage.rawValue, event.category ?? "-"
            )
            return
        }
        let boundary: FaultBoundary =
            event.executionKind == "process" || event.executionKind == "extensionHost"
                ? .externalProcess
                : .nativeInProcess
        let method = "plugin.platform.\(event.stage.rawValue)"
        if Self.failureStages.contains(event.stage) {
            _ = center.recordFailure(
                pluginID: pluginID,
                methodName: method,
                boundary: boundary,
                error: Self.pluginError(for: event)
            )
        } else {
            _ = center.timelineStore.recordCompleted(
                pluginID: pluginID,
                methodName: method,
                boundary: boundary,
                outcome: .succeeded,
                errorKind: nil,
                summary: event.message
            )
        }
    }

    /// 类别令牌 → 结构化 PluginError（未知令牌归 invalidState）。
    private static func pluginError(
        for event: PluginPlatformDiagnosticEvent
    ) -> PluginError {
        let kind = event.category
            .flatMap(PlatformErrorKind.init(rawValue:)) ?? .invalidState
        return PluginError(kind: kind, message: event.message)
    }
}

// MARK: - 生产组装入口

/// 生产插件平台装配持有者：持有宿主组装核心及其依赖对象图与有界
/// 关闭期限常量。由 MacToolAppDelegate 在启动守卫内创建、持有至
/// 终止关闭；不引用任何业务 Controller。
/// 全部使用方均在主线程（AppDelegate/设置窗口/菜单），故 @MainActor 隔离。
@MainActor
final class ProductionPluginPlatform {
    /// 有界关闭屏障总期限（毫秒）：AppDelegate 同步等待上限与此
    /// 值一致（见 MacToolAppDelegate.applicationWillTerminate）。
    static let shutdownDeadlineMilliseconds: Int64 = 10_000

    /// 宿主组装核心。
    let host: PluginPlatformHost
    /// 平台数据目录（Application Support 下生产命名空间派生）。
    let platformDirectory: URL
    /// 描述目录（已由宿主 bootstrap 注册清单的目录对象）。
    let catalog: PluginCatalog
    /// 诊断中心（组装诊断落点）。
    let diagnosticsCenter: PluginDiagnosticsCenter
    /// 管理存储（T31，与宿主共用同一实例；供管理页装配复用）。
    let managementStore: PluginManagementStore
    /// 生命周期激活缝隙（与宿主共用同一实例；供管理页启停转发）。
    let pluginActivator: any PluginPlatformActivator
    /// 单调时钟（管理存储与操作协调器同源；供管理页事务装配）。
    let operationClock: any OperationClock
    let updateTransaction: PluginUpdateTransaction
    let settingsStore: PluginSettingsStore
    /// 共享 Extension Host 宿主装配（监管器/能力全链/UI 四件套/MCP 网关）。
    let extensionHostComposition: ExtensionHostComposition

    private init(
        host: PluginPlatformHost,
        platformDirectory: URL,
        catalog: PluginCatalog,
        diagnosticsCenter: PluginDiagnosticsCenter,
        managementStore: PluginManagementStore,
        pluginActivator: any PluginPlatformActivator,
        operationClock: any OperationClock,
        updateTransaction: PluginUpdateTransaction,
        settingsStore: PluginSettingsStore,
        extensionHostComposition: ExtensionHostComposition
    ) {
        self.host = host
        self.platformDirectory = platformDirectory
        self.catalog = catalog
        self.diagnosticsCenter = diagnosticsCenter
        self.managementStore = managementStore
        self.pluginActivator = pluginActivator
        self.operationClock = operationClock
        self.updateTransaction = updateTransaction
        self.settingsStore = settingsStore
        self.extensionHostComposition = extensionHostComposition
    }

    /// 发布者公钥（十六进制 Ed25519 原始公钥）来源：宿主 Info.plist
    /// 的 `MacToolPluginPublicKey`（发布构建经构建设置注入，见
    /// project.yml）；本地开发可用环境变量 `MACTOOL_PLUGIN_PUBLIC_KEY_HEX`
    /// 覆盖。存在且合法 ⇒ 注入真实验签器并强制 release 模式（未签名/
    /// 验签失败一律拒绝）；缺失 ⇒ development 模式（未签名只记诊断），
    /// 与未签名 ad-hoc 分发兼容。绝不在日志中回显公钥内容。
    nonisolated static var publisherPublicKeyHex: String? {
        let plistValue = Bundle.main.object(forInfoDictionaryKey: "MacToolPluginPublicKey") as? String
        let candidate = (plistValue?.isEmpty == false ? plistValue : nil)
            ?? ProcessInfo.processInfo.environment["MACTOOL_PLUGIN_PUBLIC_KEY_HEX"]
        guard let candidate, !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return candidate
    }

    /// 发布者验签器工厂（单一事实源）：Info.plist 注入公钥时为 Ed25519
    /// 真实验签器，未注入（或非法）回退未配置实现。平台装配与管理页
    /// 安装/更新通道共用此工厂——此前管理页写死未配置验签器，正式版
    /// 安装已签名包会被恒拒绝。
    nonisolated static func makeSignatureVerifier() -> any PackageSignatureVerifier {
        publisherPublicKeyHex
            .flatMap(PackageSigning.decodingHex)
            .flatMap(PackageSigning.verifier)
            ?? UnconfiguredPackageSignatureVerifier()
    }

    /// 组装生产平台对象图；任一派生/构造失败返回 nil（仅脱敏日志
    /// 一行），调用方据此跳过平台启动，宿主其余功能不受影响。
    /// 验证模式：注入发布者公钥时为发布模式 + Ed25519 真实验签；
    /// 未注入时为开发口径（未签名报告放行并记录诊断，报告明确标记）。
    /// baseDirectory 缺省真实 Application Support（生产口径）；
    /// UI 测试缝传入临时目录，全部持久化后果隔离在该目录内。
    @MainActor
    static func makeIfAvailable(
        baseDirectory: URL? = nil,
        hostScriptPath: String? = nil,
        nodeExecutableURL: URL? = nil,
        mcpSocketPath: String? = nil,
        clipboardAdapter: (any ClipboardPasteboardAdapter)? = nil,
        permissionPolicy: (any SystemPermissionPolicy)? = nil,
        startBackgroundServices: Bool = false,
        presentsPanels: Bool = true
    ) -> ProductionPluginPlatform? {
        makeIfAvailable(
            baseDirectory: baseDirectory,
            extensionHostOptions: ExtensionHostComposition.Options(
                hostScriptPath: hostScriptPath,
                nodeExecutableURL: nodeExecutableURL,
                clipboardAdapter: clipboardAdapter,
                permissionPolicy: permissionPolicy,
                mcpSocketPath: mcpSocketPath,
                presentsPanels: presentsPanels
            ),
            startBackgroundServices: startBackgroundServices
        )
    }

    /// 更清晰的重载：Extension Host 装配选项整体传入（仅 3 参数），
    /// 行为与既有 8 参数重载一致（该重载组装 Options 后委托至此）。
    @MainActor
    static func makeIfAvailable(
        baseDirectory: URL? = nil,
        extensionHostOptions: ExtensionHostComposition.Options,
        startBackgroundServices: Bool = false
    ) -> ProductionPluginPlatform? {
        do {
            let baseDirectory = try baseDirectory ?? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let platformDirectory = try HostInstallNamespace.production
                .dataDirectoryURL(baseDirectory: baseDirectory)
            let clock = SystemMonotonicOperationClock()
            let catalog = PluginCatalog()
            let store = PluginManagementStore(
                directory: platformDirectory, clock: clock
            )
            let updates = PluginUpdateTransaction(catalog: catalog, managementStore: store,
                journal: UpdateRecoveryJournal(directory: platformDirectory, clock: clock), clock: clock)
            let resolver = DependencyResolver(catalog: catalog)
            let center = PluginDiagnosticsCenter()
            let sink = ProductionPluginPlatformDiagnosticsSink(center: center)
            let activator = try ProductionPluginActivator(
                catalog: catalog,
                platformDirectory: platformDirectory,
                operationClock: clock,
                managementStore: store,
                extensionHostOptions: extensionHostOptions
            )
            let signatureVerifier = Self.makeSignatureVerifier()
            let signingEnforced = signatureVerifier is Ed25519PackageSignatureVerifier
            let verifier = ProductionPluginPackageVerifier(
                hostArchitecture: ProductionHostArchitecture.value,
                signatureVerifier: signatureVerifier
            )
            let host = PluginPlatformHost(
                platformDirectory: platformDirectory,
                catalog: catalog,
                managementStore: store,
                dependencyResolver: resolver,
                packageVerifier: verifier,
                verificationMode: signingEnforced ? .release : .development,
                activator: activator,
                diagnostics: sink,
                clock: ProductionPluginPlatformClock(monotonicClock: clock),
                recoverUpdates: { _ = try await updates.recoverPendingTransactions() }
            )
            activator.activateThroughHost = { [weak host] pluginID in
                guard let host else { throw PluginError.invalidState("宿主已释放") }
                try await host.activatePlugin(pluginID: pluginID)
            }
            activator.workflowNodeExecutor = HostWorkflowNodeExecutor(host: host, catalog: catalog)
            // MCP/命令面板/WebView 的命令执行统一经宿主入口（激活编排与门禁不绕行）。
            activator.extensionHostComposition.commandExecutor = { [weak host] pluginID, commandID, input in
                guard let host else { throw PluginError.invalidState("宿主已释放") }
                _ = pluginID
                return try await host.invokeCommand(
                    commandID: commandID, input: input,
                    options: CallOptions(requestedTotalBudgetMs: 30_000))
            }
            let result = ProductionPluginPlatform(
                host: host,
                platformDirectory: platformDirectory,
                catalog: catalog,
                diagnosticsCenter: center,
                managementStore: store,
                pluginActivator: activator,
                operationClock: clock,
                updateTransaction: updates,
                settingsStore: activator.settingsStore,
                extensionHostComposition: activator.extensionHostComposition
            )
            if startBackgroundServices {
                result.extensionHostComposition.startRuntimeServicesIfNeeded()
            }
            return result
        } catch {
            // 组装失败只记脱敏一行（不回显路径/凭据/异常细节）。
            NSLog("MacTool plugin platform assembly unavailable")
            return nil
        }
    }

    /// 幂等启动后台运行时服务（MCP 网关监听；装配层委托）。
    func startRuntimeServicesIfNeeded() {
        extensionHostComposition.startRuntimeServicesIfNeeded()
    }

    /// 有界优雅停机：先停 MCP 网关，再停宿主（插件优雅停用），最后关闭共享
    /// Extension Host 监管器并收尾宿主 UI（MCP 停机幂等）。
    func shutdown() async {
        extensionHostComposition.mcpServer.stop()
        _ = await host.shutdown(deadlineMilliseconds: Self.shutdownDeadlineMilliseconds)
        await extensionHostComposition.shutdown()
    }

    /// 管理页处理装配工厂（T42 增量）：以既有对象图（目录、同一
    /// 管理存储、同一激活缝隙、宿主、诊断中心、平台目录与时钟）
    /// 组装管理页生产处理实现，不改变既有对象图持有关系。每次
    /// 调用新建处理实例（其已激活观测以宿主启动报告播种）。
    func makePluginManagementPageHandler() -> ProductionPluginManagementPageHandler {
        let composition = extensionHostComposition
        return ProductionPluginManagementPageHandler(
            catalog: catalog,
            managementStore: managementStore,
            activator: pluginActivator,
            host: host,
            diagnosticsCenter: diagnosticsCenter,
            platformDirectory: platformDirectory,
            clock: operationClock,
            updateTransaction: updateTransaction,
            settingsStore: settingsStore,
            environment: PluginManagementEnvironment(
                onStateChanged: {
                    await MainActor.run {
                        composition.refreshCommandPalette()
                    }
                }
            )
        )
    }

    /// 声明式设置保存器工厂（T41 增量）：以既有对象图派生与生产
    /// 激活器同口径的 settings 目录，新建真实 PluginSettingsStore
    /// 并按贡献注册路由后装配保存缝隙，不改变既有对象图持有关系。
    /// 路由非法或注册失败抛结构化 PluginError；每次调用独立实例
    /// （持久化经同一目录恢复，revision 语义由存储原样承担）。
    func makeDeclarativeSettingsSaver(
        pluginID: PluginID,
        contribution: SettingsContribution
    ) async throws -> ProductionDeclarativeSettingsSaver {
        let store = settingsStore
        let route = try SettingsRoute(contribution.route)
        if let owner = await store.pluginID(for: route) {
            guard owner == pluginID else { throw PluginError.permissionDenied("设置路由不属于此插件") }
        } else {
            try await store.register(pluginID: pluginID, contribution: contribution)
        }
        return ProductionDeclarativeSettingsSaver(
            store: store,
            route: try SettingsRoute(contribution.route)
        )
    }
}
