//
// NetworkDestinationPolicy.swift
// MacTool 插件平台 · PlatformServices 模块 · FileNetwork
//
// 网络目的地校验（T26；docs/plugin-sdk-protocol.md 第 4、12 节）：
// - 允许主机名单精确匹配（不做后缀/子域匹配）；
// - 公网目的地仅允许 https；http 仅允许环回主机（localhost / 127.x / ::1）；
// - 一律拒绝 URL 用户信息（user:pass@）、名单外主机、scheme 违规与缺失主机，
//   错误为 permissionDenied；校验失败绝不触达后端；
// - 出口经可注入后端协议执行；输出只含主机、scheme、状态码与字节数摘要。
//

import Foundation
import PluginSDK

// MARK: - 校验结果

/// 已通过策略校验的网络目的地。
public struct ValidatedNetworkDestination: Sendable, Hashable {
    /// 可请求的 URL（不含用户信息）。
    public let url: URL
    /// 规范化主机（小写，IPv6 不含方括号）。
    public let host: String
    /// 规范化 scheme（小写）。
    public let scheme: String
    /// 是否为环回主机。
    public let isLoopback: Bool
}

// MARK: - 请求与响应

/// 网络出口请求：秘密只通过 `credential` 受限使用值传递。
public struct NetworkEgressRequest: Sendable {
    /// 完整 URL 字符串。
    public let url: String
    /// 已校验主机。
    public let host: String
    /// HTTP 方法。
    public let method: String
    /// 请求头。
    public let headers: [String: String]
    /// 请求正文。
    public let body: Data
    /// 可选凭据（仅在后端边界内可用）。
    public let credential: CredentialUse?
}

/// 网络出口响应：只含可安全输出的事实，不含正文与秘密。
public struct NetworkEgressResponse: Sendable, Hashable {
    /// HTTP 状态码。
    public let statusCode: Int
    /// 响应字节数。
    public let byteCount: Int

    /// 公开构造（后端实现方在模块外构造响应）。
    public init(statusCode: Int, byteCount: Int) {
        self.statusCode = statusCode
        self.byteCount = byteCount
    }
}

/// 网络出口后端：由宿主注入；测试使用记录调用的假后端，绝不发起真实连接。
public protocol NetworkEgressBackend: Sendable {
    func send(
        _ request: NetworkEgressRequest,
        context: FileNetworkBackendContext?
    ) async throws -> NetworkEgressResponse
}

// MARK: - 目的地策略

/// 网络目的地策略：允许主机名单 + scheme 规则。
public struct NetworkDestinationPolicy: Sendable {
    /// 规范化后的允许主机集合（精确匹配）。
    public let allowedHosts: Set<String>

    public init(allowedHosts: Set<String>) {
        self.allowedHosts = Set(allowedHosts.map(Self.canonicalHost))
    }

    /// 规范化主机：小写；IPv6 字面量去掉方括号。
    public static func canonicalHost(_ host: String) -> String {
        var value = host.lowercased()
        if value.hasPrefix("["), value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
        }
        return value
    }

    /// 环回主机判定：localhost、IPv6 ::1 与 127.0.0.0/8。
    public static func isLoopbackHost(_ host: String) -> Bool {
        let value = canonicalHost(host)
        if value == "localhost" || value == "::1" { return true }
        guard value.hasPrefix("127.") else { return false }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { character in
                character.isASCII && ("0"..."9").contains(character)
            }
        }
    }

    /// 校验目的地；失败一律 permissionDenied，且不产生任何后端调用。
    public func validate(_ urlString: String) throws -> ValidatedNetworkDestination {
        guard !urlString.isEmpty,
            let components = URLComponents(string: urlString),
            let rawScheme = components.scheme, !rawScheme.isEmpty,
            let rawHost = components.host, !rawHost.isEmpty else {
            throw FileNetworkSupport.denied("网络目的地缺失 scheme 或主机")
        }
        guard components.user == nil, components.password == nil else {
            throw FileNetworkSupport.denied("网络目的地禁止携带 URL 用户信息")
        }
        let scheme = rawScheme.lowercased()
        let host = Self.canonicalHost(rawHost)
        guard allowedHosts.contains(host) else {
            throw FileNetworkSupport.denied("网络主机不在允许名单内")
        }
        let loopback = Self.isLoopbackHost(host)
        switch scheme {
        case "https":
            break
        case "http":
            guard loopback else {
                throw FileNetworkSupport.denied("http 仅允许环回主机")
            }
        default:
            throw FileNetworkSupport.denied("不允许的网络 scheme：\(scheme)")
        }
        guard let url = components.url else {
            throw FileNetworkSupport.denied("网络目的地无法解析")
        }
        return ValidatedNetworkDestination(
            url: url, host: host, scheme: scheme, isLoopback: loopback
        )
    }
}

// MARK: - 出口分发

/// 受管网络出口：先校验目的地，再调用可注入后端。
public final class NetworkEgress: @unchecked Sendable {
    /// 目的地区域策略。
    public let policy: NetworkDestinationPolicy

    private let backend: any NetworkEgressBackend

    public init(policy: NetworkDestinationPolicy, backend: any NetworkEgressBackend) {
        self.policy = policy
        self.backend = backend
    }

    /// 发送出口请求；任何策略违规都在调用后端之前拒绝。
    public func send(
        url: String,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data = Data(),
        credential: CredentialUse? = nil,
        context: FileNetworkBackendContext? = nil
    ) async throws -> (ValidatedNetworkDestination, NetworkEgressResponse) {
        try context?.checkCancellation()
        let destination = try policy.validate(url)
        try context?.checkCancellation()
        let request = NetworkEgressRequest(
            url: url,
            host: destination.host,
            method: method,
            headers: headers,
            body: body,
            credential: credential
        )
        let response = try await backend.send(request, context: context)
        try context?.checkCancellation()
        return (destination, response)
    }
}
