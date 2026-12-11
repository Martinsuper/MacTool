//
// InputEnhancerPlugin.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/InputEnhancer
//
// 输入增强插件装配面（T45）：
// - 清单工厂：插件 com.example.input-enhancer（原生 inProcess)，
//   命令 health / reset-health（命名空间规则只允许小写 ASCII，简报
//   的 resetHealth 口径在清单层落为 reset-health)、设置路由与
//   input.observe 能力声明；清单经 ManifestValidator 全量校验；
// - 原生模块只组装：健康查询 / 健康重置两命令处理器绑定同一引擎；
// - 原生插件生命周期：激活读取一次设置快照 → 解码设置 → 替换引擎
//   规则 → 总开关启用时经引擎 activate()（内含权限复查与订阅），
//   关闭时确保引擎停止；停用幂等停引擎并废弃本地令牌记账；
// - 本文件仅导入 Foundation 与 PluginSDK；事件订阅经引擎注入的
//   投递缝隙，真实 Tap 由宿主装配层桥接（本波次不拉真实 Tap）。//
// 能力 ID 为已校验字面量常量，构造失败属编程错误而非运行时输入，故豁免 force_try。
// swiftlint:disable force_try

import Foundation
import PluginSDK

// MARK: - 命令输入

/// 健康查询命令输入：空对象（无参数）。
public struct InputEnhancerHealthInput: Codable, Sendable, Equatable {
    /// 公开构造。
    public init() {}
}

/// 健康重置命令输入：空对象（无参数）。
public struct InputEnhancerResetHealthInput: Codable, Sendable, Equatable {
    /// 公开构造。
    public init() {}
}

// MARK: - 清单工厂

/// 输入增强清单单点来源（身份、命令、设置 schema 与清单 JSON）。
/// 模块定义与清单共用同一份 JSONSchema，避免声明与绑定漂移。
public enum InputEnhancerManifestBuilder {
    /// 插件命名空间 ID。
    public static let pluginIDRaw = "com.example.input-enhancer"
    /// 健康查询命令 ID。
    public static let healthCommandIDRaw = "com.example.input-enhancer.health"
    /// 健康重置命令 ID（resetHealth 的小写连字符清单形态）。
    public static let resetHealthCommandIDRaw = "com.example.input-enhancer.reset-health"
    /// 设置路由。
    public static let settingsRouteRaw = "com.example.input-enhancer.general"
    /// 系统能力 ID（引擎权限缝隙查询对象）。
    public static let capabilityIDRaw = "input.observe"
    /// 插件展示名。
    public static let pluginName = "输入增强"
    /// 健康命令标题。
    public static let healthCommandTitle = "输入增强健康状态"
    /// 重置命令标题。
    public static let resetHealthCommandTitle = "重置输入增强健康计数"
    /// 能力用途说明。
    public static let capabilityPurpose = "监听输入事件并按规则改写"

    /// 系统能力 ID（已校验常量）。
    public static let capabilityID: CapabilityID = try! CapabilityID(capabilityIDRaw)
// swiftlint:enable force_try

    /// 健康命令输入 Schema：空对象，额外字段拒绝。
    public static let emptyInputSchema = JSONSchema(
        types: [.object],
        properties: [:],
        additionalProperties: false
    )

    /// 健康快照输出 Schema：计数字段必填，status 三值枚举，
    /// diagnosticCategory 可选；额外字段拒绝。
    public static let healthOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "ruleCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "hitCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "filteredSyntheticCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "suppressedEventCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "clampOverflowCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "droppedLateEventCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "subscriptionCount": JSONSchema(types: [.integer], minimum: .int(0)),
            "status": JSONSchema(
                types: [.string],
                enum: [.string("inactive"), .string("active"), .string("degraded")]
            ),
            "diagnosticCategory": JSONSchema(types: [.string])
        ],
        required: [
            "ruleCount", "hitCount", "filteredSyntheticCount", "suppressedEventCount",
            "clampOverflowCount", "droppedLateEventCount", "subscriptionCount", "status"
        ],
        additionalProperties: false
    )

    /// 设置 Schema：enabled 布尔（默认 true）、rules 数组（默认空）；
    /// 规则元素结构约束（matcher / action 对象必填）与深层合法性由
    /// InputEnhancerSettings 解码器逐条校验并定位索引。
    public static let settingsSchema = JSONSchema(
        types: [.object],
        properties: [
            "enabled": JSONSchema(
                types: [.boolean],
                defaultValue: .bool(true)
            ),
            "rules": JSONSchema(
                types: [.array],
                items: JSONSchema(
                    types: [.object],
                    properties: [
                        "matcher": JSONSchema(types: [.object]),
                        "action": JSONSchema(types: [.object])
                    ],
                    required: ["matcher", "action"],
                    additionalProperties: false
                ),
                defaultValue: .array([])
            )
        ],
        additionalProperties: false
    )

    /// 原生（inProcess）形态的清单 JSONValue：持续监听型插件，
    /// 激活事件为 onStartup；能力声明 input.observe。
    public static func manifestJSONValue() -> JSONValue {
        .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(pluginIDRaw),
            "name": .string(pluginName),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string(PluginExecutionMode.inProcess.rawValue),
                "module": .string("InputEnhancerPluginModule"),
                "entrySymbol": .string("mactool_input_enhancer_entry")
            ]),
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array([.string("onStartup")]),
            "capabilities": .array([.object([
                "id": .string(capabilityIDRaw),
                "purpose": .string(capabilityPurpose)
            ])]),
            "requires": .array([]),
            "provides": .array([]),
            "contributions": .object([
                "commands": .array([
                    .object([
                        "id": .string(healthCommandIDRaw),
                        "title": .string(healthCommandTitle),
                        "inputSchema": emptyInputSchema.jsonRepresentation,
                        "outputSchema": healthOutputSchema.jsonRepresentation,
                        "effect": .string(EffectKind.pure.rawValue)
                    ]),
                    .object([
                        "id": .string(resetHealthCommandIDRaw),
                        "title": .string(resetHealthCommandTitle),
                        "inputSchema": emptyInputSchema.jsonRepresentation,
                        "outputSchema": healthOutputSchema.jsonRepresentation,
                        "effect": .string(EffectKind.localMutation.rawValue)
                    ])
                ]),
                "menus": .array([.object([
                    "location": .string("tools"),
                    "command": .string(healthCommandIDRaw)
                ])]),
                "settings": .array([.object([
                    "route": .string(settingsRouteRaw),
                    "title": .string(pluginName),
                    "schema": settingsSchema.jsonRepresentation
                ])])
            ])
        ])
    }

    /// 清单 JSON 文本（供 ManifestValidator 校验使用）。
    public static func manifestJSON() -> String {
        if let text = String(
            bytes: StrictJSON.encode(manifestJSONValue()), encoding: .utf8
        ) {
            return text
        }
        return ""
    }

    /// 解析为强类型清单；调用方应先用 `ManifestValidator` 全量校验。
    public static func manifest() throws -> PluginManifest {
        try PluginManifest(json: StrictJSON.parse(manifestJSON()), path: .root)
    }
}

// MARK: - 命令处理器

/// 健康查询处理器：检查取消后返回引擎健康快照（纯读）。
public struct InputEnhancerHealthHandler: CommandHandler {
    public typealias Input = InputEnhancerHealthInput
    public typealias Output = InputEnhancerHealthSnapshot

    /// 共享引擎实例（模块与原生插件共用同一引用）。
    public let engine: InputEnhancerEngine

    /// 公开构造。
    public init(engine: InputEnhancerEngine) {
        self.engine = engine
    }

    public func execute(
        _ input: InputEnhancerHealthInput, context: any OperationContext
    ) async throws -> InputEnhancerHealthSnapshot {
        try context.checkCancellation()
        return engine.healthSnapshot()
    }
}

/// 健康重置处理器：清空计数与故障标记后返回重置后快照，
/// 不改变规则本身。
public struct InputEnhancerResetHealthHandler: CommandHandler {
    public typealias Input = InputEnhancerResetHealthInput
    public typealias Output = InputEnhancerHealthSnapshot

    /// 共享引擎实例。
    public let engine: InputEnhancerEngine

    /// 公开构造。
    public init(engine: InputEnhancerEngine) {
        self.engine = engine
    }

    public func execute(
        _ input: InputEnhancerResetHealthInput, context: any OperationContext
    ) async throws -> InputEnhancerHealthSnapshot {
        try context.checkCancellation()
        engine.resetHealth()
        return engine.healthSnapshot()
    }
}

// MARK: - 模块

/// 输入增强模块：只组装健康 / 重置处理器，不启动监听、不执行业务。
@MainActor
public final class InputEnhancerPluginModule: PluginModule {
    /// 共享引擎实例（与原生插件本体共用同一引用）。
    public let engine: InputEnhancerEngine
    /// 健康命令定义（与清单贡献共用同一 Schema 单点来源）。
    public let healthDefinition: CommandDefinition<
        InputEnhancerHealthInput, InputEnhancerHealthSnapshot
    >
    /// 重置命令定义。
    public let resetHealthDefinition: CommandDefinition<
        InputEnhancerResetHealthInput, InputEnhancerHealthSnapshot
    >

    /// 公开构造。
    public init(engine: InputEnhancerEngine) throws {
        self.engine = engine
        self.healthDefinition = CommandDefinition(
            id: try CommandID(InputEnhancerManifestBuilder.healthCommandIDRaw),
            inputSchema: InputEnhancerManifestBuilder.emptyInputSchema,
            outputSchema: InputEnhancerManifestBuilder.healthOutputSchema,
            effect: .pure
        )
        self.resetHealthDefinition = CommandDefinition(
            id: try CommandID(InputEnhancerManifestBuilder.resetHealthCommandIDRaw),
            inputSchema: InputEnhancerManifestBuilder.emptyInputSchema,
            outputSchema: InputEnhancerManifestBuilder.healthOutputSchema,
            effect: .localMutation
        )
    }

    /// 注册：绑定健康查询与健康重置处理器。
    public func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(
            healthDefinition,
            handler: InputEnhancerHealthHandler(engine: engine)
        )
        try registrar.command(
            resetHealthDefinition,
            handler: InputEnhancerResetHealthHandler(engine: engine)
        )
    }
}

// MARK: - 原生插件本体

/// 输入增强原生插件：激活时读取设置快照并接引擎启停；停用时
/// 幂等停引擎（订阅归零），宿主作用域随后统一回收登记令牌。
@MainActor
public final class InputEnhancerNativePlugin: NativePlugin {
    /// 共享引擎实例。
    public let engine: InputEnhancerEngine

    /// 已登记到运行作用域的令牌（启用激活时登记，停用时清空本地记账）。
    public private(set) var trackedTokens: [ScopeTrackedToken] = []
    /// 每次激活的运行身份（代次观测）。
    public private(set) var activatedRuntimes: [RuntimeIdentity] = []
    /// 每次停用调用的原因（停用可重复调用）。
    public private(set) var deactivationReasons: [DeactivationReason] = []

    /// 公开构造。
    public init(engine: InputEnhancerEngine) {
        self.engine = engine
    }

    /// 激活：读取一次设置快照 → 解码（非法设置整单拒绝，激活失败）→
    /// 替换引擎规则 → 总开关启用时经引擎激活（权限复查不通过则
    /// 以 permissionDenied 结构化拒绝且不订阅），关闭时确保停引擎。
    public func activate(context: any PluginContext) async throws {
        let route = try SettingsRoute(InputEnhancerManifestBuilder.settingsRouteRaw)
        let snapshot = try await context.settings.snapshot(as: route)
        let settings = try InputEnhancerSettings(json: snapshot.values)
        engine.replaceRules(settings.rules)

        if settings.enabled {
            try await engine.activate()
            let token = try ScopeTrackedToken(
                kind: .listener, identifier: "input-enhancer-input-tap"
            )
            try await context.scope.track(token: token)
            trackedTokens.append(token)
        } else {
            engine.stop()
        }
        activatedRuntimes.append(context.runtime)
    }

    /// 停用：幂等停引擎并记录原因；重复调用无副作用。
    public func deactivate(reason: DeactivationReason) async {
        engine.stop()
        trackedTokens.removeAll()
        deactivationReasons.append(reason)
    }
}
