//
// LauncherPluginModule.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/Launcher
//
// 启动器原生插件模块（T44）：
// - 三命令处理器经注入的应用目录缝隙工作，系统访问全部委托后端；
// - search：一次设置快照解码（非法值拒绝且不触达后端）→ 枚举复核
//   → 领域搜索（分层/最近序/截断）；
// - launch：目标校验 → 存在性查询（未命中结构化拒绝且后端零激活）
//   → 激活 → 复查激活后快照（消失则结构化报错），重复触发与首次一致；
// - frontmost：直接转发缝隙前台查询（含合法空结果）并复核元数据；
// - 生命周期：激活仅记录运行身份（无监听、无后端调用、无副作用
//   订阅），停用幂等并清空当前运行身份，不持有跨代次状态。
//

import Foundation
import PluginSDK

// MARK: - 命令输入输出

/// 搜索命令输入：查询文本（空字符串合法，走最近使用序）。
public struct LauncherSearchInput: Codable, Sendable, Equatable {
    /// 原始查询文本（长度上限由输入 schema 与处理器共同校验）。
    public let query: String

    /// 公开构造。
    public init(query: String) {
        self.query = query
    }
}

/// 搜索命令输出：排序截断后的结果列表（层级即排序键）。
public struct LauncherSearchOutput: Codable, Sendable, Equatable {
    /// 搜索结果（质量层级升序；空查询为最近使用序）。
    public let results: [LauncherSearchResult]

    /// 公开构造。
    public init(results: [LauncherSearchResult]) {
        self.results = results
    }
}

/// 启动命令输入：bundle ID 与进程标识恰一（字段可缺省以表达互斥）。
public struct LauncherLaunchInput: Codable, Sendable, Equatable {
    /// 按 bundle ID 启动时的标识。
    public let bundleID: String?
    /// 按进程标识启动时的标识。
    public let processIdentifier: Int32?

    /// 公开构造（两字段缺省均可，由 `validatedTarget()` 裁决恰一）。
    public init(bundleID: String? = nil, processIdentifier: Int32? = nil) {
        self.bundleID = bundleID
        self.processIdentifier = processIdentifier
    }

    /// 恰一校验并转为领域启动目标：双缺或双填、标识畸形均抛
    /// `PluginError`（kind: invalidState），不触达后端。
    public func validatedTarget() throws -> LauncherLaunchTarget {
        switch (bundleID, processIdentifier) {
        case let (.some(bundleID), .none):
            return try LauncherLaunchTarget(bundleID: bundleID)
        case let (.none, .some(processIdentifier)):
            return try LauncherLaunchTarget(processIdentifier: processIdentifier)
        case (.none, .none):
            throw PluginError.invalidState(
                "启动目标必须且只能指定 bundleID 或 processIdentifier（两者均缺省）"
            )
        case (.some, .some):
            throw PluginError.invalidState(
                "启动目标必须且只能指定 bundleID 或 processIdentifier（两者同时指定）"
            )
        }
    }
}

/// 启动命令输出：激活成功后的目标快照。
public struct LauncherLaunchOutput: Codable, Sendable, Equatable {
    /// 激活后复查到的目标快照。
    public let application: LauncherApplicationEntry

    /// 公开构造。
    public init(application: LauncherApplicationEntry) {
        self.application = application
    }
}

/// 前台查询命令输入：无字段。
public struct LauncherFrontmostInput: Codable, Sendable, Equatable {
    /// 公开构造。
    public init() {}
}

/// 前台查询命令输出：当前前台应用，或空（合法情形）。
public struct LauncherFrontmostOutput: Codable, Sendable, Equatable {
    /// 当前前台应用快照；无前台应用时为 nil。
    public let application: LauncherApplicationEntry?

    /// 公开构造。
    public init(application: LauncherApplicationEntry?) {
        self.application = application
    }
}

// MARK: - 命令处理器

/// 搜索处理器：校验长度 → 读一次设置快照并解码 → 枚举并复核元数据
/// → 领域搜索 → 返回前复检取消。设置非法时在触达后端前拒绝。
public struct LauncherSearchHandler: CommandHandler {
    public typealias Input = LauncherSearchInput
    public typealias Output = LauncherSearchOutput

    /// 注入的应用目录后端（枚举面）。
    public let backend: any LauncherApplicationDirectoryBackend
    /// 注入的最近使用记录（bundle ID 序列，最近在前）。
    public let recentlyUsedBundleIDs: [String]

    /// 公开构造。
    public init(
        backend: any LauncherApplicationDirectoryBackend,
        recentlyUsedBundleIDs: [String] = []
    ) {
        self.backend = backend
        self.recentlyUsedBundleIDs = recentlyUsedBundleIDs
    }

    public func execute(
        _ input: LauncherSearchInput, context: any OperationContext
    ) async throws -> LauncherSearchOutput {
        try context.checkCancellation()

        guard input.query.unicodeScalars.count
            <= LauncherPluginLimits.maxQueryCodePoints else {
            throw PluginError.businessFailure(
                "query 超过 \(LauncherPluginLimits.maxQueryCodePoints) 码点上限",
                retry: .never,
                operationID: context.identity.operationID
            )
        }

        // 一次操作只读一次设置快照；非法值在此拒绝，不触达后端。
        let route = try SettingsRoute(LauncherPluginManifestFactory.settingsRouteRaw)
        let snapshot = try await context.settings.snapshot(as: route)
        let settings = try LauncherPluginSettings.decode(values: snapshot.values)
        let options = try LauncherSearchOptions(
            maxResults: settings.maxResults,
            fuzzyMatchingEnabled: settings.fuzzyMatchingEnabled,
            searchScope: settings.searchScope,
            recentlyUsedBundleIDs: recentlyUsedBundleIDs
        )

        let applications = try await LauncherDirectorySupport.callBackend {
            try await backend.listApplications()
        }
        for application in applications {
            try LauncherDirectorySupport.validateEntry(application)
        }

        try context.checkCancellation()
        let results = LauncherSearchDomain.search(
            applications: applications, query: input.query, options: options
        )
        try context.checkCancellation()
        return LauncherSearchOutput(results: results)
    }
}

/// 启动处理器：目标校验 → 存在性预查询（未命中拒绝且后端零激活）
/// → 激活 → 复查快照。重复触发同目标与首次行为一致（每次经后端激活）。
public struct LauncherLaunchHandler: CommandHandler {
    public typealias Input = LauncherLaunchInput
    public typealias Output = LauncherLaunchOutput

    /// 注入的应用目录后端（查询/激活面）。
    public let backend: any LauncherApplicationDirectoryBackend

    /// 公开构造。
    public init(backend: any LauncherApplicationDirectoryBackend) {
        self.backend = backend
    }

    public func execute(
        _ input: LauncherLaunchInput, context: any OperationContext
    ) async throws -> LauncherLaunchOutput {
        try context.checkCancellation()
        let target = try input.validatedTarget()

        // 先查后激活：目标不存在时结构化拒绝，后端零激活。
        let existing = try await LauncherDirectorySupport.callBackend {
            try await backend.application(for: target)
        }
        guard let existing else {
            throw LauncherDirectorySupport.notFoundError(
                target: target, operationID: context.identity.operationID
            )
        }
        try LauncherDirectorySupport.validateEntry(existing)
        try LauncherDirectorySupport.validateMatch(entry: existing, target: target)

        try await LauncherDirectorySupport.callBackend {
            try await backend.activate(target: target)
        }

        // 激活后复查快照；目标失效以结构化错误注明类型。
        let snapshot = try await LauncherDirectorySupport.callBackend {
            try await backend.application(for: target)
        }
        guard let snapshot else {
            throw PluginError.dependencyUnavailable(
                "激活后目标应用已失效：\(target.kindName)=\(target.identifierValue)",
                operationID: context.identity.operationID,
                details: .object([
                    "targetKind": .string(target.kindName),
                    "targetValue": .string(target.identifierValue)
                ])
            )
        }
        try LauncherDirectorySupport.validateEntry(snapshot)
        try LauncherDirectorySupport.validateMatch(entry: snapshot, target: target)

        try context.checkCancellation()
        return LauncherLaunchOutput(application: snapshot)
    }
}

/// 前台查询处理器：转发缝隙查询并复核元数据；无前台应用时合法返回空。
public struct LauncherFrontmostHandler: CommandHandler {
    public typealias Input = LauncherFrontmostInput
    public typealias Output = LauncherFrontmostOutput

    /// 注入的应用目录后端（前台查询面）。
    public let backend: any LauncherApplicationDirectoryBackend

    /// 公开构造。
    public init(backend: any LauncherApplicationDirectoryBackend) {
        self.backend = backend
    }

    public func execute(
        _ input: LauncherFrontmostInput, context: any OperationContext
    ) async throws -> LauncherFrontmostOutput {
        try context.checkCancellation()
        let frontmost = try await LauncherDirectorySupport.callBackend {
            try await backend.frontmostApplication()
        }
        if let frontmost {
            try LauncherDirectorySupport.validateEntry(frontmost)
        }
        try context.checkCancellation()
        return LauncherFrontmostOutput(application: frontmost)
    }
}

// MARK: - 模块

/// 启动器插件模块：只组装三命令 Handler，不启动监听、不执行业务调用。
/// 命令定义与清单工厂共用同一份 schema（单一事实源）。
@MainActor
public final class LauncherPluginModule: PluginModule {
    /// 搜索命令定义。
    public let searchDefinition: CommandDefinition<LauncherSearchInput, LauncherSearchOutput>
    /// 启动命令定义。
    public let launchDefinition: CommandDefinition<LauncherLaunchInput, LauncherLaunchOutput>
    /// 前台查询命令定义。
    public let frontmostDefinition: CommandDefinition<
        LauncherFrontmostInput, LauncherFrontmostOutput
    >

    private let backend: any LauncherApplicationDirectoryBackend
    private let recentlyUsedBundleIDs: [String]

    /// 公开构造：注入目录后端与最近使用记录（宿主装配 T27-05 后端）。
    public init(
        backend: any LauncherApplicationDirectoryBackend,
        recentlyUsedBundleIDs: [String] = []
    ) throws {
        self.backend = backend
        self.recentlyUsedBundleIDs = recentlyUsedBundleIDs
        searchDefinition = CommandDefinition(
            id: try CommandID(LauncherPluginManifestFactory.searchCommandIDRaw),
            inputSchema: LauncherPluginManifestFactory.searchInputSchema,
            outputSchema: LauncherPluginManifestFactory.searchOutputSchema,
            effect: .pure
        )
        launchDefinition = CommandDefinition(
            id: try CommandID(LauncherPluginManifestFactory.launchCommandIDRaw),
            inputSchema: LauncherPluginManifestFactory.launchInputSchema,
            outputSchema: LauncherPluginManifestFactory.launchOutputSchema,
            effect: .localMutation
        )
        frontmostDefinition = CommandDefinition(
            id: try CommandID(LauncherPluginManifestFactory.frontmostCommandIDRaw),
            inputSchema: LauncherPluginManifestFactory.frontmostInputSchema,
            outputSchema: LauncherPluginManifestFactory.frontmostOutputSchema,
            effect: .pure
        )
    }

    /// 注册：绑定三项已在清单声明的命令处理器。
    public func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(
            searchDefinition,
            handler: LauncherSearchHandler(
                backend: backend, recentlyUsedBundleIDs: recentlyUsedBundleIDs
            )
        )
        try registrar.command(
            launchDefinition,
            handler: LauncherLaunchHandler(backend: backend)
        )
        try registrar.command(
            frontmostDefinition,
            handler: LauncherFrontmostHandler(backend: backend)
        )
    }
}

// MARK: - 原生插件本体

/// 启动器原生插件：激活仅记录运行身份（不订阅监听、不访问后端与
/// 设置，无副作用订阅），停用幂等且清空当前运行身份；每代次由宿主
/// 新建实例，不持有跨代次状态。
@MainActor
public final class LauncherNativePlugin: NativePlugin {
    private let module: LauncherPluginModule

    /// 当前代次运行身份；未激活或停用后为 nil。
    public private(set) var currentRuntime: RuntimeIdentity?
    /// 每次停用调用的原因（次数即数组长度；停用可重复调用）。
    public private(set) var deactivationReasons: [DeactivationReason] = []

    /// 公开构造。
    public init(module: LauncherPluginModule) {
        self.module = module
    }

    /// 所属模块（供测试观测本代次装配关系）。
    public var boundModule: LauncherPluginModule { module }

    /// 激活：仅记录运行身份，无其余副作用。
    public func activate(context: any PluginContext) async throws {
        currentRuntime = context.runtime
    }

    /// 停用：幂等；清空当前运行身份并记录原因。
    public func deactivate(reason: DeactivationReason) async {
        currentRuntime = nil
        deactivationReasons.append(reason)
    }
}
