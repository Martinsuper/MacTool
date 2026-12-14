//
// ComplianceFixture.swift
// MacTool 插件平台 · MacToolPluginTool（应用层组装面，不导入 AppKit/SwiftUI）
//
// T38 合规夹具插件（工具内自带、供运行器专用）：提供确定性命令面
// （回显变换、权限拒绝、流式分块、挂起、资源回显），处理逻辑与
// 原生/外部共用同一实现（单一事实源），不依赖任何测试目标代码。
// - 子命令 `test` 的原生执行器以进程内形式装配本夹具；外部执行器
//   经内存 RPC 通道对或子进程（隐藏 `compliance-fixture` 入口）驱动
//   同一模块；
// - 夹具只使用合成确定性输入，不访问系统能力、不读写设置、不写
//   stdout 日志（进程形态下 stdout 只允许 RPC 帧）；
// - 资源场景经 SDK `ResourceAccess` + T24 `ChunkedResourceClient`
//   完成 create→write→seal→read 往返，并以错误摘要的块写入验证
//   篡改拒绝（拒绝事实编码进输出，运行器据此判定）。

import CoreTypes
import ExtensionTransport
import Foundation
import PluginKernel
import PluginSDK

// MARK: - 夹具身份常量

/// 合规夹具插件的单一来源常量（清单、描述符与场景共用）。
public enum ComplianceFixtureIDs {
    /// 插件 ID。
    public static let pluginIDRaw = "com.example.compliance-fixture"
    /// 插件展示名。
    public static let pluginName = "合规夹具"
    /// 回显变换命令 ID。
    public static let echoCommandIDRaw = "com.example.compliance-fixture.echo"
    /// 权限拒绝命令 ID（确定性负例）。
    public static let deniedCommandIDRaw = "com.example.compliance-fixture.denied"
    /// 流式分块命令 ID。
    public static let streamCommandIDRaw = "com.example.compliance-fixture.stream"
    /// 挂起命令 ID（超时场景）。
    public static let hangCommandIDRaw = "com.example.compliance-fixture.hang"
    /// 资源往返命令 ID。
    public static let resourceCommandIDRaw = "com.example.compliance-fixture.resource"

    /// 全部命令 ID（按场景声明顺序）。
    public static var allCommandIDRaws: [String] {
        [echoCommandIDRaw, deniedCommandIDRaw, streamCommandIDRaw, hangCommandIDRaw, resourceCommandIDRaw]
    }

    /// 流式场景的宿主分配流 ID（由场景输入携带，处理器不得自创流）。
    public static let streamIDRaw = "stream-compliance-1"
    /// 流式场景媒体类型。
    public static let streamMediaType = "text/plain"
    /// 挂起处理器进入挂起点时发送的进度消息（宿主确定性同步点）。
    public static let hangEnteredMessage = "compliance-hang-entered"
    /// 版本（与清单一致）。
    public static let versionRaw = "1.0.0"
}

// MARK: - 领域变换（单一事实源）

/// 夹具确定性领域变换：回显拼接与资源内容均为纯函数。
public enum ComplianceFixtureDomain {
    /// 回显变换：文本与后缀拼接；changed 表示输出与输入是否不同。
    public static func echoTransform(
        _ text: String, suffix: String?
    ) -> (text: String, changed: Bool) {
        let output = text + (suffix ?? "")
        return (output, output != text)
    }

    /// 资源场景固定合成内容（多块分片）。
    public static let resourceContent = "compliance-chunked-payload-0123456789"
    /// 资源场景分块大小（字节；多块往返）。
    public static let resourceChunkBytes = 8
}

// MARK: - 类型化输入输出

/// 回显命令输入。
public struct ComplianceEchoInput: Codable, Sendable {
    /// 原始文本。
    public let text: String
    /// 可选后缀。
    public let suffix: String?

    public init(text: String, suffix: String? = nil) {
        self.text = text
        self.suffix = suffix
    }
}

/// 回显命令输出。
public struct ComplianceEchoOutput: Codable, Sendable {
    /// 变换后文本。
    public let text: String
    /// 与输入是否不同。
    public let changed: Bool

    public init(text: String, changed: Bool) {
        self.text = text
        self.changed = changed
    }
}

/// 权限拒绝命令输入。
public struct ComplianceDeniedInput: Codable, Sendable {
    /// 原始文本（不回显到错误诊断）。
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

/// 权限拒绝命令输出（正常路径不返回）。
public struct ComplianceDeniedOutput: Codable, Sendable {
    /// 占位文本。
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

/// 流式命令输入：宿主分配的流 ID 与待交付分块序列。
public struct ComplianceStreamInput: Codable, Sendable {
    /// 宿主分配的流标识字符串。
    public let streamID: String
    /// 按序追加的正文块。
    public let chunks: [String]

    public init(streamID: String, chunks: [String]) {
        self.streamID = streamID
        self.chunks = chunks
    }
}

/// 流式命令输出：处理器侧计数（最终 lastSeq 由宿主交付侧判定）。
public struct ComplianceStreamOutput: Codable, Sendable {
    /// 流标识字符串。
    public let streamID: String
    /// 已追加块数。
    public let chunkCount: Int
    /// 处理器预期 lastSeq（自 1 起连续追加）。
    public let lastSeq: Int64

    public init(streamID: String, chunkCount: Int, lastSeq: Int64) {
        self.streamID = streamID
        self.chunkCount = chunkCount
        self.lastSeq = lastSeq
    }
}

/// 挂起命令输入。
public struct ComplianceHangInput: Codable, Sendable {
    /// 标签（不回显到诊断）。
    public let label: String

    public init(label: String) {
        self.label = label
    }
}

/// 挂起命令输出（正常路径不返回）。
public struct ComplianceHangOutput: Codable, Sendable {
    /// 占位文本。
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

/// 资源往返命令输入。
public struct ComplianceResourceInput: Codable, Sendable {
    /// 合成正文内容。
    public let content: String
    /// 是否执行篡改负例写入。
    public let tamper: Bool

    public init(content: String, tamper: Bool) {
        self.content = content
        self.tamper = tamper
    }
}

/// 资源往返命令输出。
public struct ComplianceResourceOutput: Codable, Sendable {
    /// 整对象 SHA-256。
    public let sha256: String
    /// 总字节数。
    public let byteLength: Int64
    /// 分块下载重组后的正文（与输入比对由运行器判定）。
    public let roundtrip: String
    /// 篡改块是否被拒绝（期望 true）。
    public let tamperRejected: Bool

    public init(sha256: String, byteLength: Int64, roundtrip: String, tamperRejected: Bool) {
        self.sha256 = sha256
        self.byteLength = byteLength
        self.roundtrip = roundtrip
        self.tamperRejected = tamperRejected
    }
}

// MARK: - 命令处理器（单一实现，原生/外部共用）

/// 回显变换处理器：纯计算，无副作用。
public struct ComplianceEchoHandler: CommandHandler {
    public typealias Input = ComplianceEchoInput
    public typealias Output = ComplianceEchoOutput

    public init() {}

    public func execute(
        _ input: ComplianceEchoInput, context: any OperationContext
    ) async throws -> ComplianceEchoOutput {
        try context.checkCancellation()
        let result = ComplianceFixtureDomain.echoTransform(input.text, suffix: input.suffix)
        try context.checkCancellation()
        return ComplianceEchoOutput(text: result.text, changed: result.changed)
    }
}

/// 权限拒绝处理器：确定性权限负例，恒抛结构化 permissionDenied。
public struct ComplianceDeniedHandler: CommandHandler {
    public typealias Input = ComplianceDeniedInput
    public typealias Output = ComplianceDeniedOutput

    public init() {}

    public func execute(
        _ input: ComplianceDeniedInput, context: any OperationContext
    ) async throws -> ComplianceDeniedOutput {
        try context.checkCancellation()
        throw PluginError.permissionDenied(
            "合规夹具权限拒绝（确定性负例）",
            operationID: context.identity.operationID
        )
    }
}

/// 流式处理器：按序追加宿主分配流的全部块（awaitDelivery 语义由
/// 事件出口保证逐块交付确认；序号与 lastSeq 由宿主侧判定）。
public struct ComplianceStreamHandler: CommandHandler {
    public typealias Input = ComplianceStreamInput
    public typealias Output = ComplianceStreamOutput

    public init() {}

    public func execute(
        _ input: ComplianceStreamInput, context: any OperationContext
    ) async throws -> ComplianceStreamOutput {
        try context.checkCancellation()
        let streamID = try StreamID(input.streamID)
        for chunk in input.chunks {
            try context.checkCancellation()
            try await context.events.append(chunk, to: streamID)
        }
        try context.checkCancellation()
        return ComplianceStreamOutput(
            streamID: input.streamID,
            chunkCount: input.chunks.count,
            lastSeq: Int64(input.chunks.count)
        )
    }
}

/// 挂起处理器：先发进度通知（宿主同步点），再协作循环等待取消；
/// 绝不使用真实睡眠，取消经 checkCancellation 确定性退出。
public struct ComplianceHangHandler: CommandHandler {
    public typealias Input = ComplianceHangInput
    public typealias Output = ComplianceHangOutput

    public init() {}

    public func execute(
        _ input: ComplianceHangInput, context: any OperationContext
    ) async throws -> ComplianceHangOutput {
        try context.checkCancellation()
        await context.events.progress(
            try ProgressEvent(message: ComplianceFixtureIDs.hangEnteredMessage)
        )
        while !Task.isCancelled {
            do {
                try context.checkCancellation()
            } catch let error as PluginError {
                throw error
            } catch {
                throw PluginError.cancelled(
                    "挂起处理器被取消", operationID: context.identity.operationID
                )
            }
            await Task.yield()
        }
        throw PluginError.cancelled(
            "挂起处理器被取消", operationID: context.identity.operationID
        )
    }
}

/// 资源往返处理器：经 T24 分块客户端完成 create→write→seal→read
/// 往返与篡改拒绝探测；全部租约在使用后释放（不残留占用）。
public struct ComplianceResourceHandler: CommandHandler {
    public typealias Input = ComplianceResourceInput
    public typealias Output = ComplianceResourceOutput

    public init() {}

    public func execute(
        _ input: ComplianceResourceInput, context: any OperationContext
    ) async throws -> ComplianceResourceOutput {
        try context.checkCancellation()
        let configuration = try ChunkedResourceClientConfiguration(
            chunkBytes: ComplianceFixtureDomain.resourceChunkBytes,
            maxConcurrentReads: 2
        )
        let client = ChunkedResourceClient(access: context.resources, configuration: configuration)
        let media = try ResourceMediaMetadata(
            json: .object(["mediaType": .string("application/octet-stream")]),
            path: .root
        )
        let content = Data(input.content.utf8)
        let outcome = try await client.upload(
            content, purpose: "合规资源往返", media: media, operation: context
        )
        let downloaded: Data
        do {
            downloaded = try await client.downloadAll(
                resourceID: outcome.resourceID,
                leaseID: outcome.leaseID,
                byteLength: outcome.byteLength,
                operation: context
            )
        } catch {
            _ = try? await context.resources.release(
                ResourceReleaseRequest(
                    resourceID: outcome.resourceID, leaseID: outcome.leaseID
                ),
                operation: context
            )
            throw error
        }
        _ = try? await context.resources.release(
            ResourceReleaseRequest(
                resourceID: outcome.resourceID, leaseID: outcome.leaseID
            ),
            operation: context
        )

        var tamperRejected = false
        if input.tamper {
            let lease = try await context.resources.create(
                ResourceCreateRequest(
                    purpose: "合规篡改负例",
                    media: media,
                    expectedByteLength: 2
                ),
                operation: context
            )
            let forgedDigest = String(repeating: "0", count: 64)
            do {
                _ = try await context.resources.write(
                    ResourceWriteRequest(
                        resourceID: lease.resourceID,
                        leaseID: lease.leaseID,
                        offset: 0,
                        data: Data("XX".utf8),
                        sha256: forgedDigest
                    ),
                    operation: context
                )
            } catch {
                tamperRejected = true
            }
            _ = try? await context.resources.release(
                ResourceReleaseRequest(
                    resourceID: lease.resourceID, leaseID: lease.leaseID
                ),
                operation: context
            )
        }

        try context.checkCancellation()
        // 往返正文为夹具写入的 UTF-8 文本；非 UTF-8 时以空串表达，不臆测字节。
        let roundtripText: String
        if let decoded = String(bytes: downloaded, encoding: .utf8) {
            roundtripText = decoded
        } else {
            roundtripText = ""
        }
        return ComplianceResourceOutput(
            sha256: outcome.sha256,
            byteLength: outcome.byteLength,
            roundtrip: roundtripText,
            tamperRejected: tamperRejected
        )
    }
}

// MARK: - 模块与本体

/// 合规夹具模块：只组装五命令 Handler，Schema 与清单共用单点来源。
@MainActor
public final class ComplianceFixturePluginModule: PluginModule {
    /// 回显命令定义。
    public let echoDefinition: CommandDefinition<ComplianceEchoInput, ComplianceEchoOutput>
    /// 权限拒绝命令定义。
    public let deniedDefinition: CommandDefinition<ComplianceDeniedInput, ComplianceDeniedOutput>
    /// 流式命令定义。
    public let streamDefinition: CommandDefinition<ComplianceStreamInput, ComplianceStreamOutput>
    /// 挂起命令定义。
    public let hangDefinition: CommandDefinition<ComplianceHangInput, ComplianceHangOutput>
    /// 资源命令定义。
    public let resourceDefinition: CommandDefinition<ComplianceResourceInput, ComplianceResourceOutput>

    public init() throws {
        echoDefinition = CommandDefinition(
            id: try CommandID(ComplianceFixtureIDs.echoCommandIDRaw),
            inputSchema: ComplianceFixtureManifestBuilder.echoInputSchema,
            outputSchema: ComplianceFixtureManifestBuilder.echoOutputSchema,
            effect: .pure
        )
        deniedDefinition = CommandDefinition(
            id: try CommandID(ComplianceFixtureIDs.deniedCommandIDRaw),
            inputSchema: ComplianceFixtureManifestBuilder.deniedInputSchema,
            outputSchema: ComplianceFixtureManifestBuilder.deniedOutputSchema,
            effect: .pure
        )
        streamDefinition = CommandDefinition(
            id: try CommandID(ComplianceFixtureIDs.streamCommandIDRaw),
            inputSchema: ComplianceFixtureManifestBuilder.streamInputSchema,
            outputSchema: ComplianceFixtureManifestBuilder.streamOutputSchema,
            effect: .pure
        )
        hangDefinition = CommandDefinition(
            id: try CommandID(ComplianceFixtureIDs.hangCommandIDRaw),
            inputSchema: ComplianceFixtureManifestBuilder.hangInputSchema,
            outputSchema: ComplianceFixtureManifestBuilder.hangOutputSchema,
            effect: .pure
        )
        resourceDefinition = CommandDefinition(
            id: try CommandID(ComplianceFixtureIDs.resourceCommandIDRaw),
            inputSchema: ComplianceFixtureManifestBuilder.resourceInputSchema,
            outputSchema: ComplianceFixtureManifestBuilder.resourceOutputSchema,
            effect: .localMutation
        )
    }

    public func register(in registrar: any PluginRegistrar) throws {
        try registrar.command(echoDefinition, handler: ComplianceEchoHandler())
        try registrar.command(deniedDefinition, handler: ComplianceDeniedHandler())
        try registrar.command(streamDefinition, handler: ComplianceStreamHandler())
        try registrar.command(hangDefinition, handler: ComplianceHangHandler())
        try registrar.command(resourceDefinition, handler: ComplianceResourceHandler())
    }
}

/// 合规夹具本体：激活/停用只记录运行事实，不持有任务与租约。
@MainActor
public final class ComplianceFixturePlugin: NativePlugin {
    /// 每次激活的运行身份（代次观测）。
    public private(set) var activatedRuntimes: [RuntimeIdentity] = []
    /// 每次停用调用的原因。
    public private(set) var deactivationReasons: [DeactivationReason] = []

    public init() {}

    public func activate(context: any PluginContext) async throws {
        activatedRuntimes.append(context.runtime)
    }

    public func deactivate(reason: DeactivationReason) async {
        deactivationReasons.append(reason)
    }
}

// MARK: - 清单装配（inProcess / process 双形态共用命令面）

/// 合规夹具清单的单点来源：Schema 与命令元数据集中构造，
/// 模块定义与清单共用同一份 JSONSchema，避免漂移。
public enum ComplianceFixtureManifestBuilder {
    /// 回显输入 Schema。
    public static let echoInputSchema = JSONSchema(
        types: [.object],
        properties: [
            "text": JSONSchema(types: [.string], maxLength: 4096),
            "suffix": JSONSchema(types: [.string], maxLength: 4096)
        ],
        required: ["text"],
        additionalProperties: false
    )

    /// 回显输出 Schema。
    public static let echoOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "text": JSONSchema(types: [.string], maxLength: 8192),
            "changed": JSONSchema(types: [.boolean])
        ],
        required: ["text", "changed"],
        additionalProperties: false
    )

    /// 权限拒绝输入 Schema。
    public static let deniedInputSchema = JSONSchema(
        types: [.object],
        properties: [
            "text": JSONSchema(types: [.string], maxLength: 4096)
        ],
        required: ["text"],
        additionalProperties: false
    )

    /// 权限拒绝输出 Schema（正常路径不返回）。
    public static let deniedOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "text": JSONSchema(types: [.string], maxLength: 4096)
        ],
        required: ["text"],
        additionalProperties: false
    )

    /// 流式输入 Schema。
    public static let streamInputSchema = JSONSchema(
        types: [.object],
        properties: [
            "streamID": JSONSchema(types: [.string], maxLength: 256),
            "chunks": JSONSchema(
                types: [.array],
                items: JSONSchema(types: [.string], maxLength: 4096),
                minItems: 1
            )
        ],
        required: ["streamID", "chunks"],
        additionalProperties: false
    )

    /// 流式输出 Schema。
    public static let streamOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "streamID": JSONSchema(types: [.string], maxLength: 256),
            "chunkCount": JSONSchema(types: [.integer]),
            "lastSeq": JSONSchema(types: [.integer])
        ],
        required: ["streamID", "chunkCount", "lastSeq"],
        additionalProperties: false
    )

    /// 挂起输入 Schema。
    public static let hangInputSchema = JSONSchema(
        types: [.object],
        properties: [
            "label": JSONSchema(types: [.string], maxLength: 256)
        ],
        required: ["label"],
        additionalProperties: false
    )

    /// 挂起输出 Schema（正常路径不返回）。
    public static let hangOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "text": JSONSchema(types: [.string], maxLength: 4096)
        ],
        required: ["text"],
        additionalProperties: false
    )

    /// 资源输入 Schema。
    public static let resourceInputSchema = JSONSchema(
        types: [.object],
        properties: [
            "content": JSONSchema(types: [.string], maxLength: 4096),
            "tamper": JSONSchema(types: [.boolean])
        ],
        required: ["content", "tamper"],
        additionalProperties: false
    )

    /// 资源输出 Schema。
    public static let resourceOutputSchema = JSONSchema(
        types: [.object],
        properties: [
            "sha256": JSONSchema(types: [.string], maxLength: 64),
            "byteLength": JSONSchema(types: [.integer]),
            "roundtrip": JSONSchema(types: [.string], maxLength: 8192),
            "tamperRejected": JSONSchema(types: [.boolean])
        ],
        required: ["sha256", "byteLength", "roundtrip", "tamperRejected"],
        additionalProperties: false
    )

    /// 命令贡献条目：清单贡献的具名值（替代五元元组，字段与清单键一一对应）。
    private struct CommandContribution {
        let rawID: String
        let title: String
        let input: JSONSchema
        let output: JSONSchema
        let effect: EffectKind
    }

    /// 命令元数据表（清单贡献单点来源）。
    private static func commandContributions() -> [CommandContribution] {
        [
            CommandContribution(
                rawID: ComplianceFixtureIDs.echoCommandIDRaw, title: "回显变换",
                input: echoInputSchema, output: echoOutputSchema, effect: .pure),
            CommandContribution(
                rawID: ComplianceFixtureIDs.deniedCommandIDRaw, title: "权限拒绝",
                input: deniedInputSchema, output: deniedOutputSchema, effect: .pure),
            CommandContribution(
                rawID: ComplianceFixtureIDs.streamCommandIDRaw, title: "流式分块",
                input: streamInputSchema, output: streamOutputSchema, effect: .pure),
            CommandContribution(
                rawID: ComplianceFixtureIDs.hangCommandIDRaw, title: "挂起等待",
                input: hangInputSchema, output: hangOutputSchema, effect: .pure),
            CommandContribution(
                rawID: ComplianceFixtureIDs.resourceCommandIDRaw, title: "资源往返",
                input: resourceInputSchema, output: resourceOutputSchema, effect: .localMutation)
        ]
    }

    /// 清单 JSONValue（inProcess 与 process 双形态）。
    public static func manifestJSONValue(mode: PluginExecutionMode) -> JSONValue {
        let execution: JSONValue
        switch mode {
        case .inProcess:
            execution = .object([
                "mode": .string(PluginExecutionMode.inProcess.rawValue),
                "module": .string("ComplianceFixturePluginModule"),
                "entrySymbol": .string("mactool_compliance_fixture_entry")
            ])
        case .process:
            execution = .object([
                "mode": .string(PluginExecutionMode.process.rawValue),
                "protocolVersion": .number(.int(1)),
                "entrypoints": .object([
                    "macos-arm64": .string("bin/macos-arm64/compliance-fixture"),
                    "macos-x86_64": .string("bin/macos-x86_64/compliance-fixture")
                ])
            ])
        case .declarative:
            execution = .object([
                "mode": .string(PluginExecutionMode.declarative.rawValue)
            ])
        case .extensionHost:
            execution = .object([
                "mode": .string(PluginExecutionMode.extensionHost.rawValue),
                "entry": .string("dist/index.mjs")
            ])
        }
        let commands = commandContributions().map { entry -> JSONValue in
            .object([
                "id": .string(entry.rawID),
                "title": .string(entry.title),
                "inputSchema": entry.input.jsonRepresentation,
                "outputSchema": entry.output.jsonRepresentation,
                "effect": .string(entry.effect.rawValue)
            ])
        }
        let menus = commandContributions().map { entry -> JSONValue in
            .object([
                "location": .string("tools"),
                "command": .string(entry.rawID)
            ])
        }
        let activation = commandContributions().map {
            JSONValue.string("onCommand:\($0.rawID)")
        }
        return .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(ComplianceFixtureIDs.pluginIDRaw),
            "name": .string(ComplianceFixtureIDs.pluginName),
            "version": .string(ComplianceFixtureIDs.versionRaw),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": execution,
            "platform": .object([
                "os": .string("macos"),
                "minimumVersion": .string("14.0")
            ]),
            "activation": .array(activation),
            "capabilities": .array([]),
            "requires": .array([]),
            "provides": .array([]),
            "contributions": .object([
                "commands": .array(commands),
                "menus": .array(menus),
                "settings": .array([])
            ])
        ])
    }

    /// 清单 JSON 文本。
    public static func manifestJSON(mode: PluginExecutionMode) -> String {
        StrictJSON.encodeString(manifestJSONValue(mode: mode))
    }

    /// 解析为强类型清单；调用方应先经 ManifestValidator 确认。
    public static func manifest(mode: PluginExecutionMode) throws -> PluginManifest {
        try PluginManifest(
            json: StrictJSON.parse(manifestJSON(mode: mode)), path: .root
        )
    }
}

// MARK: - 外部描述与实例工厂

/// 外部插件静态描述与实例工厂（子进程入口与内存通道共用）。
public enum ComplianceFixtureDescriptorFactory {
    /// 构造进程入口静态描述（握手自报与注册完整性校验依据）。
    public static func makeDescriptor() throws -> ExternalPluginDescriptor {
        ExternalPluginDescriptor(
            identity: PluginIdentity(
                pluginID: try PluginID(ComplianceFixtureIDs.pluginIDRaw),
                pluginVersion: try SemanticVersion(parsing: ComplianceFixtureIDs.versionRaw)
            ),
            supportedProtocolVersions: [.v1],
            supportedFeatures: ["typedCommands", "streamAppend"],
            limits: .defaults,
            serviceContracts: [],
            declaredCommandIDs: try ComplianceFixtureIDs.allCommandIDRaws.map { try CommandID($0) },
            declaredServices: []
        )
    }

    /// 每次激活新建的运行实例（模块 + 本体同代次装配）。
    @MainActor
    public static func makeInstance() throws -> ExternalPluginInstance {
        ExternalPluginInstance(
            module: try ComplianceFixturePluginModule(),
            plugin: ComplianceFixturePlugin()
        )
    }
}
