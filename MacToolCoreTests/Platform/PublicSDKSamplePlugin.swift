//
// PublicSDKSamplePlugin.swift
// MacTool 插件平台 · 独立示例模块（T06 验收）
//
// 最小独立示例：只导入 PluginSDK 与 CoreTypes（不导入 PluginKernel/
// PluginUI/PlatformServices/ExtensionTransport/MacTool/AppKit/SwiftUI），
// 证明只依赖公开 SDK 类型与公开初始化器即可完成——
// - 模块注册（PluginModule + PluginRegistrar）；
// - 命令定义与处理器（CommandDefinition + CommandHandler）；
// - 服务定义与 Provider（ServiceDefinition + ServiceProvider）；
// - 调用选项、配置快照、错误处理与作用域跟踪；
// - Sendable 与 @MainActor 并发边界（本文件按 Swift 并发检查编译）。
//
// 业务边界沿用 docs/plugin-development.md 第 5 节的文本整理示例：
// 统一换行、移除每行两端 ASCII 空格/制表符，可选合并行内连续空格；
// 纯计算，可取消、可重试；不读写系统剪贴板。
//

import CoreTypes
import Foundation
import PluginSDK

// MARK: - 领域逻辑（独立于 SDK 的纯计算）

/// 命令输入：text 必填；collapseSpaces 可覆盖配置默认值。
public struct NormalizeInput: Codable, Sendable, Equatable {
    public let text: String
    public let collapseSpaces: Bool?

    public init(text: String, collapseSpaces: Bool? = nil) {
        self.text = text
        self.collapseSpaces = collapseSpaces
    }
}

/// 命令输出：整理结果与是否发生变化。
public struct NormalizeOutput: Codable, Sendable, Equatable {
    public let text: String
    public let changed: Bool

    public init(text: String, changed: Bool) {
        self.text = text
        self.changed = changed
    }
}

/// 文本整理领域逻辑：CRLF/CR → LF；每行裁剪 ASCII 空格与制表符；
/// 合并时把行内连续空格/制表符替换为一个空格；保留其他 Unicode
/// 空白、空行数量与尾部换行。
public enum NormalizeDomain {
    /// 输入文本码点上限（docs/plugin-development.md 第 5 节）。
    public static let maxInputCodePoints = 100_000
    /// 设置默认值键名（docs/plugin-development.md 第 5.1 节）。
    public static let collapseSpacesSettingKey = "collapseSpaces"

    public static func normalize(_ source: String, collapseSpaces: Bool)
        -> (text: String, changed: Bool) {
        let canonical = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let output = canonical
            .components(separatedBy: "\n")
            .map { line -> String in
                let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                return collapseSpaces
                    ? trimmed.replacingOccurrences(
                        of: "[ \t]+", with: " ", options: .regularExpression)
                    : trimmed
            }
            .joined(separator: "\n")
        return (text: output, changed: output != source)
    }
}

// MARK: - 命令处理器

/// 文本整理命令处理器：检查取消 → 校验长度 → 读取一次配置快照 →
/// 显式参数优先，否则配置默认值 → 纯计算 → 返回前再次检查取消。
struct NormalizeCommandHandler: CommandHandler {
    typealias Input = NormalizeInput
    typealias Output = NormalizeOutput

    /// 设置路由（与清单 contributions.settings.route 一致）。
    static let settingsRoute = "com.example.text-tools.general"

    func execute(_ input: NormalizeInput, context: any OperationContext) async throws -> NormalizeOutput {
        try context.checkCancellation()

        let text = input.text
        guard text.unicodeScalars.count <= NormalizeDomain.maxInputCodePoints else {
            throw PluginError.businessFailure(
                "text 超过 \(NormalizeDomain.maxInputCodePoints) 码点上限",
                retry: .never,
                operationID: context.identity.operationID
            )
        }

        // 显式参数优先；否则读取一次配置快照的默认值。
        let collapseSpaces: Bool
        if let explicit = input.collapseSpaces {
            collapseSpaces = explicit
        } else {
            let snapshot = try await context.settings.snapshot(
                as: SettingsRoute(Self.settingsRoute)
            )
            collapseSpaces = snapshot.bool(NormalizeDomain.collapseSpacesSettingKey) ?? true
        }

        let result = NormalizeDomain.normalize(text, collapseSpaces: collapseSpaces)
        try context.checkCancellation()
        return NormalizeOutput(text: result.text, changed: result.changed)
    }
}

// MARK: - 服务 Provider

/// 文本统计服务输入。
struct TextStatsInput: Codable, Sendable, Equatable {
    let text: String
}

/// 文本统计服务输出：码点数与行数。
struct TextStatsOutput: Codable, Sendable, Equatable {
    let codePointCount: Int
    let lineCount: Int
}

/// 文本统计 Provider：演示类型化服务实现（与命令共用领域逻辑风格）。
struct TextStatsProvider: ServiceProvider {
    typealias Input = TextStatsInput
    typealias Output = TextStatsOutput

    func invoke(_ input: TextStatsInput, context: any OperationContext) async throws -> TextStatsOutput {
        try context.checkCancellation()
        let lines = input.text.components(separatedBy: "\n")
        return TextStatsOutput(
            codePointCount: input.text.unicodeScalars.count,
            lineCount: max(lines.count, input.text.isEmpty ? 0 : 1)
        )
    }
}

// MARK: - 模块与原生插件

/// 文本整理模块：只组装 Handler 与 Provider。
@MainActor
final class TextToolsModule: PluginModule {
    /// 命令 ID（与清单 contributions.commands[0].id 一致）。
    static let commandID = "com.example.text-tools.normalize"
    /// 契约 ID / 方法 ID（示例冻结契约 1.0.0）。
    static let contractID = "com.example.contract.text-tools"
    static let methodID = "text-tools.stats"

    let commandDefinition: CommandDefinition<NormalizeInput, NormalizeOutput>
    let serviceDefinition: ServiceDefinition<TextStatsInput, TextStatsOutput>

    /// 用公开初始化器完成命令与服务定义（schema 为受限 JSON Schema 子集）。
    init() throws {
        let inputSchema = JSONSchema(
            types: [.object],
            properties: [
                "text": JSONSchema(types: [.string], maxLength: NormalizeDomain.maxInputCodePoints),
                "collapseSpaces": JSONSchema(types: [.boolean])
            ],
            required: ["text"],
            additionalProperties: false
        )
        let outputSchema = JSONSchema(
            types: [.object],
            properties: [
                "text": JSONSchema(types: [.string], maxLength: NormalizeDomain.maxInputCodePoints),
                "changed": JSONSchema(types: [.boolean])
            ],
            required: ["text", "changed"],
            additionalProperties: false
        )
        commandDefinition = CommandDefinition(
            id: try CommandID(Self.commandID),
            inputSchema: inputSchema,
            outputSchema: outputSchema,
            effect: .pure
        )
        serviceDefinition = ServiceDefinition(
            contractID: try ServiceContractID(Self.contractID),
            contractVersion: try SemanticVersion(parsing: "1.0.0"),
            methodID: try MethodID(Self.methodID),
            inputSchema: inputSchema,
            outputSchema: JSONSchema(
                types: [.object],
                properties: [
                    "codePointCount": JSONSchema(types: [.integer], minimum: .int(0)),
                    "lineCount": JSONSchema(types: [.integer], minimum: .int(0))
                ],
                required: ["codePointCount", "lineCount"],
                additionalProperties: false
            ),
            effect: .pure
        )
    }

    /// 注册：绑定命令与服务实现；不启动监听、不执行业务调用。
    func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(commandDefinition, handler: NormalizeCommandHandler())
        try registrar.service(serviceDefinition, provider: TextStatsProvider())
    }
}

/// 文本整理原生插件：激活时读取配置快照并登记运行令牌；
/// 停用时清理（可重复调用；未激活完成的实例也能清理）。
@MainActor
final class TextToolsNativePlugin: NativePlugin {
    private let module: TextToolsModule
    private(set) var trackedTokens: [ScopeTrackedToken] = []
    private(set) var activatedGenerations: [RuntimeIdentity] = []
    private(set) var deactivationReasons: [DeactivationReason] = []

    init(module: TextToolsModule) {
        self.module = module
    }

    /// 激活：登记配置读取令牌（演示 PluginScope 跟踪契约）。
    /// 部分失败时宿主仍会调用 deactivate 完成清理。
    func activate(context: any PluginContext) async throws {
        // 读取一次配置快照（激活期快照，配置变化从后续操作生效）。
        let snapshot = try await context.settings.snapshot(
            as: SettingsRoute(NormalizeCommandHandler.settingsRoute)
        )
        _ = snapshot.bool(NormalizeDomain.collapseSpacesSettingKey) ?? true

        let token = try ScopeTrackedToken(kind: .task, identifier: "text-tools-warmup")
        try await context.scope.track(token: token)
        trackedTokens.append(token)
        activatedGenerations.append(context.runtime)
    }

    /// 停用：可重复调用；本示例无长期监听，只需记录与清理状态。
    func deactivate(reason: DeactivationReason) async {
        deactivationReasons.append(reason)
        trackedTokens.removeAll()
    }
}
