//
// DiagnosticsRedactor.swift
// MacTool 插件平台 · PlatformServices 模块 · Diagnostics
//
// 诊断脱敏器（T28，docs/plugin-sdk-protocol.md 第 12 节）：
// - 对任意传入诊断摘要字符串强制脱敏：Bearer 令牌、`sk-...` 密钥、
//   AWS `AKIA...` 标识、私密参数键（apiKey/token/secret/password 等）、
//   私钥块、URL 内嵌凭据、JWT 与常见平台令牌一律遮蔽；
// - 脱敏保留键名与结构，使报告仍可定位，只抹除值本身；
// - 摘要写入前先脱敏再截断，保证截断不会切出半截明文密钥残片
//   之外的可读秘密（遮蔽标记本身不含秘密）。
//
// swiftlint:disable force_try
// 理由：脱敏正则模式均为编译期常量，运行期不接受外部模式文本。

import Foundation
import PluginSDK

/// 诊断文本脱敏器：无状态纯函数，可从任意并发域调用。
public enum DiagnosticsRedactor {
    /// 遮蔽标记。
    public static let redactionMarker = "[REDACTED]"

    /// 摘要默认最大字符数（Unicode 字符计）。
    public static let defaultMaximumSummaryLength = 256

    // 模式均为编译期常量；构造失败属于编程错误而非插件输入，
    // 故使用 try! 固定编译，运行时不处理插件提供的模式文本。
    private static let privateKeyBlockPattern = try! NSRegularExpression(
        pattern: "-----BEGIN[^\\n]*PRIVATE KEY-----[\\s\\S]*?-----END[^\\n]*PRIVATE KEY-----",
        options: [.caseInsensitive]
    )
    private static let privateKeyHeaderPattern = try! NSRegularExpression(
        pattern: "-----BEGIN[^\\n]*PRIVATE KEY-----",
        options: [.caseInsensitive]
    )
    private static let bearerPattern = try! NSRegularExpression(
        pattern: "\\bBearer\\s+[A-Za-z0-9._~+\\-/=]+",
        options: [.caseInsensitive]
    )
    private static let privateKeyValuePattern = try! NSRegularExpression(
        pattern: "\"?\\b(api[_\\-]?key|access[_\\-]?token|refresh[_\\-]?token|id[_\\-]?token|"
            + "auth[_\\-]?token|token|secret|client[_\\-]?secret|password|passwd|pwd|"
            + "authorization|private[_\\-]?key)\\b\"?\\s*[:=]\\s*"
            + "(\"[^\"]*\"|'[^']*'|[^\\s,;&\\]}'\"]+)",
        options: [.caseInsensitive]
    )
    private static let urlCredentialPattern = try! NSRegularExpression(
        pattern: "://([^\\s:/?#@]+):([^\\s@/?#]+)@",
        options: []
    )
    private static let jwtPattern = try! NSRegularExpression(
        pattern: "\\beyJ[A-Za-z0-9_\\-]+\\.[A-Za-z0-9_\\-]+\\.[A-Za-z0-9_\\-]+",
        options: []
    )
    private static let skPattern = try! NSRegularExpression(
        pattern: "\\bsk-[A-Za-z0-9_\\-]+",
        options: [.caseInsensitive]
    )
    private static let awsKeyPattern = try! NSRegularExpression(
        pattern: "\\b(?:AKIA|ASIA|ABIA|ACCA)[0-9A-Z]{8,}\\b",
        options: []
    )
    private static let platformTokenPattern = try! NSRegularExpression(
        pattern: "\\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]{8,}\\b|\\bxox[baprs]-[A-Za-z0-9\\-]{8,}\\b",
        options: []
    )

    /// 对任意诊断文本脱敏（不截断）。
    public static func redact(_ text: String) -> String {
        var result = text
        // 私钥块必须最先处理：整块抹除，避免逐行残留基64正文。
        result = replacing(privateKeyBlockPattern, in: result, with: redactionMarker)
        result = replacing(privateKeyHeaderPattern, in: result, with: redactionMarker)
        result = replacing(bearerPattern, in: result, with: "Bearer \(redactionMarker)")
        // 私密键值：保留键名（如 token=）便于定位，仅遮蔽值。
        result = replacing(privateKeyValuePattern, in: result, with: "$1=\(redactionMarker)")
        result = replacing(urlCredentialPattern, in: result, with: "://$1:\(redactionMarker)@")
        result = replacing(jwtPattern, in: result, with: redactionMarker)
        result = replacing(skPattern, in: result, with: redactionMarker)
        result = replacing(awsKeyPattern, in: result, with: redactionMarker)
        result = replacing(platformTokenPattern, in: result, with: redactionMarker)
        return result
    }

    /// 脱敏并截断为诊断摘要：先脱敏、后截断，超限以省略号收尾。
    public static func redactSummary(
        _ text: String,
        maximumLength: Int = defaultMaximumSummaryLength
    ) -> String {
        let limit = max(1, maximumLength)
        let redacted = redact(text)
        guard redacted.count > limit else { return redacted }
        return String(redacted.prefix(limit - 1)) + "…"
    }

    private static func replacing(
        _ regex: NSRegularExpression, in text: String, with template: String
    ) -> String {
        regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template
        )
    }
}

// swiftlint:enable force_try
