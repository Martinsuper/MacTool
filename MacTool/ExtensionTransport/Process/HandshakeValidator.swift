//
// HandshakeValidator.swift
// MacTool 插件平台 · ExtensionTransport 模块 · Process
//
// host.hello → plugin.hello 握手核验（docs/plugin-sdk-protocol.md 第 7 节，T18）：
// - 线上方法名使用冻结契约 ProtocolMethod.pluginInitialize（"plugin.initialize"；
//   host.hello → plugin.hello 为该握手阶段的语义命名）：
//   宿主为每次启动分配唯一定向 SessionID，发送 plugin.initialize（携带
//   主机身份/版本/必需特性与额度提案，DTO 为冻结的 InitializeParams），
//   接收并校验 plugin.hello 自报结果（DTO 为冻结的 InitializeResult）；
// - 准入拒绝：PluginID 不匹配、插件版本越界、协议版本不兼容或缺失
//   必需特性时，绝不进入就绪/业务状态，以结构化错误拒绝；
// - 协商取较小额度：生效额度一律 min(host, plugin)，后续请求不得扩大；
// - 宿主将响应与已验证清单及实际启动进程交叉核对，不能仅凭插件
//   自报身份授权（身份来自期望侧，而非插件回显单方面声明）。
//

import Foundation
import PluginSDK

/// 握手协议方法名常量（线上方法名对齐冻结契约 ProtocolMethod：
/// 握手即 plugin.initialize，host.hello → plugin.hello 为阶段语义命名；
/// health.ping 为传输内置健康探测方法，由对端通道自身应答）。
public enum HandshakeProtocol {
    /// 宿主 → 插件握手请求方法名（冻结契约 plugin.initialize）。
    public static let handshakeMethod = ProtocolMethod.pluginInitialize.rawValue
    /// 健康探测方法名（传输内置，对端通道自身应答）。
    public static let healthPingMethod = "health.ping"
}

/// 握手期望：宿主侧固化的身份/版本/特性/额度要求（来源：已验证清单
/// 与宿主策略，而不是插件自报）。
public struct HandshakeExpectations: Sendable {
    /// 握手请求参数 plugin.initialize（含主机额度提案与必需特性集合）。
    public let params: InitializeParams
    /// 允许的插件版本范围（来自清单，越界即拒绝）。
    public let allowedPluginVersions: VersionRange

    /// 公开构造：params 与版本范围均由宿主固化。
    public init(params: InitializeParams, allowedPluginVersions: VersionRange) {
        self.params = params
        self.allowedPluginVersions = allowedPluginVersions
    }

    /// 便捷构造：按字段组装 plugin.initialize 参数并固化期望。
    public static func make(
        pluginID: PluginID,
        sessionID: SessionID,
        protocolVersions: [ProtocolVersion] = [.v1],
        hostAPI: SemanticVersion,
        requiredFeatures: [String],
        optionalFeatures: [String] = [],
        hostLimits: NegotiationLimits = .defaults,
        allowedPluginVersions: VersionRange
    ) throws -> HandshakeExpectations {
        var object: [String: JSONValue] = [
            "pluginID": .string(pluginID.rawValue),
            "sessionID": .string(sessionID.rawValue),
            "protocolVersions": .array(
                protocolVersions.map { .number(.int(Int64($0.major))) }
            ),
            "hostAPI": .string(hostAPI.description),
            "requiredFeatures": .array(requiredFeatures.map { .string($0) }),
            "limits": hostLimits.jsonRepresentation
        ]
        if !optionalFeatures.isEmpty {
            object["optionalFeatures"] = .array(optionalFeatures.map { .string($0) })
        }
        let params = try InitializeParams(json: .object(object), path: .root)
        return HandshakeExpectations(
            params: params, allowedPluginVersions: allowedPluginVersions
        )
    }
}

/// 握手拒绝（结构化）：拒绝后绝不进入就绪/业务状态。
public enum HandshakeRejection: Error, Equatable, Sendable, CustomStringConvertible {
    /// PluginID 不匹配（自报身份与期望/清单不符）。
    case pluginIDMismatch(expected: String, actual: String)
    /// 插件版本越界（不在清单允许范围内）。
    case pluginVersionRejected(version: String, allowedRange: String)
    /// 协议版本不兼容（插件选定版本不在宿主支持集合内）。
    case protocolVersionIncompatible(hostVersions: [Int], pluginVersion: Int)
    /// 缺失主机声明的必需特性。
    case requiredFeatureMissing(feature: String, declaredFeatures: [String])

    public var description: String {
        switch self {
        case .pluginIDMismatch(let expected, let actual):
            return "PluginID 不匹配：期望 \(expected)，插件自报 \(actual)"
        case .pluginVersionRejected(let version, let range):
            return "插件版本 \(version) 越界（允许范围 \(range)）"
        case .protocolVersionIncompatible(let hostVersions, let pluginVersion):
            return "协议版本不兼容：宿主支持 \(hostVersions)，插件选定 \(pluginVersion)"
        case .requiredFeatureMissing(let feature, let declared):
            return "缺失必需特性 \(feature)（插件声明：\(declared)）"
        }
    }
}

/// 握手成功结果：核验通过并完成额度协商后的准入快照。
public struct HandshakeOutcome: Equatable, Sendable {
    /// 本会话唯一定向 SessionID。
    public let sessionID: SessionID
    /// 核验通过的 PluginID。
    public let pluginID: PluginID
    /// 插件版本（已通过版本范围核验）。
    public let pluginVersion: SemanticVersion
    /// 选定的协议主版本（已通过兼容核验）。
    public let protocolVersion: ProtocolVersion
    /// 插件声明的特性集合（已覆盖必需特性）。
    public let declaredFeatures: [String]
    /// 协商生效额度（逐字段取双方较小值）。
    public let negotiatedLimits: NegotiationLimits
    /// 声明的服务契约绑定。
    public let serviceContracts: [JSONValue]
}

/// 握手核验器：纯函数校验 + 额度协商（无 I/O，可独立单测）。
public struct HandshakeValidator: Sendable {
    /// 宿主侧固化的期望。
    public let expectations: HandshakeExpectations

    public init(expectations: HandshakeExpectations) {
        self.expectations = expectations
    }

    /// 校验 plugin.hello 自报结果；通过则返回带协商额度的准入快照。
    public func validate(_ hello: InitializeResult) throws -> HandshakeOutcome {
        let expected = expectations.params
        // 身份交叉核对：插件自报 PluginID 必须与期望（清单）一致。
        guard hello.pluginID == expected.pluginID else {
            throw HandshakeRejection.pluginIDMismatch(
                expected: expected.pluginID.rawValue,
                actual: hello.pluginID.rawValue
            )
        }
        // 版本范围核验：插件版本必须在清单允许范围内。
        guard expectations.allowedPluginVersions.contains(hello.pluginVersion) else {
            throw HandshakeRejection.pluginVersionRejected(
                version: hello.pluginVersion.description,
                allowedRange: expectations.allowedPluginVersions.description
            )
        }
        // 协议版本核验：插件选定版本必须命中宿主支持集合。
        guard expected.protocolVersions.contains(
            where: { $0.major == hello.protocolVersion.major }
        ) else {
            throw HandshakeRejection.protocolVersionIncompatible(
                hostVersions: expected.protocolVersions.map(\.major),
                pluginVersion: hello.protocolVersion.major
            )
        }
        // 必需特性核验：插件声明集合必须覆盖主机必需特性（缺失即拒绝）。
        let declared = Set(hello.features)
        for feature in expected.requiredFeatures where !declared.contains(feature) {
            throw HandshakeRejection.requiredFeatureMissing(
                feature: feature, declaredFeatures: hello.features
            )
        }
        // 协商取较小额度：逐字段 min(host, plugin)，后续请求不得扩大。
        let negotiated = expected.limits.negotiated(with: hello.limits)
        return HandshakeOutcome(
            sessionID: expected.sessionID,
            pluginID: hello.pluginID,
            pluginVersion: hello.pluginVersion,
            protocolVersion: hello.protocolVersion,
            declaredFeatures: hello.features,
            negotiatedLimits: negotiated,
            serviceContracts: hello.serviceContracts
        )
    }
}
