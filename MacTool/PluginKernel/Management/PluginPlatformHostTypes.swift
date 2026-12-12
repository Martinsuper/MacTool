//
// PluginPlatformHostTypes.swift
// MacTool 插件平台 · PluginKernel 模块 · Management
//
// 宿主组装核心的公开接缝与报告类型（T39，
// docs/plugin-implementation-tasks.md T39）：
// - PluginPlatformClock：关闭期限等待的时钟缝隙（生产实现为真实单调
//   时钟睡眠，测试注入虚拟时钟经 advance 立即推进；核心自身不使用
//   真实等待原语）；
// - PluginPlatformDiagnosticsSink：阶段/失败诊断汇（生产由 App 层接
//   PluginDiagnosticsCenter）；事件只携带插件 ID、阶段、错误类别与
//   内核生成的脱敏说明，绝不回显路径、正文或凭据；
// - PluginPlatformActivator：插件启停缝隙（原生生命周期管理器与外部
//   协调器由注入实现承担，核心只依赖本协议，不认识具体执行器）；
// - PluginPackageVerifying：包完整性核验缝隙（目录后端 + T30 验证器
//   由注入实现组装，核心只依赖本协议）；
// - PluginPlatformPackageLayout：平台目录下 packages 布局（与 T34
//   文件包删除实现同口径：<platformDir>/packages/<插件ID>/<版本>/）；
// - bootstrap/shutdown 结构化报告（已激活/已跳过及原因类别，不回显
//   正文、路径与凭据）。
//
// 本文件只导入 Foundation 与 PluginSDK（经 PluginSDK 的 @_exported
// 可见 CoreTypes / ServiceContracts 公开类型），不依赖任何宿主业务
// 类型。

import Foundation
import PluginSDK

// MARK: - 时钟缝隙

/// 宿主组装时钟缝隙：关闭期限等待经此睡眠。
/// 生产实现使用单调时钟与真实睡眠；测试实现由虚拟时钟 advance
/// 驱动，期限到达即确定性返回，绝不使用真实等待。
public protocol PluginPlatformClock: Sendable {
    /// 当前单调时间（毫秒）。
    var nowMilliseconds: Int64 { get }

    /// 睡眠至指定单调截止期限；截止期限不晚于当前时间时立即返回；
    /// 任务被取消时确定性提前返回（不抛错）。
    func sleep(untilMilliseconds deadline: Int64) async
}

// MARK: - 诊断汇

/// 宿主组装诊断阶段：记录启动组装、跳过与关闭的关键节点。
public enum PluginPlatformDiagnosticStage: String, Sendable, Equatable, CaseIterable {
    /// 启动组装开始。
    case bootstrapStarted
    /// 插件管理数据损坏，已降级为空集继续启动。
    case managementDataCorrupted
    /// 插件包定位或清单/完整性清单加载失败。
    case packageLoadFailed
    /// 包完整性核验失败。
    case integrityVerificationFailed
    /// 完整性通过但为开发未签名状态（已明确标记，不冒充已验签）。
    case integrityVerifiedUnsigned
    /// 目录注册失败（冲突等）。
    case catalogRegistrationFailed
    /// 依赖计划失败（不可用依赖、循环或规划错误）。
    case dependencyPlanFailed
    /// 插件被跳过（必需依赖提供者未激活等）。
    case pluginSkipped
    /// 插件激活失败。
    case activationFailed
    /// 插件停用失败。
    case deactivationFailed
    /// 关闭期限到达仍未停完，已强行放弃剩余插件。
    case shutdownTimedOut
    /// 关闭屏障完成。
    case shutdownCompleted
}

/// 宿主组装诊断事件：只携带阶段、插件 ID（可缺省，表示与单插件
/// 无关的宿主级事件）、错误类别与脱敏说明。
public struct PluginPlatformDiagnosticEvent: Sendable, Equatable {
    /// 诊断阶段。
    public let stage: PluginPlatformDiagnosticStage
    /// 相关插件（宿主级事件为 nil）。
    public let pluginID: PluginID?
    /// 错误类别（如 PlatformErrorKind 原始值或完整性拒绝 reason
    /// 令牌）；无错误时为 nil。绝不包含路径、正文或凭据。
    public let category: String?
    /// 相关插件的执行方式标识（inProcess / process / declarative）；
    /// 无法确定时为 nil。
    public let executionKind: String?
    /// 脱敏说明（仅含插件 ID、阶段与类别等诊断字段）。
    public let message: String

    /// 公开构造。
    public init(
        stage: PluginPlatformDiagnosticStage,
        pluginID: PluginID? = nil,
        category: String? = nil,
        executionKind: String? = nil,
        message: String
    ) {
        self.stage = stage
        self.pluginID = pluginID
        self.category = category
        self.executionKind = executionKind
        self.message = message
    }
}

/// 诊断汇协议（生产由 App 层接 PluginDiagnosticsCenter；测试用
/// 内存记录替身）。
public protocol PluginPlatformDiagnosticsSink: Sendable {
    /// 记录一条宿主组装诊断事件（同步、不得抛错、不得阻塞）。
    func record(_ event: PluginPlatformDiagnosticEvent)
}

// MARK: - 激活缝隙

/// 插件启停缝隙：原生生命周期管理器与外部协调器由注入实现承担，
/// 核心只依赖本协议分发启停，不查找任何宿主业务 Controller。
public protocol PluginPlatformActivator: Sendable {
    /// 激活指定插件（清单已由宿主完成目录注册）。
    func activate(pluginID: PluginID, manifest: PluginManifest) async throws

    /// 停用指定插件（关闭屏障按依赖逆序调用）。
    func deactivate(pluginID: PluginID, reason: DeactivationReason) async throws

    /// 执行已激活插件的指定命令（T40 命令入口缝隙）：宿主命令入口在
    /// 完成休眠激活后经本方法分发；实现方以结构化错误表达失败。
    func executeCommand(pluginID: PluginID, commandID: CommandID) async throws

    /// 带参数与结果的命令执行缝隙：工作流节点与工具页经宿主 JSON 版
    /// invokeCommand 调用，真实输出为命令返回的 JSONValue。
    /// 生产激活器已重写本方法；未重写的仅兼容旧测试替身。
    func executeCommand(pluginID: PluginID, commandID: CommandID, input: JSONValue, options: CallOptions) async throws -> JSONValue
}

extension PluginPlatformActivator {
    public func executeCommand(
        pluginID: PluginID, commandID: CommandID, input: JSONValue, options: CallOptions
    ) async throws -> JSONValue {
        // Legacy activators have no result channel. Never report a fabricated result.
        // 生产激活器（ProductionPluginActivator）已重写本方法走真实路由。
        throw PluginError.dependencyUnavailable("插件未提供带结果的命令执行器")
    }

    /// 缺省执行实现（T40）：未接入真实命令执行链的激活器诚实拒绝，
    /// 以 dependencyUnavailable 结构化失败，禁止假成功——既有注入实现
    /// （如 T39 测试替身与生产激活器）无需改动即可继续编译与启停。
    public func executeCommand(
        pluginID: PluginID, commandID: CommandID
    ) async throws {
        throw PluginError.dependencyUnavailable(
            "命令执行缝隙未接入：插件 \(pluginID.rawValue) "
                + "命令 \(commandID.rawValue)"
        )
    }
}

// MARK: - 完整性核验缝隙

/// 包完整性核验缝隙：按 T30 验证器口径对指定包目录做激活前核验。
/// 实现方负责目录后端（排除完整性清单本体）、宿主架构与验签器
/// 组装；失败抛结构化错误，核心据此跳过该插件并记录诊断。
public protocol PluginPackageVerifying: Sendable {
    /// 核验包目录；通过返回验证报告。
    func verifyPackage(
        packageDirectory: URL,
        manifest: PluginManifest,
        integrityManifest: PackageIntegrityManifest,
        mode: PackageVerificationMode
    ) throws -> PackageVerificationReport
}

// MARK: - 包目录布局

/// 插件平台目录布局：与 T34 文件包删除实现同口径——
/// `<platformDir>/packages/<插件ID>/<版本>/`，包内固定文件名为
/// `manifest.json` 与 `integrity.json`（T36 打包产物口径）。
public enum PluginPlatformPackageLayout {
    /// 包内清单文件名（T36 打包产物）。
    public static let manifestFileName = "manifest.json"
    /// 包内完整性清单文件名（T36 打包产物；不登记于自身清单）。
    public static let integrityFileName = "integrity.json"

    /// packages 根目录。
    public static func packagesDirectory(platformDirectory: URL) -> URL {
        platformDirectory.appendingPathComponent("packages", isDirectory: true)
    }

    /// 指定插件活动版本的包目录。
    public static func packageDirectory(
        platformDirectory: URL,
        pluginID: PluginID,
        version: SemanticVersion
    ) -> URL {
        packagesDirectory(platformDirectory: platformDirectory)
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
            .appendingPathComponent(version.description)
    }

    /// 稳定别名目录名：`packages/<插件ID>/current` 是指向当前活动版本
    /// 目录的相对软链。版本目录本身保留（原子更新、回滚、完整性核验
    /// 都以版本为键），但对外路径（MCP 配置、外部工具引用包内助手等）
    /// 应走 `current`，插件升级后路径不变、无需改配置。
    public static let currentVersionAlias = "current"

    /// 插件的稳定包目录（`current` 软链路径；指向 `packageDirectory`）。
    public static func stablePackageDirectory(
        platformDirectory: URL,
        pluginID: PluginID
    ) -> URL {
        packagesDirectory(platformDirectory: platformDirectory)
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
            .appendingPathComponent(currentVersionAlias, isDirectory: true)
    }

    /// 把 `current` 软链重指到给定活动版本（相对目标，临时软链 + rename
    /// 原子替换）。版本目录不存在、创建失败时返回 `false` 且保持原状，
    /// 绝不留悬空软链冒充成功。幂等：已指向目标版本的直接返回 `true`。
    @discardableResult
    public static func updateCurrentSymlink(
        platformDirectory: URL,
        pluginID: PluginID,
        version: SemanticVersion
    ) -> Bool {
        let fm = FileManager.default
        let pluginDirectory = packagesDirectory(platformDirectory: platformDirectory)
            .appendingPathComponent(pluginID.rawValue, isDirectory: true)
        let versionDirectory = pluginDirectory
            .appendingPathComponent(version.description, isDirectory: true)
        guard fm.fileExists(atPath: versionDirectory.path) else { return false }
        let current = stablePackageDirectory(
            platformDirectory: platformDirectory, pluginID: pluginID)
        if (try? fm.destinationOfSymbolicLink(atPath: current.path)) == version.description {
            return true
        }
        do {
            try fm.createDirectory(at: pluginDirectory, withIntermediateDirectories: true)
            let temporary = pluginDirectory
                .appendingPathComponent(".current.tmp-\(UUID().uuidString)")
            try fm.createSymbolicLink(atPath: temporary.path, withDestinationPath: version.description)
            defer { try? fm.removeItem(at: temporary) }
            // rename(2) 原子替换 destination 处的软链本身。
            return rename(temporary.path, current.path) == 0
        } catch {
            return false
        }
    }

    /// 移除 `current` 稳定软链（卸载时调用）。目标不是软链时不做任何事
    /// （绝不误删同名真实目录）。
    public static func removeCurrentSymlink(platformDirectory: URL, pluginID: PluginID) {
        let current = stablePackageDirectory(
            platformDirectory: platformDirectory, pluginID: pluginID)
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: current.path)) != nil
        else { return }
        try? FileManager.default.removeItem(at: current)
    }
}

// MARK: - 跳过类别与报告

/// 插件启动跳过原因类别（结构化汇总，不携带正文/路径/凭据）。
public enum PluginPlatformSkipCategory: String, Sendable, Equatable, CaseIterable {
    /// 宿主已关闭，不再激活。
    case hostAlreadyShutdown
    /// 启用意图为停用（用户意图，非故障）。
    case disabledByUserIntent
    /// 包目录缺失或不可定位。
    case packageDirectoryMissing
    /// 清单加载或校验失败。
    case manifestLoadFailed
    /// 完整性清单加载失败。
    case integrityManifestLoadFailed
    /// 清单身份/版本与管理记录不一致。
    case pluginIdentityMismatch
    /// 完整性核验失败（篡改、架构、签名等）。
    case integrityVerificationFailed
    /// 目录注册失败（与既有插件冲突）。
    case catalogRegistrationFailed
    /// 必需依赖不可用（无兼容提供者）。
    case dependencyUnavailable
    /// 循环依赖（规划时移除的环成员）。
    case cyclicDependency
    /// 依赖规划失败（其余规划错误兜底）。
    case dependencyPlanningFailed
    /// 必需依赖提供者未激活（提供者激活失败或被跳过）。
    case dependencyActivationFailed
    /// 激活失败。
    case activationFailed
}

/// 单个被跳过插件的汇总条目。
public struct PluginPlatformSkippedPlugin: Sendable, Equatable {
    /// 插件 ID。
    public let pluginID: PluginID
    /// 跳过原因类别。
    public let category: PluginPlatformSkipCategory

    /// 公开构造。
    public init(pluginID: PluginID, category: PluginPlatformSkipCategory) {
        self.pluginID = pluginID
        self.category = category
    }
}

/// 启动组装结构化报告：已激活（激活次序）与已跳过及原因类别；
/// 不回显正文、路径与凭据，也不抛错。
public struct PluginPlatformBootstrapReport: Sendable, Equatable {
    /// 已成功激活的插件（按激活次序，即依赖计划启动次序）。
    public let activatedPluginIDs: [PluginID]
    /// 已跳过的插件及原因类别（按插件 ID 排序）。
    public let skippedPlugins: [PluginPlatformSkippedPlugin]
    /// 管理数据是否损坏并已降级为空集（此时零激活）。
    public let managementDataCorrupted: Bool
    /// 管理数据损坏类别令牌（未损坏为 nil）。
    public let corruptionCategory: String?
    /// 本报告是否为关闭后装配拒绝（宿主已关闭）。
    public let isHostShutdown: Bool

    /// 公开构造。
    public init(
        activatedPluginIDs: [PluginID],
        skippedPlugins: [PluginPlatformSkippedPlugin],
        managementDataCorrupted: Bool,
        corruptionCategory: String?,
        isHostShutdown: Bool
    ) {
        self.activatedPluginIDs = activatedPluginIDs
        self.skippedPlugins = skippedPlugins
        self.managementDataCorrupted = managementDataCorrupted
        self.corruptionCategory = corruptionCategory
        self.isHostShutdown = isHostShutdown
    }

    /// 查询指定插件的跳过类别（已激活或不在汇总中返回 nil）。
    public func skipCategory(for pluginID: PluginID) -> PluginPlatformSkipCategory? {
        skippedPlugins.first { $0.pluginID == pluginID }?.category
    }
}

/// 有界关闭屏障结构化报告：已停用、停用失败与超时放弃的插件；
/// 函数必在期限内返回。
public struct PluginPlatformShutdownReport: Sendable, Equatable {
    /// 已正常停用的插件（停用次序，即依赖逆序）。
    public let deactivatedPluginIDs: [PluginID]
    /// 停用抛错（已记录诊断并继续其余插件）的插件。
    public let failedPluginIDs: [PluginID]
    /// 期限到达仍未停完、已强行放弃的插件（保留诊断）。
    public let abandonedPluginIDs: [PluginID]
    /// 是否有插件因期限放弃（true 表示超时未停完）。
    public let timedOut: Bool
    /// 本次是否重复关闭调用的缓存返回（幂等）。
    public let alreadyShutdown: Bool

    /// 公开构造。
    public init(
        deactivatedPluginIDs: [PluginID],
        failedPluginIDs: [PluginID],
        abandonedPluginIDs: [PluginID],
        timedOut: Bool,
        alreadyShutdown: Bool
    ) {
        self.deactivatedPluginIDs = deactivatedPluginIDs
        self.failedPluginIDs = failedPluginIDs
        self.abandonedPluginIDs = abandonedPluginIDs
        self.timedOut = timedOut
        self.alreadyShutdown = alreadyShutdown
    }
}
