//
// FakeNetworkBackend.swift
// MacTool 插件平台 · MacToolPlatformTests · TestKit
//
// 离线假网络后端（docs/plugin-development.md 第 10 节：模块测试注入
// 假能力，自动测试默认离线）：
// - 绝不发起任何真实网络连接；时间流逝只由注入的 VirtualClock 驱动；
// - 允许目的地校验：未声明的目的地一律拒绝（permissionDenied）；
// - 请求记录：URL、方法、头与正文 SHA-256 摘要（正文不落日志）；
// - 响应桩：按目的地或缺省返回预置响应；
// - 故障注入：断流（副作用结果不明）与虚拟时钟驱动的超时。
//

import CoreTypes
import Foundation
import PluginSDK

/// 假网络请求（纯数据，无真实连接）。
public struct FakeNetworkRequest: Sendable, Hashable {
    /// 完整 URL。
    public let url: String
    /// HTTP 方法（GET/POST/…）。
    public let method: String
    /// 请求头。
    public let headers: [String: String]
    /// 请求正文（可缺省）。
    public let body: Data?

    /// 公开构造。
    public init(
        url: String, method: String = "GET",
        headers: [String: String] = [:], body: Data? = nil
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
    }

    /// 正文字节数。
    public var bodyByteCount: Int { body?.count ?? 0 }

    /// 正文 SHA-256 摘要（64 位小写十六进制；空正文为空串摘要）。
    public var bodyDigest: String {
        TestKitDigest.sha256Hex(body ?? Data())
    }
}

/// 假网络响应（纯数据）。
public struct FakeNetworkResponse: Sendable, Hashable {
    /// HTTP 状态码。
    public let statusCode: Int
    /// 响应头。
    public let headers: [String: String]
    /// 响应正文。
    public let body: Data

    /// 公开构造。
    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

/// 假网络故障注入。
public enum FakeNetworkFault: Sendable, Hashable {
    /// 断流：请求已派发后连接中断（副作用结果不明）。
    case disconnected
    /// 超时：在虚拟时钟上等待指定毫秒后抛 deadlineExceeded。
    case timeout(milliseconds: Int64)
    /// 注入的任意错误。
    case error(PluginError)
}

/// 离线假网络后端：允许目的地校验、请求记录、响应桩与故障注入。
public actor FakeNetworkBackend {
    /// 已记录的请求（含被拒绝的请求，按序）。
    public private(set) var recordedRequests: [FakeNetworkRequest] = []

    private var allowedDestinations: Set<String>
    private var responsesByDestination: [String: FakeNetworkResponse] = [:]
    private var faultsByDestination: [String: FakeNetworkFault] = [:]
    private var defaultResponse: FakeNetworkResponse?
    private var defaultFault: FakeNetworkFault?
    private let clock: VirtualClock?

    /// 公开构造：clock 用于超时注入；allowedDestinations 为允许目的地
    /// 集合（host、host 前缀或 scheme:// 前缀）。
    public init(clock: VirtualClock? = nil, allowedDestinations: Set<String> = []) {
        self.clock = clock
        self.allowedDestinations = allowedDestinations
    }

    // MARK: 配置

    /// 重设允许目的地集合。
    public func setAllowedDestinations(_ destinations: Set<String>) {
        allowedDestinations = destinations
    }

    /// 追加允许目的地。
    public func allowDestination(_ destination: String) {
        allowedDestinations.insert(destination)
    }

    /// 配置指定目的地的响应桩。
    public func setResponse(_ response: FakeNetworkResponse, forDestination destination: String) {
        responsesByDestination[destination] = response
    }

    /// 配置缺省响应（未单独设桩的允许目的地使用）。
    public func setDefaultResponse(_ response: FakeNetworkResponse?) {
        defaultResponse = response
    }

    /// 配置指定目的地的故障注入（nil 取消）。
    public func setFault(_ fault: FakeNetworkFault?, forDestination destination: String) {
        faultsByDestination[destination] = fault
    }

    /// 配置缺省故障（未单独设桩的允许目的地使用；nil 取消）。
    public func setDefaultFault(_ fault: FakeNetworkFault?) {
        defaultFault = fault
    }

    /// 清空请求记录。
    public func clearRecords() {
        recordedRequests.removeAll()
    }

    // MARK: 发送

    /// 发送假请求：记录 → 目的地校验 → 故障注入 → 响应桩。
    public func send(_ request: FakeNetworkRequest) async throws -> FakeNetworkResponse {
        recordedRequests.append(request)
        guard let destination = matchingDestination(for: request.url) else {
            throw PluginError.permissionDenied("网络目的地未声明：\(request.url)")
        }
        let fault = faultsByDestination[destination] ?? defaultFault
        switch fault {
        case .disconnected:
            throw PluginError.outcomeUnknown("连接在请求派发后中断：\(destination)")
        case .timeout(let milliseconds):
            guard let clock else {
                throw PluginError.invalidState(
                    "超时注入需要为 FakeNetworkBackend 配置 VirtualClock"
                )
            }
            await clock.sleep(milliseconds: milliseconds)
            throw PluginError.deadlineExceeded(
                "请求在虚拟时钟 +\(milliseconds)ms 内未完成：\(destination)"
            )
        case .error(let error):
            throw error
        case nil:
            break
        }
        guard let response = responsesByDestination[destination] ?? defaultResponse else {
            throw PluginError.dependencyUnavailable("未配置响应桩：\(destination)")
        }
        return response
    }

    // MARK: 目的地匹配

    /// 从 URL 提取 host（scheme://host[:port]/…）；无法解析返回 nil。
    static func host(of url: String) -> String? {
        guard let schemeRange = url.range(of: "://") else { return nil }
        let rest = url[schemeRange.upperBound...]
        let hostPart = rest.prefix { $0 != "/" && $0 != ":" && $0 != "?" }
        return hostPart.isEmpty ? nil : String(hostPart)
    }

    /// 匹配允许目的地：目的地带 scheme 时按 URL 前缀匹配；否则按
    /// host 相等或 host 前缀匹配。排序后取首个匹配（确定性）。
    func matchingDestination(for url: String) -> String? {
        for destination in allowedDestinations.sorted() {
            if destination.contains("://") {
                if url.hasPrefix(destination) { return destination }
            } else {
                let destinationHost = destination.split(separator: "/").first.map(String.init)
                    ?? destination
                if let host = Self.host(of: url),
                    host == destinationHost || host.hasPrefix(destinationHost) {
                    return destination
                }
            }
        }
        return nil
    }
}
