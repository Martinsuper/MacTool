//
// ExtensionHostErrorMapping.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ExtensionHost
//
// Extension Host 传输/通道错误 → 结构化 PluginError 映射（自监管器拆出）：
// - 对端结构化 RPC 错误响应原样保留 kind 与副作用事实；
// - 传输断线携带 details.transportClosed、期限到期携带
//   details.transportTimeout、应答不可解析携带 details.malformedResponse，
//   供上层（PluginKernel 适配器）在不依赖本模块具体错误类型的前提下
//   还原 ExternalSessionError 分类；
// - PluginError → 通道 RPCRequestFailure（保留 code 与 ErrorData）。
//

import Foundation
import PluginSDK

/// Extension Host 错误映射（无状态）。
enum ExtensionHostErrorMapping {
    /// 对端结构化错误响应（RPCResponseError）→ PluginError（保留 kind 与副作用事实）。
    static func pluginError(from error: RPCResponseError) -> PluginError {
        if let data = error.response.error?.errorData {
            return PluginError(
                kind: data.kind,
                message: error.message,
                outcome: data.outcome,
                retry: data.retry,
                operationID: data.operationID,
                details: data.details
            )
        }
        if let kind = PlatformErrorKind(reservedRPCCode: error.code) {
            return PluginError(kind: kind, message: error.message)
        }
        if let applicationCode = try? ApplicationErrorCode(error.code) {
            return PluginError(applicationCode: applicationCode, message: error.message)
        }
        return PluginError.businessFailure(error.message)
    }

    /// 传输/通道错误 → 结构化 PluginError。
    static func pluginError(from error: Error, method: String) -> PluginError {
        switch error {
        case let pluginError as PluginError:
            return pluginError
        case let responseError as RPCResponseError:
            return pluginError(from: responseError)
        case let channelError as RPCChannelError:
            return pluginError(from: channelError, method: method)
        case let launchError as ExternalProcessLaunchError:
            return transportClosedError(method: method, reason: "\(launchError)")
        case let specError as ExternalProcessSpecError:
            return PluginError.invalidState("\(specError)")
        case is CancellationError:
            return PluginError.cancelled("Extension Host 请求已取消（\(method)）")
        default:
            return transportClosedError(method: method, reason: "\(error)")
        }
    }

    private static func pluginError(from error: RPCChannelError, method: String) -> PluginError {
        switch error {
        case .closed(let reason):
            return transportClosedError(method: method, reason: reason.description)
        case .deadlineExceeded:
            return PluginError(
                kind: .deadlineExceeded,
                message: "Extension Host 请求期限已到（\(method)）",
                outcome: .none,
                retry: .never,
                details: marker("transportTimeout", value: true, reason: nil)
            )
        case .quotaExceeded(let violation):
            return PluginError(
                kind: .quotaExceeded,
                message: "Extension Host 通道配额超限（\(method)）：\(violation)",
                outcome: .none,
                retry: .safe
            )
        case .reservedMethodForbidden(let name):
            return PluginError.invalidState("保留前缀方法禁止业务发送：\(name)")
        case .invalidArgument(let message):
            return PluginError.invalidState("Extension Host 调用参数非法：\(message)")
        }
    }

    /// 传输断线结构化错误（details.transportClosed=true 供上层分类）。
    static func transportClosedError(method: String, reason: String) -> PluginError {
        PluginError(
            kind: .dependencyUnavailable,
            message: "Extension Host 传输已断开（\(method)）：\(reason)",
            outcome: .none,
            retry: .never,
            details: marker("transportClosed", value: true, reason: reason)
        )
    }

    /// 应答不可解析结构化错误（details.malformedResponse=true 供上层分类）。
    static func malformedError(method: String, detail: String) -> PluginError {
        PluginError(
            kind: .invalidState,
            message: "Extension Host 应答不可解析（\(method)）：\(detail)",
            outcome: .none,
            retry: .never,
            details: marker("malformedResponse", value: true, reason: detail)
        )
    }

    private static func marker(_ key: String, value: Bool, reason: String?) -> JSONValue {
        var object: [String: JSONValue] = [key: .bool(value)]
        if let reason {
            object["reason"] = .string(String(reason.prefix(256)))
        }
        return .object(object)
    }

    /// PluginError → 通道结构化失败（保留 code 与 ErrorData）。
    static func rpcFailure(from pluginError: PluginError) throws -> RPCRequestFailure {
        let code: ProtocolErrorCode
        if let kind = pluginError.kind {
            code = .platform(kind)
        } else if let applicationCode = pluginError.applicationCode {
            code = .application(applicationCode)
        } else {
            code = .standard(.internalError)
        }
        return try RPCRequestFailure(
            code: code,
            message: pluginError.message,
            data: pluginError.errorData.jsonRepresentation
        )
    }

    static func permissionDeniedFailure() throws -> RPCRequestFailure {
        try rpcFailure(from: PluginError.permissionDenied("pluginToken 无效或已失效"))
    }

    static func invalidParamsFailure(
        _ message: String, standard: JSONRPCStandardCode = .invalidParams
    ) throws -> RPCRequestFailure {
        try RPCRequestFailure(code: .standard(standard), message: message)
    }
}
