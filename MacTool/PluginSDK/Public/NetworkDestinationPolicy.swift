import Foundation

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
            throw PluginError.permissionDenied("网络目的地缺失 scheme 或主机")
        }
        guard components.user == nil, components.password == nil else {
            throw PluginError.permissionDenied("网络目的地禁止携带 URL 用户信息")
        }
        let scheme = rawScheme.lowercased()
        let host = Self.canonicalHost(rawHost)
        guard allowedHosts.contains(host) else {
            throw PluginError.permissionDenied("网络主机不在允许名单内")
        }
        let loopback = Self.isLoopbackHost(host)
        switch scheme {
        case "https":
            break
        case "http":
            guard loopback else {
                throw PluginError.permissionDenied("http 仅允许环回主机")
            }
        default:
            throw PluginError.permissionDenied("不允许的网络 scheme：\(scheme)")
        }
        guard let url = components.url else {
            throw PluginError.permissionDenied("网络目的地无法解析")
        }
        return ValidatedNetworkDestination(
            url: url, host: host, scheme: scheme, isLoopback: loopback
        )
    }
}
