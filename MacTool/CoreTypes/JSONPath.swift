//
// JSONPath.swift
// MacTool 插件平台 · CoreTypes 模块
//
// JSON 定位路径与 Unicode 长度辅助（docs/plugin-development.md 第 5.1 节）：
// - JSONPath 用 `$` 表示根，按对象键与数组下标逐段定位，如
//   `$.properties.text[2].id`；键含非标识符字符时用 JSON 字符串形式。
// - JSON 字符串长度按 Unicode 码点（`unicodeScalars.count`）计算，
//   与 UTF-16 单元数、UTF-8 字节数严格区分；帧正文的 UTF-8 字节额度
//   由 JSONDecodeBounds 单独限制，两者互不混淆。
//

import Foundation

/// JSON 值的定位路径：根为 `$`，逐段为对象键或数组下标。
public struct JSONPath: Sendable, Hashable, CustomStringConvertible {
    /// 单个路径段。
    public enum Segment: Sendable, Hashable {
        /// 对象键。
        case key(String)
        /// 数组下标。
        case index(Int)
    }

    /// 从根到目标的路径段序列。
    public var segments: [Segment]

    /// 以给定路径段序列构造路径。
    public init(_ segments: [Segment] = []) {
        self.segments = segments
    }

    /// 根路径 `$`。
    public static let root = JSONPath()

    /// 追加一个对象键段。
    public func appending(key: String) -> JSONPath {
        JSONPath(segments + [.key(key)])
    }

    /// 追加一个数组下标段。
    public func appending(index: Int) -> JSONPath {
        JSONPath(segments + [.index(index)])
    }

    /// 点分/下标形式文本，如 `$.properties.text[2]`。
    public var description: String {
        var text = "$"
        for segment in segments {
            switch segment {
            case .key(let key):
                if Self.isPlainKey(key) {
                    text += "." + key
                } else {
                    text += "[\"" + Self.escaped(key) + "\"]"
                }
            case .index(let index):
                text += "[\(index)]"
            }
        }
        return text
    }

    /// 键全部为字母、数字、下划线且不以数字开头时可用点分形式。
    private static func isPlainKey(_ key: String) -> Bool {
        guard let first = key.first else { return false }
        let headOK = first == "_" || first.isLetter
        let tailOK = key.allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
        return headOK && tailOK
    }

    /// 键的最小 JSON 转义：反斜杠、双引号与控制字符。
    private static func escaped(_ key: String) -> String {
        var text = ""
        for scalar in key.unicodeScalars {
            switch scalar.value {
            case 0x5C: text += "\\\\"
            case 0x22: text += "\\\""
            default:
                if scalar.value < 0x20 {
                    text += "\\u\(String(format: "%04X", scalar.value))"
                } else {
                    text.unicodeScalars.append(scalar)
                }
            }
        }
        return text
    }
}

/// JSON 字符串的 Unicode 码点长度辅助。
/// 长度一律按 `unicodeScalars.count` 计算，绝不使用 UTF-16 单元数
/// 或 UTF-8 字节数替代；与帧正文的 UTF-8 字节额度分别限制。
public enum JSONStringLength {
    /// 字符串的 Unicode 码点数。
    public static func scalarCount(_ string: String) -> Int {
        string.unicodeScalars.count
    }
}
