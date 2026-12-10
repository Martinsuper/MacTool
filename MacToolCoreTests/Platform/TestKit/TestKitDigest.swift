//
// TestKitDigest.swift
// MacTool 插件平台 · MacToolPlatformTests · TestKit
//
// TestKit 共享摘要辅助：SHA-256（64 位小写十六进制），供假网络
// 正文摘要与资源替身块摘要使用。
//

import CryptoKit
import Foundation

/// SHA-256 摘要辅助。
enum TestKitDigest {
    /// 计算 SHA-256 并返回 64 位小写十六进制字符串。
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
