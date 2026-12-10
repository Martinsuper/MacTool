//
// TextToolsExternalPlugin.swift
// MacTool 插件平台 · MacToolPlatformTests · SamplePlugins/TextToolsExternal
//
// T21 文本整理外部示例的插件侧实现（与原生示例 T15 同源）：
// - 本文件被 MacToolPlatformTests 目标与真实外部子进程
//   （测试期由 SPM 以源码形式编译的独立可执行文件）共同使用，确保
//   外部进程与测试宿主看到的是同一份 Handler/Module/Descriptor 代码；
// - 领域计算直接复用 T15 的 `TextToolsDomain`（同源文件随子进程一并
//   编译），本文件不复制任何领域逻辑；命令、设置路由与 Schema 单点
//   复用 `TextToolsManifestBuilder`，与 `com.example.text-tools`
//   清单保持一致（清单形态差异：本示例为 process 形态，见下方
//   `TextToolsExternalManifestBuilder`）；
// - Handler 行为与 T15 一致：检查取消 → 校验长度 → 经反向 RPC
//   （`settings.snapshot`）读取一次设置快照 → 显式参数逐项覆盖 →
//   调用 `TextToolsDomain` 纯计算 → 返回前复检取消；零系统剪贴板
//   访问、不向 stdout 写任何日志（stdout 只允许 RPC 帧）；
// - 测试门闩：输入文本命中 `TextToolsExternalGate.blockedTextPrefix`
//   前缀时，Handler 先发 `task.progress` 通知（宿主确定性同步点），
//   再协作循环等待取消（`checkCancellation` + `Task.yield`，绝不
//   使用真实睡眠）；见到取消后经反向 `capability.request` 挂起于
//   宿主门闩，直到宿主放行才以 cancelled 终态交付——使宿主能确定性
//   断言“取消确认（accepted）不是终态”；未命中前缀时行为与生产
//   示例完全一致；
// - 本文件不得出现顶层 `@main`（子进程入口由测试夹具以嵌入源码
//   字符串写入临时 SPM 工程编译，避免与测试目标链接冲突）。//

import CoreTypes
import ExtensionTransport
import Foundation
import PluginSDK

// MARK: - 测试门闩常量（子进程与宿主测试共享）

/// 外部示例测试门闩约定：命中前缀的输入在子进程内挂起等待取消。
public enum TextToolsExternalGate {
    /// 阻塞触发前缀（宿主测试以该前缀文本发起长耗时操作）。
    public static let blockedTextPrefix = "__T21_BLOCK__"
    /// 子进程进入门闩后发送的 `task.progress` 消息（宿主同步点）。
    public static let enteredProgressMessage = "t21-gate-entered"
    /// 宿主侧屏障阶段名（进度通知到达时登记）。
    public static let enteredPhase = "text-tools-external:gate-entered"
    /// 见到取消后经能力往返挂于宿主门闩时的屏障阶段名。
    public static let cancelledHoldingPhase = "text-tools-external:cancelled-holding"
    /// 门闩能力 ID（仅测试门闩往返使用，非生产能力声明）。
    public static let gateCapabilityIDRaw = "com.example.text-tools.gate"
}

// MARK: - 命令处理器

/// 文本整理外部命令处理器：单次设置快照、显式参数优先、纯领域计算。
public struct TextToolsExternalNormalizeHandler: CommandHandler {
    public typealias Input = TextToolsNormalizeInput
    public typealias Output = TextToolsNormalizeOutput

    public init() {}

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

        // 显式参数逐项优先；缺省回退快照值；快照缺字段时回退领域默认值。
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

        // 测试门闩：命中前缀时先通知宿主已进入挂起点，再协作等待取消。
        // 取消经 task.cancel（操作上下文置位）或 rpc.cancel（分发任务
        // 取消）到达后退出等待循环；随后经反向 capability.request
        // 挂起于宿主门闩（宿主确定性同步点），放行后以 cancelled
        // 终态交付——取消确认本身不是终态。
        if text.hasPrefix(TextToolsExternalGate.blockedTextPrefix) {
            await context.events.progress(
                try ProgressEvent(message: TextToolsExternalGate.enteredProgressMessage)
            )
            var cancellationSeen = false
            while !cancellationSeen {
                do {
                    try context.checkCancellation()
                } catch {
                    cancellationSeen = true
                    break
                }
                await Task.yield()
            }
            let gateDefinition = try CapabilityDefinition(
                capabilityID: try CapabilityID(TextToolsExternalGate.gateCapabilityIDRaw),
                purpose: "T21 外部示例测试门闩",
                effect: .pure
            )
            _ = try await context.capabilities.request(
                definition: gateDefinition,
                input: .object(["stage": .string("cancelled-holding")]),
                operation: context
            )
            // 能力往返成功返回时仍须以取消终态交付（绝不伪造成功）。
            try context.checkCancellation()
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

/// 文本整理外部模块：只组装 Handler（清单命令绑定），不启动监听、不执行业务。
@MainActor
public final class TextToolsExternalPluginModule: PluginModule {
    /// 命令与处理器共用的类型化定义（清单 Schema 单点来源）。
    public let commandDefinition: CommandDefinition<
        TextToolsNormalizeInput, TextToolsNormalizeOutput
    >

    public init() throws {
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
            handler: TextToolsExternalNormalizeHandler()
        )
    }
}

// MARK: - 插件本体（进程侧）

/// 文本整理外部插件本体：激活/停用只记录运行事实，不持有后台任务、
/// 租约或监听；停用可重复调用，作用域回收后无残留。
@MainActor
public final class TextToolsExternalPlugin: NativePlugin {
    /// 每次激活的运行身份（代次观测）。
    public private(set) var activatedRuntimes: [RuntimeIdentity] = []
    /// 每次停用调用的原因（次数即数组长度；停用可重复调用）。
    public private(set) var deactivationReasons: [DeactivationReason] = []

    public init() {}

    public func activate(context: any PluginContext) async throws {
        activatedRuntimes.append(context.runtime)
    }

    public func deactivate(reason: DeactivationReason) async {
        deactivationReasons.append(reason)
    }
}

// MARK: - 外部描述与实例工厂（子进程入口与宿主测试共用）

/// 外部插件静态描述与实例工厂：身份/版本与清单
/// （`com.example.text-tools` 1.0.0）一致，声明 text.normalize 命令。
public enum TextToolsExternalDescriptorFactory {
    /// 构造进程入口静态描述（握手自报与暂存注册完整性校验依据）。
    public static func makeDescriptor() throws -> ExternalPluginDescriptor {
        ExternalPluginDescriptor(
            identity: PluginIdentity(
                pluginID: try PluginID(TextToolsManifestBuilder.pluginIDRaw),
                pluginVersion: try SemanticVersion(parsing: "1.0.0")
            ),
            supportedProtocolVersions: [.v1],
            supportedFeatures: ["typedCommands"],
            limits: .defaults,
            serviceContracts: [],
            declaredCommandIDs: [
                try CommandID(TextToolsManifestBuilder.commandIDRaw)
            ],
            declaredServices: []
        )
    }

    /// 每次激活新建的运行实例（模块 + 本体同代次装配）。
    @MainActor
    public static func makeInstance() throws -> ExternalPluginInstance {
        let module = try TextToolsExternalPluginModule()
        return ExternalPluginInstance(
            module: module,
            plugin: TextToolsExternalPlugin()
        )
    }
}

// MARK: - process 形态清单（与 T15 原生清单共用身份/Schema）

/// 文本整理外部（process）清单的单点来源：与 T15 原生示例共用插件
/// ID、命令 ID、设置路由与全部 Schema，仅执行形态为独立进程。
public enum TextToolsExternalManifestBuilder {
    /// process 形态的清单 JSONValue；`effect` 可注入副作用类别
    /// （默认与原生示例一致的 `pure`；端到端测试的突杀裁决用例会以
    /// `remoteMutation` 变体验证宿主按清单副作用分类裁决）。
    public static func manifestJSONValue(effect: EffectKind = .pure) -> JSONValue {
        .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(TextToolsManifestBuilder.pluginIDRaw),
            "name": .string(TextToolsManifestBuilder.pluginName),
            "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string(PluginExecutionMode.process.rawValue),
                "protocolVersion": .number(.int(1)),
                "entrypoints": .object([
                    "macos-arm64": .string("bin/macos-arm64/text-tools"),
                    "macos-x86_64": .string("bin/macos-x86_64/text-tools")
                ])
            ]),
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array([
                .string("onCommand:\(TextToolsManifestBuilder.commandIDRaw)")
            ]),
            "capabilities": .array([]),
            "requires": .array([]),
            "provides": .array([]),
            "contributions": .object([
                "commands": .array([.object([
                    "id": .string(TextToolsManifestBuilder.commandIDRaw),
                    "title": .string(TextToolsManifestBuilder.commandTitle),
                    "inputSchema": TextToolsManifestBuilder.inputSchema.jsonRepresentation,
                    "outputSchema": TextToolsManifestBuilder.outputSchema.jsonRepresentation,
                    "effect": .string(effect.rawValue)
                ])]),
                "menus": .array([.object([
                    "location": .string("tools"),
                    "command": .string(TextToolsManifestBuilder.commandIDRaw)
                ])]),
                "settings": .array([.object([
                    "route": .string(TextToolsManifestBuilder.settingsRouteRaw),
                    "title": .string(TextToolsManifestBuilder.pluginName),
                    "schema": TextToolsManifestBuilder.settingsSchema.jsonRepresentation
                ])])
            ])
        ])
    }

    /// 清单 JSON 文本（供 ManifestValidator 校验与夹具对照使用）。
    public static func manifestJSON(effect: EffectKind = .pure) -> String {
        String(decoding: StrictJSON.encode(manifestJSONValue(effect: effect)), as: UTF8.self)
    }

    /// 解析为强类型清单；调用方应先用 `ManifestValidator.validateManifest`
    /// 确认无问题（本函数只做结构化解码，解析失败抛错不静默降级）。
    public static func manifest(effect: EffectKind = .pure) throws -> PluginManifest {
        try PluginManifest(
            json: StrictJSON.parse(manifestJSON(effect: effect)), path: .root
        )
    }
}
