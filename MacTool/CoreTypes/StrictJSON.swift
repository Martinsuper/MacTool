//
// StrictJSON.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 严格 JSON 解码与序列化（docs/plugin-sdk-protocol.md 第 2.1、6 节，
// docs/plugin-development.md 第 5.1 节）：
// - 严格 UTF-8：拒绝 BOM、非法/截断/过长字节序列、UTF-16 代理区编码
//   与超出 U+10FFFF 的编码；
// - 严格词法：拒绝对象重复键（含转义还原后相同的键）、尾随逗号、注释、
//   单引号、前导 `+`、前导零、未转义控制字符、非法 `\u` 转义与
//   不成对的 UTF-16 代理对；
// - 有界解码：最大字节数、最大嵌套深度、最大字符串码点数与最大容器
//   元素数均可配置（JSONDecodeBounds），防止恶意负载造成栈溢出或
//   无界内存分配；深度另有实现硬上限，绝不因配置过大而递归爆栈；
// - 数字：整数限定安全整数 ±(2^53 − 1)，非有限数字一律拒绝，
//   与 T02 的 JSONNumber 契约一致；
// - 序列化辅助把 JSONValue 写回严格 JSON 字节（紧凑、UTF-8、无 BOM）。
// 全部失败以抛错返回并尽量带字节偏移或 JSON Path 定位；
// 不使用 fatalError/precondition 处理插件输入。
//

import Foundation

/// 有界解码参数。默认字节上限与帧正文 1 MiB 额度一致（第 6 节）。
public struct JSONDecodeBounds: Sendable, Hashable {
    /// 输入总字节数上限。
    public var maxBytes: Int
    /// 容器最大嵌套深度（根容器的深度为 1）。
    public var maxDepth: Int
    /// 单个字符串（含对象键）的 Unicode 码点数上限。
    public var maxStringLength: Int
    /// 单个数组/对象的最大元素数。
    public var maxContainerElements: Int

    /// 解析器实现的深度硬上限：即使调用方配置更大也不递归超过此深度，
    /// 防止递归爆栈（配置超过时解析入口显式报错，不静默收窄）。
    public static let hardMaxDepth = 512

    /// 以给定上限构造；各上限必须为正数，否则解析入口报 `boundsInvalid`。
    public init(
        maxBytes: Int = 1_048_576,
        maxDepth: Int = 64,
        maxStringLength: Int = 1_048_576,
        maxContainerElements: Int = 65_536
    ) {
        self.maxBytes = maxBytes
        self.maxDepth = maxDepth
        self.maxStringLength = maxStringLength
        self.maxContainerElements = maxContainerElements
    }

    /// 默认上限。
    public static let `default` = JSONDecodeBounds()
}

/// 严格 JSON 入口：解析为 `JSONValue`，并把 `JSONValue` 编码为严格
/// JSON 字节。解析入口做 UTF-8 前置校验，全部限制按 JSONDecodeBounds 执行。
public enum StrictJSON {
    /// 解析严格 JSON 字节为 JSONValue。
    public static func parse(_ bytes: [UInt8], bounds: JSONDecodeBounds = .default) throws -> JSONValue {
        try validateBounds(bounds)
        if bytes.isEmpty { throw StrictJSONError.emptyInput }
        if bytes.count > bounds.maxBytes {
            throw StrictJSONError.byteLimitExceeded(maxBytes: bounds.maxBytes)
        }
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            throw StrictJSONError.utf8BOM
        }
        try validateUTF8(bytes)
        var parser = StrictJSONParser(bytes: bytes, bounds: bounds)
        let value = try parser.parseValue(path: .root, depth: 0)
        parser.skipWhitespace()
        if parser.position < bytes.count {
            throw StrictJSONError.trailingContent(byteOffset: parser.position)
        }
        return value
    }

    /// 解析严格 JSON 文本。字符串输入必然是合法 UTF-8，但其余
    /// 严格词法与有界规则同样生效；字节级校验以 `[UInt8]` 入口为准。
    public static func parse(_ text: String, bounds: JSONDecodeBounds = .default) throws -> JSONValue {
        try parse(Array(text.utf8), bounds: bounds)
    }

    /// 解析严格 JSON 数据。
    public static func parse(_ data: Data, bounds: JSONDecodeBounds = .default) throws -> JSONValue {
        try parse(Array(data), bounds: bounds)
    }

    /// 把 JSONValue 编码为严格 JSON 字节：紧凑输出、无空白与 BOM，
    /// 控制字符转义，其余字符按 UTF-8 原样输出。
    public static func encode(_ value: JSONValue) -> [UInt8] {
        var output: [UInt8] = []
        append(value, to: &output)
        return output
    }

    /// 把 JSONValue 编码为严格 JSON 文本。
    public static func encodeString(_ value: JSONValue) -> String {
        String(bytes: encode(value), encoding: .utf8) ?? ""
    }

    static func validateBounds(_ bounds: JSONDecodeBounds) throws {
        if bounds.maxBytes <= 0 {
            throw StrictJSONError.boundsInvalid("maxBytes 必须为正数")
        }
        if bounds.maxDepth <= 0 {
            throw StrictJSONError.boundsInvalid("maxDepth 必须为正数")
        }
        if bounds.maxDepth > JSONDecodeBounds.hardMaxDepth {
            throw StrictJSONError.boundsInvalid(
                "maxDepth 超过实现硬上限 \(JSONDecodeBounds.hardMaxDepth)"
            )
        }
        if bounds.maxStringLength <= 0 {
            throw StrictJSONError.boundsInvalid("maxStringLength 必须为正数")
        }
        if bounds.maxContainerElements <= 0 {
            throw StrictJSONError.boundsInvalid("maxContainerElements 必须为正数")
        }
    }

    // MARK: 序列化

    private static func append(_ value: JSONValue, to output: inout [UInt8]) {
        switch value {
        case .null:
            output.append(contentsOf: Array("null".utf8))
        case .bool(let bool):
            output.append(contentsOf: Array((bool ? "true" : "false").utf8))
        case .string(let string):
            appendString(string, to: &output)
        case .number(let number):
            output.append(contentsOf: Array(Self.numberText(number).utf8))
        case .array(let elements):
            output.append(0x5B) // [
            for (index, element) in elements.enumerated() {
                if index > 0 { output.append(0x2C) } // ,
                append(element, to: &output)
            }
            output.append(0x5D) // ]
        case .object(let object):
            output.append(0x7B) // {
            for (index, entry) in object.sorted(by: { $0.key < $1.key }).enumerated() {
                if index > 0 { output.append(0x2C) } // ,
                appendString(entry.key, to: &output)
                output.append(0x3A) // :
                append(entry.value, to: &output)
            }
            output.append(0x7D) // }
        }
    }

    private static func numberText(_ number: JSONNumber) -> String {
        switch number {
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        }
    }

    private static func appendString(_ string: String, to output: inout [UInt8]) {
        output.append(0x22) // "
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x22: output.append(contentsOf: [0x5C, 0x22]) // \"
            case 0x5C: output.append(contentsOf: [0x5C, 0x5C]) // \\
            case 0x08: output.append(contentsOf: [0x5C, 0x62]) // \b
            case 0x09: output.append(contentsOf: [0x5C, 0x74]) // \t
            case 0x0A: output.append(contentsOf: [0x5C, 0x6E]) // \n
            case 0x0C: output.append(contentsOf: [0x5C, 0x66]) // \f
            case 0x0D: output.append(contentsOf: [0x5C, 0x72]) // \r
            default:
                if scalar.value < 0x20 {
                    output.append(contentsOf: [0x5C, 0x75]) // \u
                    output.append(contentsOf: hex4(scalar.value))
                } else {
                    output.append(contentsOf: Array(String(scalar).utf8))
                }
            }
        }
        output.append(0x22) // "
    }

    private static func hex4(_ value: UInt32) -> [UInt8] {
        let digits = Array("0123456789ABCDEF".utf8)
        return [
            digits[Int((value >> 12) & 0xF)],
            digits[Int((value >> 8) & 0xF)],
            digits[Int((value >> 4) & 0xF)],
            digits[Int(value & 0xF)]
        ]
    }

    // MARK: UTF-8 前置校验

    /// 单遍校验整个输入的 UTF-8 合法性：拒绝截断、过长编码、
    /// UTF-16 代理区编码（ED A0-BF）与超出 U+10FFFF 的编码（F4 90+、F5+）。
    static func validateUTF8(_ bytes: [UInt8]) throws {
        var offset = 0
        let count = bytes.count
        while offset < count {
            let lead = bytes[offset]
            switch lead {
            case 0x00...0x7F:
                offset += 1
            case 0xC2...0xDF:
                try continuation(bytes, at: offset + 1, in: 0x80...0xBF, leadOffset: offset)
                offset += 2
            case 0xE0:
                // 下限 0xA0 拒绝过长编码。
                try continuation(bytes, at: offset + 1, in: 0xA0...0xBF, leadOffset: offset)
                try continuation(bytes, at: offset + 2, in: 0x80...0xBF, leadOffset: offset)
                offset += 3
            case 0xE1...0xEC, 0xEE...0xEF:
                try continuation(bytes, at: offset + 1, in: 0x80...0xBF, leadOffset: offset)
                try continuation(bytes, at: offset + 2, in: 0x80...0xBF, leadOffset: offset)
                offset += 3
            case 0xED:
                // 上限 0x9F 拒绝 UTF-16 代理区编码。
                try continuation(bytes, at: offset + 1, in: 0x80...0x9F, leadOffset: offset)
                try continuation(bytes, at: offset + 2, in: 0x80...0xBF, leadOffset: offset)
                offset += 3
            case 0xF0:
                // 下限 0x90 拒绝过长编码。
                try continuation(bytes, at: offset + 1, in: 0x90...0xBF, leadOffset: offset)
                try continuation(bytes, at: offset + 2, in: 0x80...0xBF, leadOffset: offset)
                try continuation(bytes, at: offset + 3, in: 0x80...0xBF, leadOffset: offset)
                offset += 4
            case 0xF1...0xF3:
                try continuation(bytes, at: offset + 1, in: 0x80...0xBF, leadOffset: offset)
                try continuation(bytes, at: offset + 2, in: 0x80...0xBF, leadOffset: offset)
                try continuation(bytes, at: offset + 3, in: 0x80...0xBF, leadOffset: offset)
                offset += 4
            case 0xF4:
                // 下一段上限 0x8F 拒绝超出 U+10FFFF 的编码。
                try continuation(bytes, at: offset + 1, in: 0x80...0x8F, leadOffset: offset)
                try continuation(bytes, at: offset + 2, in: 0x80...0xBF, leadOffset: offset)
                try continuation(bytes, at: offset + 3, in: 0x80...0xBF, leadOffset: offset)
                offset += 4
            default:
                // 0x80–0xC1（续字节与过长前导）、0xF5–0xFF 均非法。
                throw StrictJSONError.invalidUTF8(byteOffset: offset)
            }
        }
    }

    private static func continuation(
        _ bytes: [UInt8], at offset: Int, in range: ClosedRange<UInt8>, leadOffset: Int
    ) throws {
        guard offset < bytes.count, range.contains(bytes[offset]) else {
            throw StrictJSONError.invalidUTF8(byteOffset: leadOffset)
        }
    }
}
