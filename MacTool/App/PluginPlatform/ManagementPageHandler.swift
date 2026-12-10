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
// - 安装入口为「选择包目录」占位呈现点：真实选择器归后续装配，
//   本波次仅保留协议方法与未选择时的无操作语义。
//
// 已激活态来源：宿主 bootstrap 报告（幂等缓存口径）播种，管理页
// 自身的启停/更新/卸载动作逐项维护；经命令路由后续激活的插件以
// 宿主报告为界（启动报告后新激活不在管理页观测范围内），此为诚实
// 边界，不伪造运行态。
//
// 本文件导入 SwiftUI 之外的平台模块（PluginKernel / PluginSDK /
// PlatformServices / PluginUI），属 App 接线层允许范围；视图仅在
// ManagementPageView.swift，禁止在业务 Controller 中引用。
//

import Foundation
import PlatformServices
import PluginKernel
import PluginSDK
import PluginUI

// MARK: - 生产清除缝隙

/// 凭据清除缝隙（生产）：插件凭据设施尚未在生产组装中注册。
/// 管理数据从不含凭据（T31 只存引用），但凭据本体可能存在于
/// 凭据设施中；在设施接入前以结构化错误明确拒绝清除，绝不
/// 冒充已清除（与未配置验签器同口径）。
private struct ManagementPageCredentialPurge: PluginCredentialPurgeSeam {
    /// 恒结构化拒绝（类别 invalidState）。
    func purgeCredentials(for pluginID: PluginID) async throws {
        throw PluginError.invalidState(
            "插件凭据清除设施尚未在生产组装中注册，拒绝冒充已清除：\(pluginID.rawValue)"
        )
    }
}

/// 设置清除缝隙（生产）：删除 `<platform>/settings/<插件ID>/`
/// 目录（与生产激活器 PluginSettingsStore 存储目录同口径），
/// 不存在时幂等成功。
private struct ManagementPageSettingsPurge: PluginSettingsPurgeSeam {
    /// 平台数据目录。
    let platformDirectory: URL

    /// 删除指定插件的设置目录（幂等）。
    func purgeSettings(for pluginID: PluginID) async throws {
        let directory = platformDirectory
            .appendingPathComponent("settings", isDirectory: true)
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return
        }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            throw PluginError.invalidState(
                "删除插件设置数据失败：\(pluginID.rawValue)"
            )
        }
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

// MARK: - 生产处理实现

/// 管理页生产处理：以既有对象图装配 T31/T32/T33/T34 服务与
/// 宿主生命周期缝隙，只做映射与转发，不另造平行事务。
final class ProductionPluginManagementPageHandler:
    PluginManagementPageHandling, @unchecked Sendable {
    private let catalog: PluginCatalog
    private let managementStore: PluginManagementStore
    private let retainedStore: RetainedPluginDataStore
    private let activator: any PluginPlatformActivator
    private let host: PluginPlatformHost
    private let diagnosticsCenter: PluginDiagnosticsCenter
    private let platformDirectory: URL
    private let installTransaction: PluginInstallTransaction
    private let updateTransaction: PluginUpdateTransaction
    private let uninstallTransaction: PluginUninstallTransaction
    private let packageVerifier: ProductionPluginPackageVerifier

    /// 已激活态观测锁（播种集合 + 管理页动作维护集合）。
    private let observationLock = NSLock()
    /// 宿主 bootstrap 报告播种的已激活集合（首次加载时播种）。
    private var seededActivatedPluginIDs: Set<PluginID>?
    /// 管理页动作新增激活。
    private var managementActivatedPluginIDs: Set<PluginID> = []
    /// 管理页动作停用（覆盖播种集合）。
    private var managementDeactivatedPluginIDs: Set<PluginID> = []

    /// 以既有对象图装配（工厂入口见 ProductionPluginPlatform）。
    init(
        catalog: PluginCatalog,
        managementStore: PluginManagementStore,
        activator: any PluginPlatformActivator,
        host: PluginPlatformHost,
        diagnosticsCenter: PluginDiagnosticsCenter,
        platformDirectory: URL,
        clock: any OperationClock
    ) {
        self.catalog = catalog
        self.managementStore = managementStore
        // 同一保留存储实例供列表映射与卸载事务共用，避免双实例缓存陈旧。
        let retainedStore = RetainedPluginDataStore(
            directory: platformDirectory, clock: clock
        )
        self.retainedStore = retainedStore
        self.activator = activator
        self.host = host
        self.diagnosticsCenter = diagnosticsCenter
        self.platformDirectory = platformDirectory
        self.installTransaction = PluginInstallTransaction(
            catalog: catalog,
            managementStore: managementStore,
            trustPolicy: ManagementPageTrustPolicy(),
            signatureVerifier: UnconfiguredPackageSignatureVerifier()
        )
        self.updateTransaction = PluginUpdateTransaction(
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
            credentialPurge: ManagementPageCredentialPurge(),
            settingsPurge: ManagementPageSettingsPurge(
                platformDirectory: platformDirectory
            ),
            packageDeleter: FilePluginPackageDeleting(
                packagesDirectory: PluginPlatformPackageLayout
                    .packagesDirectory(platformDirectory: platformDirectory)
            )
        )
        self.packageVerifier = ProductionPluginPackageVerifier(
            hostArchitecture: ProductionHostArchitecture.value
        )
    }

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
                    trustLabel: .unknown,
                    hasRetainedData: retained != nil,
                    updateAvailable: candidate != nil,
                    availableUpdateVersion: candidate?.version
                )
            }
    }

    /// 已激活集合：首次播种于宿主 bootstrap 报告，之后由管理页
    /// 动作维护的增删集合覆盖。
    private func activatedPluginIDs() async -> Set<PluginID> {
        observationLock.lock()
        let seeded = seededActivatedPluginIDs
        observationLock.unlock()
        if seeded == nil {
            let report = await host.bootstrap()
            observationLock.lock()
            if seededActivatedPluginIDs == nil {
                seededActivatedPluginIDs = Set(report.activatedPluginIDs)
            }
            observationLock.unlock()
        }
        observationLock.lock()
        defer { observationLock.unlock() }
        var result = seededActivatedPluginIDs ?? []
        result.formUnion(managementActivatedPluginIDs)
        result.subtract(managementDeactivatedPluginIDs)
        return result
    }

    /// 是否处于观测已激活态（同步查维护集合，不触发播种）。
    private func isObservedActivated(_ pluginID: PluginID) -> Bool {
        observationLock.lock()
        defer { observationLock.unlock() }
        if managementDeactivatedPluginIDs.contains(pluginID) { return false }
        if managementActivatedPluginIDs.contains(pluginID) { return true }
        return seededActivatedPluginIDs?.contains(pluginID) ?? false
    }

    /// 登记管理页激活成功。
    private func noteActivated(_ pluginID: PluginID) {
        observationLock.lock()
        defer { observationLock.unlock() }
        managementActivatedPluginIDs.insert(pluginID)
        managementDeactivatedPluginIDs.remove(pluginID)
    }

    /// 登记管理页停用成功。
    private func noteDeactivated(_ pluginID: PluginID) {
        observationLock.lock()
        defer { observationLock.unlock() }
        managementActivatedPluginIDs.remove(pluginID)
        managementDeactivatedPluginIDs.insert(pluginID)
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
        if record.grantedCapabilities == declared {
            _ = try managementStore.setEnabledIntent(true, for: pluginID)
        } else {
            _ = try await installTransaction.activateFirstTime(
                pluginID: pluginID,
                grantedCapabilities: declared
            )
        }
    }

    /// 停用：观测已激活时先经生命周期路径停用，再落停用意图。
    func disable(pluginID: PluginID) async throws {
        if isObservedActivated(pluginID),
            catalog.manifest(for: pluginID) != nil {
            try await activator.deactivate(
                pluginID: pluginID, reason: .disabled
            )
            noteDeactivated(pluginID)
        }
        _ = try managementStore.setEnabledIntent(false, for: pluginID)
    }

    /// 激活：经宿主生命周期缝隙启动运行态（启用意图须已为真，
    /// 由 Presenter 可用性判定把关，此处只转发）。
    func activate(pluginID: PluginID) async throws {
        guard let manifest = catalog.manifest(for: pluginID) else {
            throw PluginError.invalidState(
                "插件未在目录登记，拒绝激活：\(pluginID.rawValue)"
            )
        }
        try await activator.activate(pluginID: pluginID, manifest: manifest)
        noteActivated(pluginID)
    }

    /// 更新：检出候选 → T30 完整性核验 → T33 更新事务 →
    /// 原已激活且新记录仍启用时按新清单重新激活。
    func update(pluginID: PluginID) async throws {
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
        let wasActivated = isObservedActivated(pluginID)
        if wasActivated {
            try await activator.deactivate(
                pluginID: pluginID, reason: .update
            )
            noteDeactivated(pluginID)
        }
        let outcome = try await updateTransaction.update(
            candidateManifest: candidate.manifest,
            migrator: IdentityPluginDataMigrator(),
            healthChecker: AlwaysHealthyPluginUpdateHealthChecker()
        )
        if wasActivated && outcome.record.enabledIntent {
            try await activator.activate(
                pluginID: pluginID, manifest: outcome.manifest
            )
            noteActivated(pluginID)
        }
    }

    /// 卸载：观测已激活时先停用，再走 T34 事务（保留/清除处置）。
    func uninstall(
        pluginID: PluginID,
        disposition: PluginManagementUninstallDisposition
    ) async throws {
        if isObservedActivated(pluginID),
            catalog.manifest(for: pluginID) != nil {
            try await activator.deactivate(
                pluginID: pluginID, reason: .disabled
            )
            noteDeactivated(pluginID)
        }
        _ = try await uninstallTransaction.uninstall(
            pluginID: pluginID,
            dataDisposition: disposition == .retainData
                ? .retainData
                : .purgeData
        )
        noteDeactivated(pluginID)
    }

    /// 恢复保留数据（T34 入口，尚无管理记录时生效）。
    func restoreRetainedData(pluginID: PluginID) async throws {
        _ = try await uninstallTransaction.restoreRetainedData(for: pluginID)
    }

    /// 安装入口占位：选择包目录的真实选择器归后续装配；
    /// 本波次未选择即无操作（不读写任何目录）。
    func installPlaceholder() async throws {
        // Intentionally no-op: package directory selection is wired
        // in a later assembly step; unselected means no action.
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
