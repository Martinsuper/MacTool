//
// RPCJSONSerializer.swift
// MacTool 插件平台 · ExtensionTransport 模块 · RPC
//
// JSONValue → UTF-8 紧凑 JSON 字节（docs/plugin-sdk-protocol.md 第 6 节）：
// - 帧正文序列化的唯一来源；输出确定（对象键按字典序）；
// - 字符串转义覆盖引号、反斜杠与全部控制字符（\u00XX）；
// - 非有限数字（不可能由 JSONNumber 产生，防御性校验）抛结构化错误；
// - 不产生额外空白与换行，正文长度即 UTF-8 字节数。
//

import Foundation
import PluginSDK

/// JSONValue 紧凑序列化器（帧写入前的最后一步）。
public enum RPCJSONSerializer {
    /// 序列化为 UTF-8 JSON 字节。
    public static func serialize(_ value: JSONValue) throws -> Data {
        var bytes: [UInt8] = []
        try appendValue(value, to: &bytes)
        return Data(bytes)
    }

    private static func appendValue(_ value: JSONValue, to bytes: inout [UInt8]) throws {
        switch value {
        case .null:
            bytes.append(contentsOf: Array("null".utf8))
        case .bool(let bool):
            bytes.append(contentsOf: Array(bool ? "true".utf8 : "false".utf8))
        case .string(let string):
            appendString(string, to: &bytes)
        case .number(let number):
            switch number {
            case .int(let int):
                bytes.append(contentsOf: Array(String(int).utf8))
            case .double(let double):
                guard double.isFinite else {
                    throw RPCChannelError.invalidArgument("JSON 数字必须有限")
                }
                bytes.append(contentsOf: Array(String(double).utf8))
            }
        case .array(let array):
            bytes.append(0x5B) // [
            for (index, element) in array.enumerated() {
                if index > 0 { bytes.append(0x2C) } // ,
                try appendValue(element, to: &bytes)
            }
            bytes.append(0x5D) // ]
        case .object(let object):
            bytes.append(0x7B) // {
            for (index, key) in object.keys.sorted().enumerated() {
                if index > 0 { bytes.append(0x2C) } // ,
                appendString(key, to: &bytes)
                bytes.append(0x3A) // :
                try appendValue(object[key] ?? .null, to: &bytes)
            }
            bytes.append(0x7D) // }
        }
    }

    private static func appendString(_ string: String, to bytes: inout [UInt8]) {
        bytes.append(0x22) // "
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": bytes.append(contentsOf: Array("\\\"".utf8))
            case "\\": bytes.append(contentsOf: Array("\\\\".utf8))
            case "\n": bytes.append(contentsOf: Array("\\n".utf8))
            case "\r": bytes.append(contentsOf: Array("\\r".utf8))
            case "\t": bytes.append(contentsOf: Array("\\t".utf8))
            default:
                if scalar.value < 0x20 {
                    let hex = String(scalar.value, radix: 16)
                    bytes.append(contentsOf: Array("\\u00\(hex)".utf8))
                } else {
                    bytes.append(contentsOf: Array(String(scalar).utf8))
                }
            }
        }
        bytes.append(0x22) // "
    }
}
