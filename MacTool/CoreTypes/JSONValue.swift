//
// JSONValue.swift
// MacTool 插件平台 · CoreTypes 模块
//
// JSONValue 与数字表示（docs/plugin-sdk-protocol.md 第 2.1 节）：
// - JSONValue 覆盖 null、布尔、字符串、有限数字、数组与字符串键对象。
// - 通用 JSON 数字限定安全整数范围 ±(2^53 − 1)；更大的整数在具体
//   schema 中必须用十进制字符串传输，此处一律拒绝。
// - NaN、Infinity 与越界整数无法通过公开构造、转换或编解码进入消息；
//   全部以抛错返回，不使用 fatalError/precondition 处理插件输入。
// - 边界说明：严格 JSON 词法解析、重复键检测与 Schema 校验属于 T03；
//   Codable 往返不承担这些职责。
//

/// JSON 数字错误：公开构造、转换或解码拒绝非法数字时的失败原因。
public enum JSONNumberError: Error, Equatable, Sendable {
    /// NaN 或 ±Infinity，不是合法 JSON 数字。
    case notFinite
    /// 数值为整数但超出安全整数范围 ±(2^53 − 1)。
    case integerOutOfSafeRange
}

/// JSON 数字：内部只保存两种精确表示——
/// - `int`：安全整数范围内的整数（|v| ≤ 2^53 − 1）；
/// - `double`：有限且非整数值的双精度数。
/// 整数值的双精度数在构造时规范化为 `int`，保证相等语义与往返稳定。
public enum JSONNumber: Sendable, Hashable {
    case int(Int64)
    case double(Double)

    /// 安全整数上限：2^53 − 1（docs/plugin-sdk-protocol.md 第 2.1 节）。
    public static let maxSafeInteger: Int64 = 9_007_199_254_740_991
    /// 安全整数下限：−(2^53 − 1)。
    public static let minSafeInteger: Int64 = -9_007_199_254_740_991

    /// 由整数构造；超出安全整数范围时抛错。
    public init(_ value: Int64) throws {
        guard value >= Self.minSafeInteger, value <= Self.maxSafeInteger else {
            throw JSONNumberError.integerOutOfSafeRange
        }
        self = .int(value)
    }

    /// 由双精度数构造；NaN/±Infinity 抛 `notFinite`；
    /// 数值达到整数但绝对值超出安全整数范围时抛 `integerOutOfSafeRange`。
    /// 整数值且在安全范围内时规范化为 `int` 表示。
    public init(_ value: Double) throws {
        guard value.isFinite else { throw JSONNumberError.notFinite }
        // |v| ≥ 2^53 的双精度数必然是整数值（该量级下 ulp ≥ 2），
        // 按"更大整数用十进制字符串"的契约拒绝。
        guard abs(value) <= Double(Self.maxSafeInteger) else {
            throw JSONNumberError.integerOutOfSafeRange
        }
        let rounded = value.rounded(.toNearestOrAwayFromZero)
        if rounded == value, abs(rounded) <= Double(Self.maxSafeInteger) {
            // 整数值规范化为整数表示，避免 0.0 与 0 的表示分叉。
            self = .int(Int64(rounded))
        } else {
            self = .double(value)
        }
    }

    /// 是否为整数表示。
    public var isInteger: Bool {
        if case .int = self { return true }
        return false
    }

    /// 整数表示的原值；非整数表示返回 nil。
    public var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    /// 数值的双精度视图；安全范围内的整数转换精确无损失。
    public var doubleValue: Double {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        }
    }
}

extension JSONNumber: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int64.self) {
            do {
                self = try JSONNumber(value)
            } catch let error as JSONNumberError {
                throw Self.decodingError(error, decoder: decoder)
            }
            return
        }
        do {
            let value = try container.decode(Double.self)
            do {
                self = try JSONNumber(value)
            } catch let error as JSONNumberError {
                throw Self.decodingError(error, decoder: decoder)
            }
        } catch let error as JSONNumberError {
            throw error
        } catch {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "无法解码 JSON 数字：\(error)"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        }
    }

    private static func decodingError(_ reason: JSONNumberError, decoder: Decoder) -> DecodingError {
        DecodingError.dataCorrupted(.init(
            codingPath: decoder.codingPath,
            debugDescription: "JSON 数字被拒绝：\(reason)"
        ))
    }
}

/// JSON 值：null、布尔、字符串、有限数字、数组与字符串键对象。
/// 全部成员 Sendable；相等语义为结构值相等。
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case string(String)
    case number(JSONNumber)
    case array([JSONValue])
    case object([String: JSONValue])

    /// 便捷构造：安全整数。
    public static func integer(_ value: Int64) throws -> JSONValue {
        .number(try JSONNumber(value))
    }

    /// 便捷构造：有限双精度数（整数规范化）。
    public static func double(_ value: Double) throws -> JSONValue {
        .number(try JSONNumber(value))
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// 对象成员访问；非对象返回 nil。
    public subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    /// 数组元素访问；越界或非数组返回 nil。
    public subscript(index: Int) -> JSONValue? {
        if case .array(let array) = self, array.indices.contains(index) {
            return array[index]
        }
        return nil
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
            return
        }
        do {
            self = .number(try container.decode(JSONNumber.self))
            return
        } catch let error as JSONNumberError {
            // 数字合法但不安全（非有限或越界整数）——明确拒绝并说明原因。
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "JSON 数字被拒绝：\(error)"
            ))
        } catch {
            // 不是数字（可能是字符串/数组/对象），继续按其他类型解码。
        }
        if let string = try? container.decode(String.self) {
            self = .string(string)
            return
        }
        if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
            return
        }
        if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
            return
        }
        throw DecodingError.dataCorrupted(.init(
            codingPath: decoder.codingPath,
            debugDescription: "无法识别的 JSON 值"
        ))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
