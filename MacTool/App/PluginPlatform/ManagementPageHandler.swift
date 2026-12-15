// Plugin management production adapter. Runtime state belongs to the host;
// installation and updates use verified private package directories and the
// shared transaction/recovery services. User consent precedes new grants.

//
// ManagementPageHandler.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 插件管理页生产处理实现（T42）：以 ProductionPluginPlatform 既有
// 对象图装配既有事务服务，不另造平行实现：
// - 列表条目由 T31 管理记录 + 描述目录 + T28 诊断快照 + T34 保留
//   条目映射为 PluginUI 纯值条目（不含配置正文、凭据与运行句柄）；
// - 启用经 T32 首次激活门禁（授权集与清单声明精确匹配时才落意图），
//   停用/激活走宿主既有生命周期路径（ProductionPluginActivator 的
//   PluginPlatformActivator 缝隙，与宿主共用同一实例）；
// - 更新先按包目录布局检出更高候选版本并做 T30 完整性核验，再走
//   T33 更新事务；卸载/恢复走 T34 事务（包删除走既有文件实现）；
// - 安装通过原生目录选择器，经过清单与完整性核验后写入管理记录。
// - 已激活态由宿主生命周期状态提供，管理页不自行维护第二份状态。
//
// 本文件导入 SwiftUI 之外的平台模块（PluginKernel / PluginSDK /
// PlatformServices / PluginUI），属 App 接线层允许范围；视图仅在
// ManagementPageView.swift，禁止在业务 Controller 中引用。
//

import AppKit
import Foundation
import PlatformServices
import PluginKernel
import PluginSDK
import PluginUI

// MARK: - 生产清除缝隙

/// Delete only the selected plugin's Keychain service namespace.
private struct ManagementPageCredentialPurge: PluginCredentialPurgeSeam {
    /// 删除不存在的命名空间也视为成功。
    func purgeCredentials(for pluginID: PluginID) async throws {
        try KeychainPluginCredentialVault().purgeCredentials(for: pluginID)
    }
}

/// 设置清除缝隙（生产）：删除 `<platform>/settings/<插件ID>/`
/// 目录（与生产激活器 PluginSettingsStore 存储目录同口径），
/// 不存在时幂等成功。
private struct ManagementPageSettingsPurge: PluginSettingsPurgeSeam {
    let store: PluginSettingsStore
    let platformDirectory: URL
    func purgeSettings(for pluginID: PluginID) async throws {
        try await store.purge(pluginID: pluginID)
        let data = platformDirectory.appendingPathComponent("plugins", isDirectory: true).appendingPathComponent(pluginID.rawValue)
        if FileManager.default.fileExists(atPath: data.path) { try FileManager.default.removeItem(at: data) }
        UserDefaults.standard.removePersistentDomain(forName: pluginID.rawValue)
        let tombstone = platformDirectory.appendingPathComponent("purged-plugins", isDirectory: true)
        try FileManager.default.createDirectory(at: tombstone, withIntermediateDirectories: true)
        try Data().write(to: tombstone.appendingPathComponent(pluginID.rawValue), options: .atomic)
    }
}

// MARK: - 生产信任策略

/// 管理页信任策略（生产）：已验签报告可信，开发未签名报告需
/// 宿主确认（与宿主开发模式口径一致，不冒充已验签）。
private struct ManagementPageTrustPolicy: PackageTrustPolicy {
    /// 按签名状态给出裁决。
    func evaluateTrust(
        for identity: PluginIdentity,
        verificationReport: PackageVerificationReport
    ) async -> PackageTrustVerdict {
        verificationReport.signatureStatus.isUnsignedDevelopment
            ? .confirmationRequired
            : .trusted
    }
}

// MARK: - 完整性清单解码（宿主口径复刻）

/// 完整性清单解码：字段名、键白名单与类型裁决与宿主核心
/// PluginPlatformIntegrityManifestDecoder（T39）同口径复刻
/// （该解码器为宿主模块私有，未公开）。失败只抛结构化类别错误。
private enum ManagementPageIntegrityManifestDecoder {
    /// 解码 integrity.json 字节；失败抛 invalidState（仅类别）。
    static func decode(_ data: Data) throws -> PackageIntegrityManifest {
        let parsed: JSONValue
        do {
            parsed = try StrictJSON.parse(data)
        } catch {
            throw failure("undecodable")
        }
        guard case .object(let root) = parsed else {
            throw failure("invalidShape")
        }
        let allowedRootKeys: Set<String> = [
            "pluginID", "packageVersion", "declaredArchitectures", "files",
            "publisherSignature"
        ]
        for key in root.keys where !allowedRootKeys.contains(key) {
            throw failure("invalidShape")
        }
        let pluginIDRaw = try requiredString(root, "pluginID")
        let pluginID: PluginID
        do {
            pluginID = try PluginID(pluginIDRaw)
        } catch {
            throw failure("invalidPluginID")
        }
        let versionRaw = try requiredString(root, "packageVersion")
        let version: SemanticVersion
        do {
            version = try SemanticVersion(parsing: versionRaw)
        } catch {
            throw failure("invalidPackageVersion")
        }
        guard let archJSON = root["declaredArchitectures"],
            case .array(let archValues) = archJSON else {
            throw failure("invalidShape")
        }
        var architectures: [String] = []
        for value in archValues {
            guard case .string(let arch) = value else {
                throw failure("invalidShape")
            }
            architectures.append(arch)
        }
        guard let filesJSON = root["files"], case .array(let fileValues) = filesJSON else {
            throw failure("invalidShape")
        }
        let allowedFileKeys: Set<String> = [
            "relativePath", "byteCount", "sha256Hex", "kind", "linkTarget"
        ]
        var entries: [PackageFileEntry] = []
        for value in fileValues {
            guard case .object(let object) = value else {
                throw failure("invalidShape")
            }
            for key in object.keys where !allowedFileKeys.contains(key) {
                throw failure("invalidShape")
            }
            let relativePath = try requiredString(object, "relativePath")
            guard let byteCountJSON = object["byteCount"],
                case .number(let number) = byteCountJSON,
                let byteCount = number.intValue else {
                throw failure("invalidShape")
            }
            let sha256Hex = try requiredString(object, "sha256Hex")
            let kindRaw = try requiredString(object, "kind")
            guard let kind = PackageFileKind(rawValue: kindRaw) else {
                throw failure("invalidShape")
            }
            var linkTarget: String?
            if let targetValue = object["linkTarget"], !isNullJSON(targetValue) {
                guard case .string(let target) = targetValue else {
                    throw failure("invalidShape")
                }
                linkTarget = target
            }
            entries.append(PackageFileEntry(
                relativePath: relativePath, byteCount: byteCount,
                sha256Hex: sha256Hex, kind: kind, linkTarget: linkTarget
            ))
        }
        var signature: PackagePublisherSignature?
        if let signatureValue = root["publisherSignature"], !isNullJSON(signatureValue) {
            guard case .object(let object) = signatureValue else {
                throw failure("invalidShape")
            }
            let allowedSignatureKeys: Set<String> = ["algorithm", "signature"]
            for key in object.keys where !allowedSignatureKeys.contains(key) {
                throw failure("invalidShape")
            }
            let algorithm = try requiredString(object, "algorithm")
            let signatureRaw = try requiredString(object, "signature")
            guard let signatureBytes = Data(base64Encoded: signatureRaw) else {
                throw failure("invalidShape")
            }
            signature = PackagePublisherSignature(
                algorithm: algorithm, signature: signatureBytes
            )
        }
        return PackageIntegrityManifest(
            pluginID: pluginID,
            packageVersion: version,
            declaredArchitectures: architectures,
            files: entries,
            publisherSignature: signature
        )
    }

    /// 类别错误（只含类别令牌，不回显原文）。
    private static func failure(_ category: String) -> PluginError {
        PluginError.invalidState(
            "插件包完整性清单无效（类别 \(category)）",
            details: .object(["category": .string(category)])
        )
    }

    /// 必需字符串字段。
    private static func requiredString(
        _ object: [String: JSONValue], _ key: String
    ) throws -> String {
        guard let field = object[key], case .string(let value) = field else {
            throw failure("invalidShape")
        }
        return value
    }

    /// 是否为 null JSON 值。
    private static func isNullJSON(_ value: JSONValue) -> Bool {
        if case .null = value { return true }
        return false
    }
}

// MARK: - 更新候选

/// 更新候选：包目录内的更高版本及其已校验清单。
private struct ManagementPageUpdateCandidate {
    /// 候选版本。
    let version: SemanticVersion
    /// 候选包目录。
    let directory: URL
    /// 候选清单（已通过结构校验且身份/版本与目录一致）。
    let manifest: PluginManifest
}

/// User interaction and destructive seams are injectable for isolated tests.
struct PluginManagementEnvironment: Sendable {
    var authorize: @Sendable (PluginManifest, [String]) async -> Bool = { manifest, commands in
        await ManagementPageDialogs.confirmCapabilities(manifest, workflowCommands: commands)
    }

    var credentialPurge: (any PluginCredentialPurgeSeam)?
    var settingsPurge: (any PluginSettingsPurgeSeam)?
    /// 状态变更通知（安装/启停/激活/更新/卸载成功后回调，供宿主刷新命令面板与侧栏）。
    var onStateChanged: (@Sendable () async -> Void)?
}

// MARK: - 生产处理实现

/// 管理页生产处理：以既有对象图装配 T31/T32/T33/T34 服务与
/// 宿主生命周期缝隙，只做映射与转发，不另造平行事务。
final class ProductionPluginManagementPageHandler:
    PluginManagementPageHandling, @unchecked Sendable {
    private let catalog: PluginCatalog
    private let managementStore: PluginManagementStore
    private let retainedStore: RetainedPluginDataStore
    private let host: PluginPlatformHost
    private let diagnosticsCenter: PluginDiagnosticsCenter
    private let platformDirectory: URL
    private let installTransaction: PluginInstallTransaction
    private let updateTransaction: PluginUpdateTransaction
    private let uninstallTransaction: PluginUninstallTransaction
    private let packageVerifier: ProductionPluginPackageVerifier
    private let environment: PluginManagementEnvironment

    /// 以既有对象图装配（工厂入口见 ProductionPluginPlatform）。
    init(
        catalog: PluginCatalog,
        managementStore: PluginManagementStore,
        activator: any PluginPlatformActivator,
        host: PluginPlatformHost,
        diagnosticsCenter: PluginDiagnosticsCenter,
        platformDirectory: URL,
        clock: any OperationClock,
        updateTransaction: PluginUpdateTransaction? = nil,
        settingsStore: PluginSettingsStore? = nil,
        environment: PluginManagementEnvironment = PluginManagementEnvironment()
    ) {
        self.environment = environment
        self.catalog = catalog
        self.managementStore = managementStore
        // 同一保留存储实例供列表映射与卸载事务共用，避免双实例缓存陈旧。
        let retainedStore = RetainedPluginDataStore(
            directory: platformDirectory, clock: clock
        )
        self.retainedStore = retainedStore
        self.host = host
        self.diagnosticsCenter = diagnosticsCenter
        self.platformDirectory = platformDirectory
        self.installTransaction = PluginInstallTransaction(
            catalog: catalog,
            managementStore: managementStore,
            trustPolicy: ManagementPageTrustPolicy(),
            signatureVerifier: ProductionPluginPlatform.makeSignatureVerifier()
        )
        self.updateTransaction = updateTransaction ?? PluginUpdateTransaction(
            catalog: catalog,
            managementStore: managementStore,
            journal: UpdateRecoveryJournal(
                directory: platformDirectory, clock: clock
            ),
            clock: clock
        )
        self.uninstallTransaction = PluginUninstallTransaction(
            catalog: catalog,
            managementStore: managementStore,
            retainedStore: retainedStore,
            credentialPurge: environment.credentialPurge ?? ManagementPageCredentialPurge(),
            settingsPurge: environment.settingsPurge ?? ManagementPageSettingsPurge(store: settingsStore ?? PluginSettingsStore(
                storageDirectory: platformDirectory.appendingPathComponent("settings", isDirectory: true)), platformDirectory: platformDirectory),
            packageDeleter: FilePluginPackageDeleting(
                packagesDirectory: PluginPlatformPackageLayout
                    .packagesDirectory(platformDirectory: platformDirectory)
            )
        )
        self.packageVerifier = ProductionPluginPackageVerifier(
            hostArchitecture: ProductionHostArchitecture.value,
            signatureVerifier: ProductionPluginPlatform.makeSignatureVerifier()
        )
    }

    private static func isBundled(_ manifest: PluginManifest?) -> Bool { false }

    // MARK: 列表映射

    /// 加载条目：记录 ∪ 保留条目 ∪ 目录清单三源并集映射，
    /// 按插件 ID 确定性输出（页面分组排序由 Presenter 派生）。
    func loadEntries() async throws -> [PluginManagementEntry] {
        let records = try managementStore.allRecords()
        let retainedEntries = try retainedStore.allEntries()
        let recordByID = Dictionary(
            uniqueKeysWithValues: records.map { ($0.pluginID, $0) }
        )
        let retainedByID = Dictionary(
            uniqueKeysWithValues: retainedEntries.map {
                ($0.record.pluginID, $0)
            }
        )
        let activated = await activatedPluginIDs()
        var pluginIDs = Set<PluginID>()
        pluginIDs.formUnion(records.map(\.pluginID))
        pluginIDs.formUnion(retainedEntries.map { $0.record.pluginID })
        pluginIDs.formUnion(catalog.pluginIDs)
        return pluginIDs
            .sorted { $0.rawValue < $1.rawValue }
            .map { pluginID in
                let record = recordByID[pluginID]
                let retained = retainedByID[pluginID]
                let manifest = catalog.manifest(for: pluginID)
                let candidate = record.flatMap { record in
                    discoverUpdateCandidate(
                        pluginID: pluginID,
                        newerThan: record.activeVersion
                    )
                }
                let isExtensionHost: Bool
                let executionModeLabel: String?
                switch manifest?.execution {
                case .some(.extensionHost):
                    isExtensionHost = true
                    executionModeLabel = "TypeScript (Extension Host)"
                case .some(.process):
                    isExtensionHost = false
                    executionModeLabel = "独立进程"
                case .some(.declarative):
                    isExtensionHost = false
                    executionModeLabel = "声明式工作流"
                case .some(.inProcess):
                    isExtensionHost = false
                    executionModeLabel = "进程内"
                case nil:
                    isExtensionHost = false
                    executionModeLabel = nil
                }
                return PluginManagementEntry(
                    pluginID: pluginID,
                    displayName: manifest?.name ?? pluginID.rawValue,
                    hasManagementRecord: record != nil,
                    activeVersion: record?.activeVersion
                        ?? retained?.record.activeVersion
                        ?? manifest?.version,
                    enabledIntent: record?.enabledIntent ?? false,
                    isActivated: record != nil && activated.contains(pluginID),
                    grantedCapabilities: (record?.grantedCapabilities ?? [])
                        .sorted { $0.rawValue < $1.rawValue },
                    healthLabel: PluginManagementHealthLabel(
                        token: diagnosticsCenter
                            .diagnosticsReport(for: pluginID)
                            .healthState.rawValue
                    ),
                    trustLabel: trustLabel(for: manifest),
                    hasRetainedData: retained != nil,
                    updateAvailable: candidate != nil,
                    availableUpdateVersion: candidate?.version,
                    isBundled: Self.isBundled(manifest),
                    summary: manifest?.contributions.commands.filter { !$0.id.rawValue.hasSuffix(".settings") }.prefix(2).map(\.title).joined(separator: " · ") ?? "",
                    declaredCapabilities: manifest?.capabilities.map(\.id) ?? [],
                    hasSettings: manifest?.contributions.commands.contains { $0.id.rawValue == pluginID.rawValue + ".settings" } ?? false,
                    hasHostSettings: manifest.map { manifest in
                        !manifest.contributions.settings.isEmpty
                            || !manifest.contributions.hotkeys.isEmpty
                            || manifest.contributions.commands.contains {
                                $0.id.rawValue == pluginID.rawValue + ".settings"
                                    || $0.id.rawValue == pluginID.rawValue + ".manage"
                            }
                    } ?? false,
                    isExtensionHost: isExtensionHost,
                    executionModeLabel: executionModeLabel,
                    mcpToolNames: manifest?.contributions.mcpTools.map(\.name) ?? []
                )
            }
    }

    private func trustLabel(for manifest: PluginManifest?) -> PluginManagementTrustLabel {
        guard let manifest else { return .unknown }
        let root = PluginPlatformPackageLayout.packageDirectory(platformDirectory: platformDirectory, pluginID: manifest.id, version: manifest.version)
        guard let data = try? Data(contentsOf: root.appendingPathComponent("integrity.json")),
              let integrity = try? ManagementPageIntegrityManifestDecoder.decode(data) else { return .unknown }
        return integrity.publisherSignature == nil ? .unsignedDevelopment : .unknown
    }

    /// 已激活集合：首次播种于宿主 bootstrap 报告，之后由管理页
    /// 动作维护的增删集合覆盖。
    private func activatedPluginIDs() async -> Set<PluginID> {
        _ = await host.bootstrap()
        return Set(await host.activatedPluginIDs())
    }

    // MARK: 动作

    /// 启用：已授权集与清单声明精确相等时直接落启用意图，否则
    /// 经 T32 首次激活门禁（以声明集为授予集，精确匹配才放行）。
    func enable(pluginID: PluginID) async throws {
        guard let manifest = catalog.manifest(for: pluginID) else {
            throw PluginError.invalidState(
                "插件未在目录登记，拒绝启用：\(pluginID.rawValue)"
            )
        }
        guard let record = try managementStore.record(for: pluginID) else {
            throw PluginError.invalidState(
                "插件无管理记录，拒绝启用：\(pluginID.rawValue)"
            )
        }
        let declared = Set(manifest.capabilities.map(\.id))
        let commands = try workflowCommands(for: manifest)
        var metadata: [String: JSONValue] = [:]
        if case .object(let stored) = record.configurationMetadata { metadata = stored }
        let grantedCommands: Set<String>
        if case .array(let values)? = metadata["workflowCommands"] {
            grantedCommands = Set(values.compactMap { if case .string(let value) = $0 { return value }; return nil })
        } else { grantedCommands = [] }
        if record.grantedCapabilities != declared || grantedCommands != Set(commands) {
            guard await environment.authorize(manifest, commands) else {
                throw PluginError.permissionDenied("用户未授权插件能力")
            }
            metadata["workflowCommands"] = .array(commands.map(JSONValue.string))
            _ = try managementStore.upsert(ManagedPluginRecord(pluginID: record.pluginID,
                activeVersion: record.activeVersion, enabledIntent: record.enabledIntent,
                grantedCapabilities: record.grantedCapabilities, configurationMetadata: .object(metadata),
                schemaVersion: record.schemaVersion, updatedAtMilliseconds: record.updatedAtMilliseconds))
        }
        _ = try await installTransaction.activateFirstTime(pluginID: pluginID, grantedCapabilities: declared)
        try await host.activatePlugin(pluginID: pluginID)
        await environment.onStateChanged?()
    }

    private func workflowCommands(for manifest: PluginManifest) throws -> [String] {
        guard case .declarative(let execution) = manifest.execution else { return [] }
        let definition: WorkflowDefinition
        if let inline = execution.workflowInline { definition = inline }
        else if let path = execution.workflowPath {
            let root = PluginPlatformPackageLayout.packageDirectory(platformDirectory: platformDirectory,
                pluginID: manifest.id, version: manifest.version)
            let bytes = try DirectoryPackageFileSystemBackend(rootURL: root).readPackageFileBytes(relativePath: path)
            definition = try WorkflowDefinition(json: StrictJSON.parse(bytes), path: .root)
        } else { throw PluginError.invalidState("缺少工作流定义") }
        return Set(definition.nodes.compactMap { $0.command?.rawValue }).sorted()
    }

    /// 停用：观测已激活时先经生命周期路径停用，再落停用意图。
    func disable(pluginID: PluginID) async throws {
        try await host.disablePlugin(pluginID: pluginID)
        await environment.onStateChanged?()
    }

    /// 激活：经宿主生命周期缝隙启动运行态（启用意图须已为真，
    /// 由 Presenter 可用性判定把关，此处只转发）。
    func activate(pluginID: PluginID) async throws {
        guard let manifest = catalog.manifest(for: pluginID) else {
            throw PluginError.invalidState(
                "插件未在目录登记，拒绝激活：\(pluginID.rawValue)"
            )
        }
        _ = manifest
        try await host.activatePlugin(pluginID: pluginID)
        await environment.onStateChanged?()
    }

    /// 更新：检出候选 → T30 完整性核验 → T33 更新事务 →
    /// 原已激活且新记录仍启用时按新清单重新激活。
    func update(pluginID: PluginID) async throws {
        guard !Self.isBundled(catalog.manifest(for: pluginID)) else {
            throw PluginError.invalidState("内置插件随应用更新")
        }
        guard let record = try managementStore.record(for: pluginID) else {
            throw PluginError.invalidState(
                "插件无管理记录，拒绝更新：\(pluginID.rawValue)"
            )
        }
        guard let candidate = discoverUpdateCandidate(
            pluginID: pluginID, newerThan: record.activeVersion
        ) else {
            throw PluginError.invalidState(
                "未检出比当前活动版本更新的候选包，拒绝更新：\(pluginID.rawValue)"
            )
        }
        let integrityData = try loadPackageFileData(
            at: candidate.directory.appendingPathComponent(
                PluginPlatformPackageLayout.integrityFileName
            )
        )
        let integrityManifest = try ManagementPageIntegrityManifestDecoder
            .decode(integrityData)
        _ = try packageVerifier.verifyPackage(
            packageDirectory: candidate.directory,
            manifest: candidate.manifest,
            integrityManifest: integrityManifest,
            mode: .development
        )
        let wasActivated = try await host.beginMaintenance(pluginID: pluginID)
        do {
            _ = try await updateTransaction.update(
                candidateManifest: candidate.manifest,
                migrator: IdentityPluginDataMigrator(),
                healthChecker: ManagementPageUpdateHealthChecker(host: host)
            )
        } catch {
            // The transaction restores the old manifest and record before returning.
            try? await host.deactivatePlugin(pluginID: pluginID, reason: .update)
            await host.endMaintenance(pluginID: pluginID)
            if wasActivated { try await host.activatePlugin(pluginID: pluginID) }
            throw error
        }
        if !wasActivated {
            try await host.deactivatePlugin(pluginID: pluginID, reason: .update)
        }
        await host.endMaintenance(pluginID: pluginID)
        await environment.onStateChanged?()
    }

    /// 卸载：观测已激活时先停用，再走 T34 事务（保留/清除处置）。
    func uninstall(
        pluginID: PluginID,
        disposition: PluginManagementUninstallDisposition
    ) async throws {
        guard !Self.isBundled(catalog.manifest(for: pluginID)) else {
            throw PluginError.invalidState("内置插件可停用，不能独立卸载")
        }
        if await host.activatedPluginIDs().contains(pluginID) {
            do {
                try await host.deactivatePlugin(pluginID: pluginID, reason: .disabled)
            } catch {
                // 优雅停用失败后宿主已强制回收运行会话并落回可停用态：
                // 再试一次停用（幂等成功即满足卸载前置条件），仍失败才
                // 透传错误终止卸载，避免单次停用抖动永久阻塞卸载。
                try await host.deactivatePlugin(pluginID: pluginID, reason: .disabled)
            }
        }
        _ = try await uninstallTransaction.uninstall(
            pluginID: pluginID,
            dataDisposition: disposition == .retainData
                ? .retainData
                : .purgeData
        )
        await environment.onStateChanged?()
    }

    /// 恢复保留数据（T34 入口，尚无管理记录时生效）。
    func restoreRetainedData(pluginID: PluginID) async throws {
        _ = try await uninstallTransaction.restoreRetainedData(for: pluginID)
    }

    /// 选择包目录、核验并在用户信任确认后安装；取消零安装副作用。
    func installPlaceholder() async throws {
        guard let source = await ManagementPageDialogs.choosePackage() else { throw CancellationError() }
        try await install(from: source)
    }

    func openSettings(pluginID: PluginID) async throws {
        let command = try CommandID(pluginID.rawValue + ".settings")
        guard catalog.manifest(for: pluginID)?.contributions.commands.contains(where: { $0.id == command }) == true else {
            throw PluginError.invalidState("此插件未提供设置入口")
        }
        _ = try await host.invokeCommand(commandID: command)
    }

    func install(from source: URL) async throws {
        try await installPackage(from: source) { manifest in
            await ManagementPageDialogs.confirmTrust(manifest, sourceName: source.lastPathComponent)
        }
    }

    /// Copy to a private staging directory before validation; never execute the selected source.
    func installPackage(
        from source: URL,
        confirmTrust: @Sendable (PluginManifest) async -> Bool
    ) async throws {
        if source.pathExtension.lowercased() == "zip" {
            let extraction = FileManager.default.temporaryDirectory.appendingPathComponent("mactool-plugin-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: extraction) }
            let root = try await Task.detached { try PluginArchiveInstaller.extract(source, to: extraction) }.value
            try Task.checkCancellation()
            try await installPackage(from: root, confirmTrust: confirmTrust)
            return
        }
        let staging = platformDirectory.appendingPathComponent("staging", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: staging)
        defer { try? FileManager.default.removeItem(at: staging) }
        let manifest = try loadManifest(at: staging.appendingPathComponent("manifest.json"))
        if let previous = try managementStore.record(for: manifest.id) {
            let previousPackage = PluginPlatformPackageLayout.packageDirectory(platformDirectory: platformDirectory,
                pluginID: previous.pluginID, version: previous.activeVersion)
            guard catalog.manifest(for: manifest.id) == nil,
                  !FileManager.default.fileExists(atPath: previousPackage.path) else {
                throw PluginError.invalidState("插件已安装，请使用更新操作")
            }
        }
        guard case .inProcess = manifest.execution else {
            let integrity = try ManagementPageIntegrityManifestDecoder.decode(
                loadPackageFileData(at: staging.appendingPathComponent("integrity.json")))
            _ = try packageVerifier.verifyPackage(packageDirectory: staging, manifest: manifest,
                integrityManifest: integrity, mode: .development)
            guard await confirmTrust(manifest) else { throw CancellationError() }
            let destination = PluginPlatformPackageLayout.packageDirectory(
                platformDirectory: platformDirectory, pluginID: manifest.id, version: manifest.version)
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                throw PluginError.invalidState("目标插件包目录已存在")
            }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: staging, to: destination)
            do {
                _ = try await installTransaction.install(candidateManifest: manifest,
                    integrityManifest: integrity,
                    fileSystem: ProductionExcludingIntegrityFileBackend(
                        base: DirectoryPackageFileSystemBackend(rootURL: destination),
                        excludedRelativePaths: ["integrity.json"]),
                    mode: .development, hostArchitecture: ProductionHostArchitecture.value,
                    trustConfirmation: PackageTrustConfirmation(pluginID: manifest.id, pluginVersion: manifest.version))
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            await environment.onStateChanged?()
            return
        }
        throw PluginError.permissionDenied("外部包不能向宿主加载进程内代码")
    }

    // MARK: 候选发现与包文件读取

    /// 检出比给定版本更新的最高候选包（按 packages 布局扫描）；
    /// 清单加载/校验/身份不符的目录跳过，无候选返回 nil。
    private func discoverUpdateCandidate(
        pluginID: PluginID,
        newerThan activeVersion: SemanticVersion
    ) -> ManagementPageUpdateCandidate? {
        let pluginDirectory = PluginPlatformPackageLayout
            .packagesDirectory(platformDirectory: platformDirectory)
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(
            atPath: pluginDirectory.path
        ) else {
            return nil
        }
        var best: ManagementPageUpdateCandidate?
        for name in names {
            guard let version = try? SemanticVersion(parsing: name),
                version > activeVersion else {
                continue
            }
            if let current = best, current.version >= version {
                continue
            }
            let directory = pluginDirectory.appendingPathComponent(name)
            guard let manifest = try? loadManifest(
                at: directory.appendingPathComponent(
                    PluginPlatformPackageLayout.manifestFileName
                )
            ), manifest.id == pluginID, manifest.version == version else {
                continue
            }
            best = ManagementPageUpdateCandidate(
                version: version, directory: directory, manifest: manifest
            )
        }
        return best
    }

    /// 加载并校验清单文件（严格 JSON → 结构校验 → 强类型解码）；
    /// 失败抛结构化类别错误，不回显文件内容（与宿主口径一致）。
    private func loadManifest(at url: URL) throws -> PluginManifest {
        let data = try loadPackageFileData(at: url)
        let parsed: JSONValue
        do {
            parsed = try StrictJSON.parse(data)
        } catch {
            throw PluginError.invalidState("清单 JSON 不可解码")
        }
        guard ManifestValidator.validateManifest(json: parsed).isEmpty else {
            throw PluginError.invalidState("清单结构校验未通过")
        }
        do {
            return try PluginManifest(json: parsed, path: .root)
        } catch {
            throw PluginError.invalidState("清单类型解码失败")
        }
    }

    /// 读取包文件字节；失败抛结构化类别错误。
    private func loadPackageFileData(at url: URL) throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw PluginError.invalidState("包文件不可读")
        }
    }
}

private struct ManagementPageUpdateHealthChecker: PluginUpdateHealthChecking {
    let host: PluginPlatformHost
    func checkUpdateHealth(pluginID: PluginID, manifest: PluginManifest, record: ManagedPluginRecord) async throws {
        // New capabilities require renewed consent; such a version stays disabled.
        guard record.enabledIntent else { return }
        try await host.validateUpdatedPlugin(pluginID: pluginID)
    }
}

@MainActor
private enum ManagementPageDialogs {
    static func choosePackage() async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.title = "安装插件"
        panel.prompt = "选择"
        panel.message = "选择插件 ZIP 文件或解压后的 .mactool-plugin 文件夹。安装前会显示插件信息与权限。"
        return await withCheckedContinuation { continuation in
            panel.begin { response in continuation.resume(returning: response == .OK ? panel.url : nil) }
        }
    }

    static func confirmTrust(_ manifest: PluginManifest, sourceName: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "安装插件“\(manifest.name)”？"
        alert.informativeText = "\(manifest.id.rawValue) · \(manifest.version)\n来源文件：\(sourceName)\n此包未经发布者签名验证。可执行插件可以访问当前用户的系统资源。仅安装你信任的来源。\n声明用途：\n\(manifest.capabilities.map { capabilityTitle($0.id) + "：" + $0.purpose }.joined(separator: "\n"))"
        alert.addButton(withTitle: "信任并安装")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func confirmCapabilities(_ manifest: PluginManifest, workflowCommands: [String] = []) -> Bool {
        let alert = NSAlert()
        alert.messageText = "允许“\(manifest.name)”使用以下能力？"
        alert.informativeText = (manifest.capabilities.map { capabilityTitle($0.id) + "：" + $0.purpose } + workflowCommands).joined(separator: "\n")
        alert.addButton(withTitle: "允许并启用")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
