//
// ExtensionHostMessages.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 共享 Node.js Extension Host 多路复用线缆协议 DTO 与传输抽象
// （docs/unified-ts-plugin-platform-design.md 第 3 节）：
// - 全部类型严格遵循 ProtocolDTO（Sendable、Hashable、Codable），
//   解码带 JSONPath 定位；
// - ExtensionHostTransportClient 协议供 ExtensionTransport 实现、
//   PluginKernel 消费，确保两模块之间保持无耦合边界。
//

import CoreTypes
import Foundation

/// Extension Host 多路复用协议方法目录。
public enum ExtensionHostMethod: String, CaseIterable, Sendable, Hashable {
    case initialize = "extHost.initialize"
    case pluginLoad = "extHost.plugin.load"
    case pluginActivate = "extHost.plugin.activate"
    case pluginDeactivate = "extHost.plugin.deactivate"
    case pluginReload = "extHost.plugin.reload"
    case pluginHealth = "extHost.plugin.health"
    case commandExecute = "extHost.command.execute"
    case serviceInvoke = "extHost.service.invoke"
    case uiEvent = "extHost.ui.event"
    case taskCancel = "extHost.task.cancel"

    case inboundCapability = "extHost.inbound.capability"
    case inboundSettingsSnapshot = "extHost.inbound.settingsSnapshot"
    case inboundSettingsUpdate = "extHost.inbound.settingsUpdate"
    case inboundUIUpdate = "extHost.inbound.uiUpdate"
}

// MARK: - 宿主 → Extension Host 控制 DTO

public struct ExtHostInitializeParams: ProtocolDTO {
    public let hostSessionID: SessionID
    public let protocolVersion: Int

    public init(hostSessionID: SessionID, protocolVersion: Int = 1) {
        self.hostSessionID = hostSessionID
        self.protocolVersion = protocolVersion
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.hostSessionID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "hostSessionID", path: path),
            path: path.appending(key: "hostSessionID"), role: SessionIDRole.self
        )
        let version = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "protocolVersion", path: path),
            path: path.appending(key: "protocolVersion"), minimum: 1
        )
        self.protocolVersion = Int(version)
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "hostSessionID": .string(hostSessionID.rawValue),
            "protocolVersion": .number(.int(Int64(protocolVersion)))
        ])
    }
}

public struct ExtHostInitializeResult: ProtocolDTO {
    public let runtime: String
    public let runtimeVersion: String
    public let protocolVersion: Int

    public init(runtime: String, runtimeVersion: String, protocolVersion: Int) {
        self.runtime = runtime
        self.runtimeVersion = runtimeVersion
        self.protocolVersion = protocolVersion
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.runtime = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "runtime", path: path),
            path: path.appending(key: "runtime"), maxCodePoints: 64
        )
        self.runtimeVersion = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "runtimeVersion", path: path),
            path: path.appending(key: "runtimeVersion"), maxCodePoints: 64
        )
        let version = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "protocolVersion", path: path),
            path: path.appending(key: "protocolVersion"), minimum: 1
        )
        self.protocolVersion = Int(version)
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "runtime": .string(runtime),
            "runtimeVersion": .string(runtimeVersion),
            "protocolVersion": .number(.int(Int64(protocolVersion)))
        ])
    }
}

public struct ExtHostPluginLoadParams: ProtocolDTO {
    public let pluginID: PluginID
    public let pluginVersion: SemanticVersion
    public let entryPath: String
    public let packageDir: String
    public let dataDir: String
    public let pluginToken: String
    public let grantedCapabilities: [String]
    public let webviewRoot: String?

    public init(
        pluginID: PluginID,
        pluginVersion: SemanticVersion,
        entryPath: String,
        packageDir: String,
        dataDir: String,
        pluginToken: String,
        grantedCapabilities: [String],
        webviewRoot: String? = nil
    ) {
        self.pluginID = pluginID
        self.pluginVersion = pluginVersion
        self.entryPath = entryPath
        self.packageDir = packageDir
        self.dataDir = dataDir
        self.pluginToken = pluginToken
        self.grantedCapabilities = grantedCapabilities
        self.webviewRoot = webviewRoot
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
        self.pluginVersion = try ProtocolJSON.semanticVersion(
            try ProtocolJSON.require(object, "pluginVersion", path: path),
            path: path.appending(key: "pluginVersion")
        )
        self.entryPath = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "entryPath", path: path),
            path: path.appending(key: "entryPath"), maxCodePoints: 4096
        )
        self.packageDir = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "packageDir", path: path),
            path: path.appending(key: "packageDir"), maxCodePoints: 4096
        )
        self.dataDir = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "dataDir", path: path),
            path: path.appending(key: "dataDir"), maxCodePoints: 4096
        )
        self.pluginToken = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "pluginToken", path: path),
            path: path.appending(key: "pluginToken"), maxCodePoints: 256
        )
        self.grantedCapabilities = try Self.decodeStrings(
            try ProtocolJSON.require(object, "grantedCapabilities", path: path),
            path: path.appending(key: "grantedCapabilities")
        )
        if let rawWebview = ProtocolJSON.optional(object, "webviewRoot") {
            self.webviewRoot = try ProtocolJSON.string(
                rawWebview, path: path.appending(key: "webviewRoot"), maxCodePoints: 512
            )
        } else {
            self.webviewRoot = nil
        }
    }

    static func decodeStrings(_ json: JSONValue, path: JSONPath) throws -> [String] {
        guard case .array(let items) = json else {
            throw ProtocolDecodeError(path: path, message: "必须是字符串数组")
        }
        return try items.enumerated().map { index, item in
            try ProtocolJSON.string(item, path: path.appending(index: index), maxCodePoints: 256)
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "pluginID": .string(pluginID.rawValue),
            "pluginVersion": .string(pluginVersion.description),
            "entryPath": .string(entryPath),
            "packageDir": .string(packageDir),
            "dataDir": .string(dataDir),
            "pluginToken": .string(pluginToken),
            "grantedCapabilities": .array(grantedCapabilities.map { .string($0) })
        ]
        if let webviewRoot { object["webviewRoot"] = .string(webviewRoot) }
        return .object(object)
    }
}

public struct ExtHostPluginLoadResult: ProtocolDTO {
    public let loaded: Bool
    public let commandIDs: [CommandID]
    public let mcpTools: [String]

    public init(loaded: Bool, commandIDs: [CommandID], mcpTools: [String]) {
        self.loaded = loaded
        self.commandIDs = commandIDs
        self.mcpTools = mcpTools
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.loaded = try ProtocolJSON.boolean(
            try ProtocolJSON.require(object, "loaded", path: path),
            path: path.appending(key: "loaded")
        )
        let cmdRaw = try ProtocolJSON.require(object, "commandIDs", path: path)
        guard case .array(let cmdItems) = cmdRaw else {
            throw ProtocolDecodeError(path: path.appending(key: "commandIDs"), message: "必须为数组")
        }
        self.commandIDs = try cmdItems.enumerated().map { index, item in
            try ProtocolJSON.namespacedID(
                item, path: path.appending(key: "commandIDs").appending(index: index),
                role: CommandIDRole.self
            )
        }
        self.mcpTools = try ExtHostPluginLoadParams.decodeStrings(
            try ProtocolJSON.require(object, "mcpTools", path: path),
            path: path.appending(key: "mcpTools")
        )
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "loaded": .bool(loaded),
            "commandIDs": .array(commandIDs.map { .string($0.rawValue) }),
            "mcpTools": .array(mcpTools.map { .string($0) })
        ])
    }
}

public struct ExtHostPluginActivateParams: ProtocolDTO {
    public let pluginID: PluginID
    public let generation: GenerationID
    public let pluginToken: String
    public let grantedCapabilities: [String]

    public init(
        pluginID: PluginID,
        generation: GenerationID,
        pluginToken: String,
        grantedCapabilities: [String]
    ) {
        self.pluginID = pluginID
        self.generation = generation
        self.pluginToken = pluginToken
        self.grantedCapabilities = grantedCapabilities
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
        self.generation = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "generation", path: path),
            path: path.appending(key: "generation"), role: GenerationIDRole.self
        )
        self.pluginToken = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "pluginToken", path: path),
            path: path.appending(key: "pluginToken"), maxCodePoints: 256
        )
        self.grantedCapabilities = try ExtHostPluginLoadParams.decodeStrings(
            try ProtocolJSON.require(object, "grantedCapabilities", path: path),
            path: path.appending(key: "grantedCapabilities")
        )
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "pluginID": .string(pluginID.rawValue),
            "generation": .string(generation.rawValue),
            "pluginToken": .string(pluginToken),
            "grantedCapabilities": .array(grantedCapabilities.map { .string($0) })
        ])
    }
}

public struct ExtHostPluginDeactivateParams: ProtocolDTO {
    public let pluginID: PluginID
    public let generation: GenerationID
    public let reason: DeactivationReason

    public init(pluginID: PluginID, generation: GenerationID, reason: DeactivationReason) {
        self.pluginID = pluginID
        self.generation = generation
        self.reason = reason
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
        self.generation = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "generation", path: path),
            path: path.appending(key: "generation"), role: GenerationIDRole.self
        )
        self.reason = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "reason", path: path),
            path: path.appending(key: "reason"), allowed: DeactivationReason.allCases
        )
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "pluginID": .string(pluginID.rawValue),
            "generation": .string(generation.rawValue),
            "reason": .string(reason.rawValue)
        ])
    }
}

public struct ExtHostPluginReloadParams: ProtocolDTO {
    public let pluginID: PluginID
    public let generation: GenerationID
    public let entryPath: String
    public let pluginToken: String
    public let grantedCapabilities: [String]

    public init(
        pluginID: PluginID,
        generation: GenerationID,
        entryPath: String,
        pluginToken: String,
        grantedCapabilities: [String]
    ) {
        self.pluginID = pluginID
        self.generation = generation
        self.entryPath = entryPath
        self.pluginToken = pluginToken
        self.grantedCapabilities = grantedCapabilities
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
        self.generation = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "generation", path: path),
            path: path.appending(key: "generation"), role: GenerationIDRole.self
        )
        self.entryPath = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "entryPath", path: path),
            path: path.appending(key: "entryPath"), maxCodePoints: 4096
        )
        self.pluginToken = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "pluginToken", path: path),
            path: path.appending(key: "pluginToken"), maxCodePoints: 256
        )
        self.grantedCapabilities = try ExtHostPluginLoadParams.decodeStrings(
            try ProtocolJSON.require(object, "grantedCapabilities", path: path),
            path: path.appending(key: "grantedCapabilities")
        )
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "pluginID": .string(pluginID.rawValue),
            "generation": .string(generation.rawValue),
            "entryPath": .string(entryPath),
            "pluginToken": .string(pluginToken),
            "grantedCapabilities": .array(grantedCapabilities.map { .string($0) })
        ])
    }
}

public struct ExtHostPluginHealthParams: ProtocolDTO {
    public let pluginID: PluginID

    public init(pluginID: PluginID) {
        self.pluginID = pluginID
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
    }

    public var jsonRepresentation: JSONValue {
        .object(["pluginID": .string(pluginID.rawValue)])
    }
}

public struct ExtHostPluginHealthResult: ProtocolDTO {
    public let state: HealthState
    public let generation: GenerationID?
    public let activeOperations: Int64?
    public let resourceCount: Int64?
    public let memoryRSSBytes: Int64?

    public init(
        state: HealthState,
        generation: GenerationID? = nil,
        activeOperations: Int64? = nil,
        resourceCount: Int64? = nil,
        memoryRSSBytes: Int64? = nil
    ) {
        self.state = state
        self.generation = generation
        self.activeOperations = activeOperations
        self.resourceCount = resourceCount
        self.memoryRSSBytes = memoryRSSBytes
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.state = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "state", path: path),
            path: path.appending(key: "state"), allowed: HealthState.allCases
        )
        if let raw = ProtocolJSON.optional(object, "generation") {
            self.generation = try ProtocolJSON.opaqueID(
                raw, path: path.appending(key: "generation"), role: GenerationIDRole.self
            )
        } else {
            self.generation = nil
        }
        if let raw = ProtocolJSON.optional(object, "activeOperations") {
            self.activeOperations = try ProtocolJSON.nonNegativeInteger(
                raw, path: path.appending(key: "activeOperations")
            )
        } else {
            self.activeOperations = nil
        }
        if let raw = ProtocolJSON.optional(object, "resourceCount") {
            self.resourceCount = try ProtocolJSON.nonNegativeInteger(
                raw, path: path.appending(key: "resourceCount")
            )
        } else {
            self.resourceCount = nil
        }
        if let raw = ProtocolJSON.optional(object, "memoryRSSBytes") {
            self.memoryRSSBytes = try ProtocolJSON.nonNegativeInteger(
                raw, path: path.appending(key: "memoryRSSBytes")
            )
        } else {
            self.memoryRSSBytes = nil
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = ["state": .string(state.rawValue)]
        if let generation { object["generation"] = .string(generation.rawValue) }
        if let activeOperations { object["activeOperations"] = .number(.int(activeOperations)) }
        if let resourceCount { object["resourceCount"] = .number(.int(resourceCount)) }
        if let memoryRSSBytes { object["memoryRSSBytes"] = .number(.int(memoryRSSBytes)) }
        return .object(object)
    }
}

public struct ExtHostCommandExecuteParams: ProtocolDTO {
    static let allowedFields: Set<String> = ["pluginID", "context", "commandID", "input", "streams"]

    public let pluginID: PluginID
    public let context: OperationWireContext
    public let commandID: CommandID
    public let input: JSONValue
    public let streams: [StreamDescriptor]

    public init(
        pluginID: PluginID,
        context: OperationWireContext,
        commandID: CommandID,
        input: JSONValue,
        streams: [StreamDescriptor] = []
    ) {
        self.pluginID = pluginID
        self.context = context
        self.commandID = commandID
        self.input = input
        self.streams = streams
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        self.pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
        self.context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        self.commandID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "commandID", path: path),
            path: path.appending(key: "commandID"), role: CommandIDRole.self
        )
        self.input = try ProtocolJSON.require(object, "input", path: path)
        if let raw = ProtocolJSON.optional(object, "streams") {
            self.streams = try CommandExecuteParams.decodeStreams(
                raw, path: path.appending(key: "streams")
            )
        } else {
            self.streams = []
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "pluginID": .string(pluginID.rawValue),
            "context": context.jsonRepresentation,
            "commandID": .string(commandID.rawValue),
            "input": input
        ]
        if !streams.isEmpty {
            object["streams"] = .array(streams.map(\.jsonRepresentation))
        }
        return .object(object)
    }
}

public struct ExtHostServiceInvokeParams: ProtocolDTO {
    static let allowedFields: Set<String> = [
        "pluginID", "context", "providerID", "configurationID",
        "contractID", "contractVersion", "methodID", "input", "streams"
    ]

    public let pluginID: PluginID
    public let context: OperationWireContext
    public let providerID: ProviderID
    public let configurationID: String
    public let contractID: ServiceContractID
    public let contractVersion: SemanticVersion
    public let methodID: MethodID
    public let input: JSONValue
    public let streams: [StreamDescriptor]

    public init(
        pluginID: PluginID,
        serviceParams: ServiceInvokeParams
    ) {
        self.pluginID = pluginID
        self.context = serviceParams.context
        self.providerID = serviceParams.providerID
        self.configurationID = serviceParams.configurationID
        self.contractID = serviceParams.contractID
        self.contractVersion = serviceParams.contractVersion
        self.methodID = serviceParams.methodID
        self.input = serviceParams.input
        self.streams = serviceParams.streams
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        self.pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
        self.context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        self.providerID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "providerID", path: path),
            path: path.appending(key: "providerID"), role: ProviderIDRole.self
        )
        self.configurationID = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "configurationID", path: path),
            path: path.appending(key: "configurationID"), maxCodePoints: 128
        )
        self.contractID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "contractID", path: path),
            path: path.appending(key: "contractID"), role: ServiceContractIDRole.self
        )
        self.contractVersion = try ProtocolJSON.semanticVersion(
            try ProtocolJSON.require(object, "contractVersion", path: path),
            path: path.appending(key: "contractVersion")
        )
        self.methodID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "methodID", path: path),
            path: path.appending(key: "methodID"), role: MethodIDRole.self
        )
        self.input = try ProtocolJSON.require(object, "input", path: path)
        if let raw = ProtocolJSON.optional(object, "streams") {
            self.streams = try CommandExecuteParams.decodeStreams(
                raw, path: path.appending(key: "streams")
            )
        } else {
            self.streams = []
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "pluginID": .string(pluginID.rawValue),
            "context": context.jsonRepresentation,
            "providerID": .string(providerID.rawValue),
            "configurationID": .string(configurationID),
            "contractID": .string(contractID.rawValue),
            "contractVersion": .string(contractVersion.description),
            "methodID": .string(methodID.rawValue),
            "input": input
        ]
        if !streams.isEmpty {
            object["streams"] = .array(streams.map(\.jsonRepresentation))
        }
        return .object(object)
    }
}

public struct ExtHostUIEventParams: ProtocolDTO {
    public let pluginID: PluginID
    public let viewSessionID: String
    public let event: InteractiveUIEvent

    public init(pluginID: PluginID, viewSessionID: String, event: InteractiveUIEvent) {
        self.pluginID = pluginID
        self.viewSessionID = viewSessionID
        self.event = event
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
        self.viewSessionID = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "viewSessionID", path: path),
            path: path.appending(key: "viewSessionID"), maxCodePoints: 128
        )
        self.event = try InteractiveUIEvent(
            json: try ProtocolJSON.require(object, "event", path: path),
            path: path.appending(key: "event")
        )
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "pluginID": .string(pluginID.rawValue),
            "viewSessionID": .string(viewSessionID),
            "event": event.jsonRepresentation
        ])
    }
}

public struct ExtHostUIEventResult: ProtocolDTO {
    public let handled: Bool
    public let view: InteractiveUIView?

    public init(handled: Bool, view: InteractiveUIView? = nil) {
        self.handled = handled
        self.view = view
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.handled = try ProtocolJSON.boolean(
            try ProtocolJSON.require(object, "handled", path: path),
            path: path.appending(key: "handled")
        )
        if let rawView = ProtocolJSON.optional(object, "view") {
            self.view = try InteractiveUIView(json: rawView, path: path.appending(key: "view"))
        } else {
            self.view = nil
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = ["handled": .bool(handled)]
        if let view { object["view"] = view.jsonRepresentation }
        return .object(object)
    }
}

public struct ExtHostTaskCancelParams: ProtocolDTO {
    public let pluginID: PluginID
    public let context: OperationWireContext
    public let reason: String

    public init(pluginID: PluginID, context: OperationWireContext, reason: String) {
        self.pluginID = pluginID
        self.context = context
        self.reason = reason
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.pluginID = try ProtocolJSON.namespacedID(
            try ProtocolJSON.require(object, "pluginID", path: path),
            path: path.appending(key: "pluginID"), role: PluginIDRole.self
        )
        self.context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        self.reason = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "reason", path: path),
            path: path.appending(key: "reason"), maxCodePoints: 128
        )
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "pluginID": .string(pluginID.rawValue),
            "context": context.jsonRepresentation,
            "reason": .string(reason)
        ])
    }
}

// MARK: - Extension Host → 宿主入站信封

public struct ExtHostInboundRequestEnvelope: ProtocolDTO {
    static let allowedFields: Set<String> = ["pluginToken", "request"]

    public let pluginToken: String
    public let request: JSONValue

    public init(pluginToken: String, request: JSONValue) {
        self.pluginToken = pluginToken
        self.request = request
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        self.pluginToken = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "pluginToken", path: path),
            path: path.appending(key: "pluginToken"), maxCodePoints: 256
        )
        self.request = try ProtocolJSON.require(object, "request", path: path)
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "pluginToken": .string(pluginToken),
            "request": request
        ])
    }
}

public struct ExtHostInboundUIUpdateParams: ProtocolDTO {
    static let allowedFields: Set<String> = ["pluginToken", "viewSessionID", "view"]

    public let pluginToken: String
    public let viewSessionID: String
    public let view: InteractiveUIView

    public init(pluginToken: String, viewSessionID: String, view: InteractiveUIView) {
        self.pluginToken = pluginToken
        self.viewSessionID = viewSessionID
        self.view = view
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        self.pluginToken = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "pluginToken", path: path),
            path: path.appending(key: "pluginToken"), maxCodePoints: 256
        )
        self.viewSessionID = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "viewSessionID", path: path),
            path: path.appending(key: "viewSessionID"), maxCodePoints: 128
        )
        self.view = try InteractiveUIView(
            json: try ProtocolJSON.require(object, "view", path: path),
            path: path.appending(key: "view")
        )
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "pluginToken": .string(pluginToken),
            "viewSessionID": .string(viewSessionID),
            "view": view.jsonRepresentation
        ])
    }
}

// MARK: - 跨模块抽象传输接口（ExtensionTransport ↔ PluginKernel）

/// 宿主通过 pluginToken 还原的权威插件绑定。
public struct ExtensionHostTokenBinding: Sendable, Hashable {
    public let pluginID: PluginID
    public let generation: GenerationID

    public init(pluginID: PluginID, generation: GenerationID) {
        self.pluginID = pluginID
        self.generation = generation
    }
}

/// Extension Host 入站处理器：接收经 token 核验的权威绑定与 payload。
public typealias ExtensionHostInboundHandler =
    @Sendable (_ binding: ExtensionHostTokenBinding, _ payload: JSONValue) async throws -> JSONValue

/// ExtensionTransport 向 PluginKernel 暴露的多路复用传输接口。
public protocol ExtensionHostTransportClient: Sendable {
    func ensureConnected() async throws -> ExtHostInitializeResult
    func loadPlugin(_ params: ExtHostPluginLoadParams) async throws -> ExtHostPluginLoadResult
    func activatePlugin(_ params: ExtHostPluginActivateParams) async throws -> ActivateResult
    func deactivatePlugin(_ params: ExtHostPluginDeactivateParams) async throws -> DeactivateResult
    func reloadPlugin(_ params: ExtHostPluginReloadParams) async throws -> ActivateResult
    func healthSnapshot(_ params: ExtHostPluginHealthParams) async throws -> ExtHostPluginHealthResult
    func executeCommand(
        _ params: ExtHostCommandExecuteParams,
        onRequestID: (@Sendable (RequestID) -> Void)?
    ) async throws -> InvocationResult
    func invokeService(
        _ params: ExtHostServiceInvokeParams,
        onRequestID: (@Sendable (RequestID) -> Void)?
    ) async throws -> InvocationResult
    func sendUIEvent(_ params: ExtHostUIEventParams) async throws -> ExtHostUIEventResult
    func cancelTask(_ params: ExtHostTaskCancelParams) async throws -> TaskCancelResult
    func cancelRPC(_ requestID: RequestID, reason: String) async throws
    func registerToken(pluginID: PluginID, generation: GenerationID) async -> String
    func revokeTokens(for pluginID: PluginID) async
    func setInboundHandler(for method: String, _ handler: ExtensionHostInboundHandler?) async
    func addDisconnectHandler(_ handler: @escaping @Sendable (String) async -> Void) async
    func shutdown(gracePeriodMs: Int64) async
}
