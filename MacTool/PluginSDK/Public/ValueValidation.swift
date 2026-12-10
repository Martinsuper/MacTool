//
// ValueValidation.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 公开 SDK 值类型的统一校验辅助（docs/plugin-sdk-protocol.md 第 2、
// 10、11 节）：
// - 不透明标识、用途文本、设置路由与 SHA-256 摘要的格式规则与协议层
//   （T05 ProtocolJSON）一致，避免 SDK 值与线上消息格式分叉；
// - 校验失败一律抛 `PluginError`（kind: invalidState），绝不使用
//   fatalError/precondition 处理插件输入。
//

import Foundation

/// 公开 SDK 值校验辅助；仅供本模块内部使用。
enum SDKValueValidation {
    /// 码点上限常量（与 T05 ProtocolJSON 各字段上限一致）。
    enum Limits {
        /// 用途/说明文本最长 128 个 Unicode 码点。
        static let purposeMaxCodePoints = 128
        /// 不透明标识最长 256 字节（与 IdentifierLimits.opaqueMaxBytes 一致）。
        static let opaqueMaxBytes = 256
        /// 设置路由最长 128 个码点（与命名空间 ID 上限一致）。
        static let routeMaxCodePoints = 128
    }

    /// 用途/说明文本：非空且 ≤ 128 码点。
    static func purpose(_ raw: String) throws -> String {
        guard !raw.isEmpty else {
            throw PluginError.invalidState("用途/说明文本不能为空")
        }
        guard raw.unicodeScalars.count <= Limits.purposeMaxCodePoints else {
            throw PluginError.invalidState(
                "用途/说明文本超过 \(Limits.purposeMaxCodePoints) 码点"
            )
        }
        return raw
    }

    /// 不透明标识：非空可见 ASCII（不含空格、控制字符与路径分隔符），
    /// 最长 256 字节；规则与 CoreTypes 的 opaque ID 一致。
    static func opaqueIdentifier(_ raw: String) throws -> String {
        guard !raw.isEmpty else {
            throw PluginError.invalidState("标识不能为空")
        }
        guard raw.utf8.count <= Limits.opaqueMaxBytes else {
            throw PluginError.invalidState("标识超过 \(Limits.opaqueMaxBytes) 字节")
        }
        for character in raw {
            guard let ascii = character.asciiValue, (0x21...0x7E).contains(ascii),
                ascii != 0x2F, ascii != 0x5C else {
                throw PluginError.invalidState("标识包含非法字符：\(character)")
            }
        }
        return raw
    }

    /// 设置路由：ASCII 小写字母、数字、点号与连字符；分段非空；
    /// 最长 128 码点（与 T05 settingsRoute 规则一致）。
    static func settingsRoute(_ raw: String) throws -> String {
        guard !raw.isEmpty else {
            throw PluginError.invalidState("设置路由不能为空")
        }
        guard raw.unicodeScalars.count <= Limits.routeMaxCodePoints else {
            throw PluginError.invalidState(
                "设置路由超过 \(Limits.routeMaxCodePoints) 码点"
            )
        }
        let valid = raw.allSatisfy { character -> Bool in
            character.isASCII
                && (character.isLowercase || character.isNumber
                    || character == "." || character == "-")
        }
        let segments = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard valid, !segments.contains(where: \.isEmpty) else {
            throw PluginError.invalidState("设置路由非法：\(raw)")
        }
        return raw
    }

    /// SHA-256 摘要：64 位小写十六进制字符。
    static func sha256Hex(_ raw: String) throws -> String {
        guard raw.count == 64 else {
            throw PluginError.invalidState("SHA-256 必须为 64 位十六进制字符")
        }
        let isLowerHex = raw.allSatisfy { character -> Bool in
            guard character.isASCII else { return false }
            return ("0"..."9").contains(character) || ("a"..."f").contains(character)
        }
        guard isLowerHex else {
            throw PluginError.invalidState("SHA-256 必须为小写十六进制字符")
        }
        return raw
    }
}
