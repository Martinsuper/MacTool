//
// TextToolsPlugin.swift
// MacTool 插件平台 · MacToolPlatformTests · SamplePlugins/TextTools
//
// T15 文本整理原生示例装配（docs/plugin-development.md 第 4、5.2、6 节）：
// - `TextToolsPluginModule`：只组装命令 Handler，不启动监听、不执行业务；
// - `TextToolsNormalizeHandler`：检查取消 -> 校验长度 -> 用
//   `OperationContext.settings.snapshot(as:)` 读取一次设置快照 ->
//   显式参数逐项覆盖快照值 -> 调用 `TextToolsDomain` 纯计算 ->
//   返回前再次检查取消；零系统剪贴板访问、无任何隐式持久化回写；
// - `TextToolsNativeExamplePlugin`：激活时登记运行令牌（可配合可选测试
//   TaskBarrier 在激活挂起点确定性推进），停用时记录每次停用原因且
//   不持有任务/租约，作用域回收后无泄漏。本文件类型均以 TextTools
//   前缀命名，避免与 PublicSDKSamplePlugin.swift 的 T06 示例
//   （TextToolsModule / TextToolsNativePlugin / Normalize*）重名。//

import CoreTypes
import Foundation
import PluginSDK

// MARK: - 测试执行门闩（仅测试装配使用）

/// 测试用执行门闩：布防时命令 Handler 在计算前挂起于 `TaskBarrier`，
/// 供端到端测试确定性触发执行中取消（严禁真实睡眠）。
/// 未布防（默认）时 Handler 不等待，行为与生产示例一致。
public final class TextToolsExecutionGate: @unchecked Sendable {
    /// 等待的屏障阶段名。
    public let phase: String

    private let barrier: TaskBarrier
    private let lock = NSLock()
    private var armedFlag = false

    public init(barrier: TaskBarrier, phase: String = "text-tools:execute") {
        self.barrier = barrier
        self.phase = phase
    }

    /// 是否已布防。
    public var isArmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return armedFlag
    }

    /// 布防：之后的命令执行将在屏障处挂起，直到放行或被取消。
    public func arm() {
        lock.lock()
        defer { lock.unlock() }
        armedFlag = true
    }

    /// 撤防：之后的命令执行不再挂起。
    public func disarm() {
        lock.lock()
        defer { lock.unlock() }
        armedFlag = false
    }

    /// 布防时在屏障到达并等待；任务被取消时抛 `CancellationError`。
    public func waitIfArmed() async throws {
        if isArmed {
            try await barrier.arriveAndWait(at: phase)
        }
    }
}

// MARK: - 命令处理器

/// 文本整理命令处理器：单次快照、显式参数优先、纯领域计算。
public struct TextToolsNormalizeHandler: CommandHandler {
    public typealias Input = TextToolsNormalizeInput
    public typealias Output = TextToolsNormalizeOutput

    /// 测试门闩（生产示例不注入，未布防时无等待）。
    public let gate: TextToolsExecutionGate?

    public init(gate: TextToolsExecutionGate? = nil) {
        self.gate = gate
    }

    public func execute(
        _ input: TextToolsNormalizeInput, context: any OperationContext
    ) async throws -> TextToolsNormalizeOutput {
        try context.checkCancellation()

        let text = input.text
        guard text.unicodeScalars.count <= TextToolsDomain.maxInputCodePoints else {
            throw PluginError.businessFailure(
                "text 超过 \(TextToolsDomain.maxInputCodePoints) 码点上限",
                retry: .never,
                operationID: context.identity.operationID
            )
        }

        // 读取一次配置快照（操作内只以此快照为准；只读，不回写存储）。
        let route = try SettingsRoute(TextToolsManifestBuilder.settingsRouteRaw)
        let snapshot = try await context.settings.snapshot(as: route)

        // 显式参数逐项优先；缺省回退快照值；快照缺字段时回退 Schema 默认值。
        let trimLines = input.trimLines
            ?? snapshot.bool(TextToolsDomain.trimLinesSettingKey)
            ?? TextToolsDomain.defaultTrimLines
        let collapseBlankLines = input.collapseBlankLines
            ?? snapshot.bool(TextToolsDomain.collapseBlankLinesSettingKey)
            ?? TextToolsDomain.defaultCollapseBlankLines
        let newline = input.newline
            ?? snapshot.string(TextToolsDomain.newlineSettingKey)
                .flatMap(TextToolsNewlineStyle.init(rawValue:))
            ?? TextToolsDomain.defaultNewline

        // 测试门闩：布防时确定性挂起（取消测试用），随后复检取消。
        if let gate {
            try await gate.waitIfArmed()
        }
        try context.checkCancellation()

        let result = TextToolsDomain.normalize(
            text,
            trimLines: trimLines,
            collapseBlankLines: collapseBlankLines,
            newline: newline
        )
        try context.checkCancellation()
        return TextToolsNormalizeOutput(text: result.text, changed: result.changed)
    }
}

// MARK: - 模块

/// 文本整理模块：只组装 Handler（清单命令绑定），不启动监听、不执行业务。
@MainActor
public final class TextToolsPluginModule: PluginModule {
    /// 命令与处理器共用的类型化定义（清单 Schema 单点来源）。
    public let commandDefinition: CommandDefinition<
        TextToolsNormalizeInput, TextToolsNormalizeOutput
    >

    private let gate: TextToolsExecutionGate?

    public init(gate: TextToolsExecutionGate? = nil) throws {
        self.gate = gate
        commandDefinition = CommandDefinition(
            id: try CommandID(TextToolsManifestBuilder.commandIDRaw),
            inputSchema: TextToolsManifestBuilder.inputSchema,
            outputSchema: TextToolsManifestBuilder.outputSchema,
            effect: .pure
        )
    }

    /// 注册：绑定已在清单声明的 text.normalize 命令处理器。
    public func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(
            commandDefinition,
            handler: TextToolsNormalizeHandler(gate: gate)
        )
    }
}

// MARK: - 原生插件本体

/// 文本整理原生插件示例：激活登记运行令牌，可重复停用并记录原因；
/// 不持有后台任务与资源租约，停用后由宿主作用域统一回收，无泄漏。
///
/// 命名说明：名称避开 T06 示例 `TextToolsNativePlugin`
/// （PublicSDKSamplePlugin.swift，同测试目标），故使用
/// `TextToolsNativeExamplePlugin` 表示 T15 原生示例本体。
@MainActor
public final class TextToolsNativeExamplePlugin: NativePlugin {
    private let module: TextToolsPluginModule
    private let activationBarrier: TaskBarrier?
    private let activationPhase: String

    /// 已登记到运行作用域的令牌（停用时清空；释放由宿主关闭作用域完成）。
    public private(set) var trackedTokens: [ScopeTrackedToken] = []
    /// 每次激活的运行身份（代次观测）。
    public private(set) var activatedRuntimes: [RuntimeIdentity] = []
    /// 每次停用调用的原因（次数即数组长度；停用可重复调用）。
    public private(set) var deactivationReasons: [DeactivationReason] = []

    /// - Parameters:
    ///   - module: 本代次组装模块（与 Handler 绑定共用同一实例）。
    ///   - activationBarrier: 可选测试屏障；注入时激活在登记令牌后挂起，
    ///     供确定性构造“激活中”状态（生产示例不注入）。
    ///   - activationPhase: 激活屏障阶段名。
    public init(
        module: TextToolsPluginModule,
        activationBarrier: TaskBarrier? = nil,
        activationPhase: String = "text-tools:activate"
    ) {
        self.module = module
        self.activationBarrier = activationBarrier
        self.activationPhase = activationPhase
    }

    /// 所属模块（供测试观测本代次装配关系）。
    public var boundModule: TextToolsPluginModule { module }

    /// 激活：先登记运行令牌（失败路径下宿主仍可统一回收），
    /// 再按需在可选测试屏障处挂起；不读取用户数据、不访问剪贴板。
    public func activate(context: any PluginContext) async throws {
        let token = try ScopeTrackedToken(kind: .task, identifier: "text-tools-warmup")
        try await context.scope.track(token: token)
        trackedTokens.append(token)
        activatedRuntimes.append(context.runtime)

        if let activationBarrier {
            try await activationBarrier.arriveAndWait(at: activationPhase)
        }
    }

    /// 停用：可重复调用；只记录原因并清空本地令牌记账。
    /// 本体不持有任务/监听/租约，宿主随后关闭作用域释放登记令牌。
    public func deactivate(reason: DeactivationReason) async {
        deactivationReasons.append(reason)
        trackedTokens.removeAll()
    }
}
